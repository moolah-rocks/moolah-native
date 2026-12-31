// Shared/CryptoImport/WalletApplyEngine.swift
import Foundation
import os

/// Sequential `@MainActor` apply pass for the crypto-wallet importer.
/// Runs after Stage 6's parallel build phase. Owns: cross-account
/// merge, per-leg dedup, persistence, import rules, and per-account
/// `WalletSyncState` updates.
///
/// Order: merge → dedup → persist → rules → sync-state update. This is
/// the single writer in the build → apply pipeline; every other type
/// produces value-shaped data only.
///
/// Construction is `Sendable` despite `@MainActor` because every stored
/// property is itself a `Sendable` reference.
@MainActor
final class WalletApplyEngine {
  private static let logger = Logger(
    subsystem: "com.moolah.app", category: "WalletApplyEngine")

  /// Per-account input to the apply pass. `SyncedAccountStore`
  /// builds one entry per account that completed its build pass
  /// successfully;
  /// failed accounts produce no entry and have their `lastError` set
  /// elsewhere.
  struct AccountInput: Sendable {
    let account: Account
    let headBlockNumber: UInt64
    let candidates: [BuiltTransaction]
    var isIndexingPending = false
  }

  private let transactions: any TransactionRepository
  private let walletSyncState: any WalletSyncStateRepository
  private let checkpoints: any WalletSyncCheckpointRepository
  private let importRules: any WalletImportRulesEngine
  private let merger: any CrossAccountTransferMerger
  private let clock: @Sendable () -> Date

  init(
    transactions: any TransactionRepository,
    walletSyncState: any WalletSyncStateRepository,
    checkpoints: any WalletSyncCheckpointRepository,
    importRules: any WalletImportRulesEngine,
    merger: any CrossAccountTransferMerger = LiveCrossAccountTransferMerger(),
    clock: @Sendable @escaping () -> Date = { Date() }
  ) {
    self.transactions = transactions
    self.walletSyncState = walletSyncState
    self.checkpoints = checkpoints
    self.importRules = importRules
    self.merger = merger
    self.clock = clock
  }

  /// Applies the build-phase output for a single sync cycle.
  ///
  /// Steps:
  /// 1. Cross-account merge — pair same-`externalId` opposing legs.
  /// 2. Per-leg dedup against persisted legs (drops legs already in the
  ///    repository; whole transactions drop when every leg is dropped).
  /// 3. Persist remaining transactions through `TransactionRepository`.
  /// 4. Run `WalletImportRulesEngine` over the persisted set.
  /// 5. Update `WalletSyncState` for every account that participated.
  ///
  /// Returns the transactions actually persisted (the merged-and-deduped
  /// survivors). Failed accounts that arrived with empty `candidates`
  /// still get their `WalletSyncState` updated so the next cycle's
  /// `fromBlock` advances.
  ///
  /// Throws on repository failure during merge / dedup / persist — those
  /// steps happen before anything is durably saved, so failing the whole
  /// cycle is correct. The trailing sync-state update is best-effort per
  /// account instead (see `updateSyncState`'s doc comment): by the time it
  /// runs, `persist(_:)` has already committed this cycle's transactions,
  /// so a watermark-write failure must not make `apply()` throw and thereby
  /// discard the already-persisted survivors it's about to return.
  func apply(perAccount: [AccountInput]) async throws -> [Transaction] {
    let signpostID = OSSignpostID(log: Signposts.cryptoSync)
    os_signpost(
      .begin,
      log: Signposts.cryptoSync,
      name: "walletApplyEngine.apply",
      signpostID: signpostID,
      "%{public}d accounts",
      perAccount.count)
    defer {
      os_signpost(
        .end,
        log: Signposts.cryptoSync,
        name: "walletApplyEngine.apply",
        signpostID: signpostID)
    }
    let allCandidates = perAccount.flatMap { $0.candidates }
    let lookup = makeExistingLegLookup()
    let merged = try await merger.merge(
      candidates: allCandidates, existingLegLookup: lookup)
    let deduped = try await runDedupSignposted(merged, signpostID: signpostID)
    let persisted = try await runPersistSignposted(deduped, signpostID: signpostID)
    let ruled = try await runRulesSignposted(persisted, signpostID: signpostID)
    await updateSyncState(for: perAccount)
    return ruled
  }

