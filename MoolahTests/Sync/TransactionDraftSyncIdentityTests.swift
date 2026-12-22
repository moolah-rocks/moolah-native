@preconcurrency import CloudKit
import Foundation
import GRDB
import Testing

@testable import Moolah

@Suite("Transaction draft identities survive delayed sync responses")
struct TransactionDraftSyncIdentityTests {
  @Test("A delayed zero-amount transfer echo does not create a third leg")
  func transferEditSurvivesDelayedZeroAmountEcho() async throws {
    let harness = try await MainActor.run {
      try ProfileDataSyncHandlerTestSupport.makeHandlerWithDatabase()
    }
    let repos = harness.handler.grdbRepositories
    let support = TransactionDraftTestSupport()
    let source = try await repos.accounts.create(support.makeAccount(id: support.accountA))
    let destination = try await repos.accounts.create(support.makeAccount(id: support.accountB))
    let accounts = Accounts(from: [source, destination])
    let placeholder = try await repos.transactions.create(
      Transaction.defaultExpense(accountId: source.id, instrument: support.instrument))
    var draft = TransactionDraft(from: placeholder)

    // Switching type triggers an autosave while both transfer amounts are zero.
    draft.setType(.transfer, accounts: accounts)
    let zeroTransfer = try #require(draft.toTransaction(id: placeholder.id))
    _ = try await repos.transactions.update(zeroTransfer)
    let counterpart = try #require(zeroTransfer.legs.last)
    let staleEcho: CKRecord = TransactionLegRow(
      id: counterpart.id, domain: counterpart, transactionId: placeholder.id, sortOrder: 1
    ).toCKRecord(in: harness.handler.zoneID)
      .withModificationDate(Date(timeIntervalSince1970: 1_700_000_000))

    // The user edits the same draft while the earlier sync response is pending.
    draft.setAmount("5000", accounts: accounts)
    draft.date = Date(timeIntervalSince1970: 1_700_086_400)
    let edited = try #require(draft.toTransaction(id: placeholder.id))
    _ = try await repos.transactions.update(edited)

    let result = harness.handler.applyRemoteChanges(saved: [staleEcho], deleted: [])
    if case .saveFailed(let message) = result { Issue.record("save failed: \(message)") }

    let reloaded = try #require(
      try await fetchTransaction(placeholder.id, via: repos.transactions))
    #expect(reloaded.legs == edited.legs)
  }

  @Test(
    "A removed counterpart stays deleted when a delayed CloudKit echo arrives",
    arguments: [false, true])
  func switchingToTradeKeepsRemovedCounterpartDeleted(acknowledged: Bool) async throws {
    let harness = try await MainActor.run {
      try ProfileDataSyncHandlerTestSupport.makeHandlerWithDatabase()
    }
    let repos = harness.handler.grdbRepositories
    let support = TransactionDraftTestSupport()
    let source = try await repos.accounts.create(support.makeAccount(id: support.accountA))
    let destination = try await repos.accounts.create(support.makeAccount(id: support.accountB))
    let accounts = Accounts(from: [source, destination])
    let placeholder = try await repos.transactions.create(
      Transaction.defaultExpense(accountId: source.id, instrument: support.instrument))
    var draft = TransactionDraft(from: placeholder)
    draft.setType(.transfer, accounts: accounts)
    let transfer = try #require(draft.toTransaction(id: placeholder.id))
    _ = try await repos.transactions.update(transfer)
    let counterpart = try #require(transfer.legs.last)
    let staleEcho: CKRecord = TransactionLegRow(
      id: counterpart.id, domain: counterpart, transactionId: placeholder.id, sortOrder: 1
    ).toCKRecord(in: harness.handler.zoneID)
      .withModificationDate(Date(timeIntervalSince1970: 1_700_000_000))

    // Trade keeps the source leg, removes the transfer counterpart and adds a
    // received leg. The removed leg's upload response is still pending.
    draft.switchToTrade(accounts: accounts)
    let trade = try #require(draft.toTransaction(id: placeholder.id))
    _ = try await repos.transactions.update(trade)
    let recordName = staleEcho.recordID.recordName
    if acknowledged {
      try await harness.database.write { database in
        try DeletionJournal.confirm(
          DeletionJournal.entries(in: database, zoneName: DeletionJournal.profileDataSentinelZone),
          in: database)
      }
    }
    let result = harness.handler.applyRemoteChanges(saved: [staleEcho], deleted: [])
    if case .saveFailed(let message) = result { Issue.record("save failed: \(message)") }

    let reloaded = try #require(
      try await fetchTransaction(placeholder.id, via: repos.transactions))
    #expect(reloaded.legs == trade.legs)
    let entries = try await harness.database.read { try DeletionJournal.allEntries(in: $0) }
    let zones = Set(entries.filter { $0.recordName == recordName }.map(\.zoneName))
    #expect(zones.contains(DeletionJournal.profileDataLocalTombstoneZone))
    #expect(zones.contains(DeletionJournal.profileDataSentinelZone) == !acknowledged)
  }

  private func fetchTransaction(
    _ id: UUID, via repo: GRDBTransactionRepository
  ) async throws -> Transaction? {
    let all = try await repo.fetchAll(filter: TransactionFilter())
    return all.first(where: { $0.id == id })
  }
}