  // MARK: - Signposted wrappers

  /// Wraps `dedup` in a `walletApplyEngine.dedup` signpost region. Kept
  /// out-of-line so the public `apply` body stays readable.
  private func runDedupSignposted(
    _ candidates: [BuiltTransaction],
    signpostID: OSSignpostID
  ) async throws -> [BuiltTransaction] {
    os_signpost(
      .begin,
      log: Signposts.cryptoSync,
      name: "walletApplyEngine.dedup",
      signpostID: signpostID,
      "%{public}d candidates",
      candidates.count)
    defer {
      os_signpost(
        .end,
        log: Signposts.cryptoSync,
        name: "walletApplyEngine.dedup",
        signpostID: signpostID)
    }
    return try await dedup(candidates)
  }

  /// Wraps `persist` in a `walletApplyEngine.persist` signpost region.
  private func runPersistSignposted(
    _ candidates: [BuiltTransaction],
    signpostID: OSSignpostID
  ) async throws -> [Transaction] {
    os_signpost(
      .begin,
      log: Signposts.cryptoSync,
      name: "walletApplyEngine.persist",
      signpostID: signpostID,
      "%{public}d candidates",
      candidates.count)
    defer {
      os_signpost(
        .end,
        log: Signposts.cryptoSync,
        name: "walletApplyEngine.persist",
        signpostID: signpostID)
    }
    return try await persist(candidates)
  }

  /// Wraps `importRules.apply` in a `walletApplyEngine.rules` signpost
  /// region. Records the input count so per-cycle rule cost is visible
  /// in Instruments without instrumenting every rule implementation.
  private func runRulesSignposted(
    _ persisted: [Transaction],
    signpostID: OSSignpostID
  ) async throws -> [Transaction] {
    os_signpost(
      .begin,
      log: Signposts.cryptoSync,
      name: "walletApplyEngine.rules",
      signpostID: signpostID,
      "%{public}d transactions",
      persisted.count)
    defer {
      os_signpost(
        .end,
        log: Signposts.cryptoSync,
        name: "walletApplyEngine.rules",
        signpostID: signpostID)
    }
    return try await importRules.apply(transactions: persisted)
  }

  // MARK: - Pipeline steps

  /// Captures the repository in a `@Sendable` closure so the merger can
  /// look up prior-cycle legs by `externalId`.
  private func makeExistingLegLookup()
    -> @Sendable (String) async throws -> [TransactionLeg]
  {
    let transactions = self.transactions
    return { externalId in
      try await transactions.legs(matchingExternalId: externalId)
    }
  }

  /// Drops legs that already exist in the repository (matched by
  /// `(accountId, externalId)`). When every leg of a transaction is
  /// dropped the whole transaction is skipped.
  private func dedup(_ candidates: [BuiltTransaction]) async throws -> [BuiltTransaction] {
    var output: [BuiltTransaction] = []
    output.reserveCapacity(candidates.count)
    for candidate in candidates {
      let surviving = try await survivingLegs(for: candidate)
      guard !surviving.isEmpty else { continue }
      let pruned = Transaction(
        id: candidate.transaction.id,
        date: candidate.transaction.date,
        payee: candidate.transaction.payee,
        notes: candidate.transaction.notes,
        recurPeriod: candidate.transaction.recurPeriod,
        recurEvery: candidate.transaction.recurEvery,
        legs: surviving,
        importOrigin: candidate.transaction.importOrigin)
      output.append(
        BuiltTransaction(
          originAccountId: candidate.originAccountId,
          transaction: pruned))
    }
    return output
  }

  private func survivingLegs(
    for candidate: BuiltTransaction
  ) async throws -> [TransactionLeg] {
    var legs: [TransactionLeg] = []
    legs.reserveCapacity(candidate.transaction.legs.count)
    for leg in candidate.transaction.legs {
      guard
        let externalId = leg.externalId,
        let accountId = leg.accountId
      else {
        legs.append(leg)
        continue
      }
      let exists = try await transactions.legExists(
        accountId: accountId, externalId: externalId)
      if !exists {
        legs.append(leg)
      }
    }
    return legs
  }

  /// Persists the deduped survivors in a single atomic bulk insert.
  ///
  /// `createMany` writes every transaction (with its legs) inside one
  /// write transaction; on any failure none persist. That all-or-nothing
  /// boundary is safe here because the apply pipeline dedups exactly on
  /// `(accountId, externalId)` — a rolled-back batch is re-fetched within
  /// the reorg window next cycle and every already-landed leg dedups to a
  /// no-op. It also avoids the per-`create` commit/fsync that made a busy
  /// wallet's persist pass O(transactions) write transactions.
  private func persist(_ candidates: [BuiltTransaction]) async throws -> [Transaction] {
    try await transactions.createMany(candidates.map(\.transaction))
  }

  /// Writes both the per-device `WalletSyncState` and the cross-device synced
  /// `WalletSyncCheckpoint` for every account that participated in the cycle,
  /// to `input.headBlockNumber` — the single-shot `build` path's
  /// max-observed-transfer watermark, or one window's end on the windowed
  /// path. Both watermarks advance identically here regardless of which
  /// produced them: the windowed runner calls `apply(perAccount:)` once per
  /// window with `headBlockNumber = window.to`, so an empty window still
  /// advances the checkpoint to the block it scanned through (see
  /// `WalletSyncBuildResult`'s doc comment) — this method has no branch for
  /// "nothing was found."
  ///
  /// The synced checkpoint is raised atomically to `max(existing, headBlockNumber)`
  /// via `WalletSyncCheckpointRepository.raiseToMax` — a single GRDB write
  /// transaction — so a device whose fetch trailed a peer never lowers the
  /// shared value. A separate `load` then `save` pair would leave a TOCTOU
  /// window: the `wallet_sync_checkpoint` table has a second independent
  /// writer (the CKSyncEngine apply path, off `@MainActor`), so a peer's
  /// higher checkpoint could land between this device's read and its write
  /// and get clobbered back down. `raiseToMax`'s single write transaction is
  /// serialized against that apply writer by GRDB's writer queue, closing the
  /// window. The read side (`WalletSyncEngine.resolveFromBlock`, shared by
  /// `build` and the windowed runner) trusts the checkpoint to skip
  /// re-scanning blocks a peer already covered.
  ///
  /// Eventual-consistency caveat: a synced checkpoint can arrive on a peer
  /// device *before* the transactions it summarises (CloudKit delivers the
  /// two record types independently and out of order). That peer would then
  /// start its next fetch from the higher `fromBlock` and could skip the
  /// still-in-flight transactions — but they converge: the transactions
  /// arrive via CloudKit sync of the `TransactionRecord`s, and any re-fetch
  /// dedups against the persisted legs by `externalId`, so no duplicate and
  /// no permanent gap results.
  ///
  /// Best-effort per account, not per-cycle: `persist(_:)` has already
  /// committed this cycle's transactions by the time this runs, so a
  /// watermark-write failure for one account (GRDB error, CloudKit hook
  /// throwing, …) is logged and the loop moves on to the next account
  /// rather than rethrowing. A rethrow here would make `apply()` throw, and
  /// `SyncedAccountStore.runApplyPass` treats a throwing apply pass as
  /// "nothing persisted" and returns `[]` — silently dropping this cycle's
  /// `genuinelyNew` transactions from transfer detection even though
  /// they're already durably saved. A failed account simply retries its
  /// watermark write next cycle (from whatever the last successfully-saved
  /// value was); every other account's write still lands.
  private func updateSyncState(for perAccount: [AccountInput]) async {
    let now = clock()
    for input in perAccount {
      do {
        // Keep partial scans eligible for retry; the block watermark
        // still advances past every fully applied transaction.
        let prior =
          input.isIndexingPending
          ? try await walletSyncState.load(accountId: input.account.id) : nil
        let state = WalletSyncState(
          id: input.account.id,
          lastSyncedBlockNumber: input.headBlockNumber,
          lastSyncedAt: input.isIndexingPending ? prior?.lastSyncedAt ?? .distantPast : now,
          lastError: input.isIndexingPending ? .blockscoutIndexingPending : nil)
        try await walletSyncState.save(state)

        try await checkpoints.raiseToMax(
          accountId: input.account.id, blockNumber: input.headBlockNumber)
      } catch {
        Self.logger.error(
          "updateSyncState failed for account \(input.account.id, privacy: .public): \(error.localizedDescription, privacy: .public)"
        )
      }
    }
  }
}
