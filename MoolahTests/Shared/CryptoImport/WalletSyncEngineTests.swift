// MoolahTests/Shared/CryptoImport/WalletSyncEngineTests.swift
import Foundation
import Testing

@testable import Moolah

/// Behavioural tests for `WalletSyncEngine`. Exercises the per-account
/// orchestration: account validation → reorg-window `fromBlock` → Alchemy
/// fetch → builder. Asserts the engine never writes to any repository
/// (the load-bearing parallel-build invariant).
@Suite("WalletSyncEngine — Build phase")
struct WalletSyncEngineTests {
  private static let wallet = "0x1111111111111111111111111111111111111111"
  private static let counterparty = "0x2222222222222222222222222222222222222222"

  // MARK: - Helpers

  private func makeEngine(
    alchemy: RecordingAlchemyClientStub = .init(),
    blockExplorer: RecordingBlockExplorerClientStub = BlockExplorerTestDoubles.empty,
    syncState: RecordingWalletSyncStateRepository = .init(),
    checkpoints: InMemoryWalletSyncCheckpointRepository = .init()
  ) -> (WalletSyncEngine, CryptoTokenDiscoverySubject) {
    let subject = makeDiscoverySubject()
    let engine = WalletSyncEngine(
      alchemy: alchemy,
      blockExplorer: blockExplorer,
      discovery: subject.service,
      walletSyncState: syncState,
      checkpoints: checkpoints,
      importOriginFactory: { accountId in
        makeWalletImportOrigin(for: accountId)
      })
    return (engine, subject)
  }

  // MARK: - Happy path

  @Test("Returns one BuiltTransaction per inbound transfer; no state writes")
  func happyPathReturnsBuiltTransactions() async throws {
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setTransfersResponse(
      .transfers([
        makeAlchemyTransfer(
          hash: "0xa", from: Self.counterparty, to: Self.wallet, category: .erc20,
          contractAddress: "0xtoken1", decimalsHex: "0x12"),
        makeAlchemyTransfer(
          hash: "0xb", from: Self.counterparty, to: Self.wallet, category: .erc20,
          contractAddress: "0xtoken2", decimalsHex: "0x12"),
        makeAlchemyTransfer(
          hash: "0xc", from: Self.wallet, to: Self.counterparty, category: .erc20,
          contractAddress: "0xtoken3", decimalsHex: "0x12"),
      ]))
    let syncState = RecordingWalletSyncStateRepository()
    let (engine, _) = makeEngine(alchemy: alchemy, syncState: syncState)
    let account = makeCryptoAccount(walletAddress: Self.wallet, chain: .ethereum)

    let result = try await engine.build(account: account, chain: .ethereum)

    #expect(result.candidates.count == 3)
    #expect(result.candidates.allSatisfy { $0.originAccountId == account.id })
    // The checkpoint represents the verified scan range.
    #expect(result.headBlockNumber == 200_000_000)
    #expect(syncState.saveCount == 0)
    #expect(syncState.deleteCount == 0)
  }

  // MARK: - fromBlock derivation

  @Test("Pre-existing state → fromBlock = lastSyncedBlockNumber - 32")
  func fromBlockSubtractsReorgWindow() async throws {
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setTransfersResponse(.transfers([]))
    let syncState = RecordingWalletSyncStateRepository()
    let account = makeCryptoAccount(walletAddress: Self.wallet, chain: .ethereum)
    syncState.seed(
      WalletSyncState(
        id: account.id,
        lastSyncedBlockNumber: 100,
        lastSyncedAt: Date(timeIntervalSince1970: 1_700_000_000),
        lastError: nil))
    let (engine, _) = makeEngine(alchemy: alchemy, syncState: syncState)

    _ = try await engine.build(account: account, chain: .ethereum)

    let calls = alchemy.recordedCalls
    #expect(calls.count == 1)
    #expect(calls.first?.fromBlock == 68)  // 100 - 32
  }

  @Test("Pre-existing state inside reorg window → fromBlock = chain floor")
  func fromBlockClampsToChainFloorInsideWindow() async throws {
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setTransfersResponse(.transfers([]))
    let syncState = RecordingWalletSyncStateRepository()
    let account = makeCryptoAccount(walletAddress: Self.wallet, chain: .ethereum)
    syncState.seed(
      WalletSyncState(
        id: account.id,
        lastSyncedBlockNumber: 10,
        lastSyncedAt: Date(timeIntervalSince1970: 1_700_000_000),
        lastError: nil))
    let (engine, _) = makeEngine(alchemy: alchemy, syncState: syncState)

    _ = try await engine.build(account: account, chain: .ethereum)
    // 10 - 32 clamps to 0, then up to Ethereum's earliest scannable block (1).
    #expect(alchemy.recordedCalls.first?.fromBlock == 1)
  }

  @Test("No prior state → fromBlock = chain floor (Ethereum block 1)")
  func fromBlockUsesChainFloorWhenNoState() async throws {
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setTransfersResponse(.transfers([]))
    let syncState = RecordingWalletSyncStateRepository()
    let (engine, _) = makeEngine(alchemy: alchemy, syncState: syncState)
    let account = makeCryptoAccount(walletAddress: Self.wallet, chain: .ethereum)

    _ = try await engine.build(account: account, chain: .ethereum)
    #expect(alchemy.recordedCalls.first?.fromBlock == 1)
  }

  @Test("No prior state on OP Mainnet → every source starts at Bedrock, not genesis")
  func fromBlockUsesBedrockFloorOnOptimismWhenNoState() async throws {
    // Regression for the "Direct RPC returned a malformed response (getLogs)"
    // failure: a never-synced OP wallet scanned from genesis, and a pruned
    // OP node rejects pre-Bedrock `eth_getLogs` with `4444 pruned history
    // unavailable`, failing the whole sync. The scan must start at Bedrock —
    // and pre-Bedrock OP history is discarded by design, so the clamp applies
    // uniformly to the Blockscout native/internal fetches too, not just the
    // log-based ERC-20 fetch that a pruned node forces it on.
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setTransfersResponse(.transfers([]))
    let blockscout = RecordingBlockExplorerClientStub()
    let syncState = RecordingWalletSyncStateRepository()
    let (engine, _) = makeEngine(alchemy: alchemy, blockExplorer: blockscout, syncState: syncState)
    let account = makeCryptoAccount(walletAddress: Self.wallet, chain: .optimism)

    _ = try await engine.build(account: account, chain: .optimism)

    #expect(alchemy.recordedCalls.first?.fromBlock == 105_235_063)
    #expect(blockscout.recordedNativeCalls.first?.fromBlock == 105_235_063)
    #expect(blockscout.recordedInternalCalls.first?.fromBlock == 105_235_063)
  }

  // MARK: - Cancellation

  @Test("Cancellation between fetch and build throws CancellationError")
  func cancellationBetweenStagesIsRespected() async throws {
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setTransfersResponse(
      .transfers([
        makeAlchemyTransfer(
          // Category is irrelevant: cancellation fires in the Alchemy
          // stub hook before the response returns, so the .erc20
          // filter is never reached.
          hash: "0xa", from: Self.counterparty, to: Self.wallet, category: .external)
      ]))
    let (engine, _) = makeEngine(alchemy: alchemy)
    let account = makeCryptoAccount(walletAddress: Self.wallet, chain: .ethereum)

    // Install the hook *before* creating the build task so the fetch can
    // never outrun hook installation (the flake in #1196: a `Task { }`
    // starts immediately and, under CI load, can reach the Alchemy fetch
    // before the outer thread installs `setBeforeAssetTransfers`, leaving
    // `beforeAssetTransfers` nil and silencing cancellation).
    //
    // The hook parks the fetch inside the Alchemy stub via a two-phase
    // handshake: it signals entry, then suspends until the test has
    // cancelled the task and released it. The stub calls
    // `checkCancellation()` immediately after the hook returns, so
    // cancellation is *always* in effect by then — mirroring real-world
    // cooperative cancellation, deterministically.
    let handshake = CancellationHandshake()
    alchemy.setBeforeAssetTransfers { await handshake.hookEntered() }

    let task = Task<WalletSyncBuildResult, Error> {
      try await engine.build(account: account, chain: .ethereum)
    }
    await handshake.awaitEntry()  // fetch is now parked inside the stub hook
    task.cancel()
    await handshake.release()  // unpark → stub reaches `checkCancellation()`

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
  }

  /// Two-phase rendezvous that removes the fetch-vs-hook-install race in
  /// the cancellation test. The Alchemy stub's `beforeAssetTransfers`
  /// hook — installed *before* the build `Task` — calls `hookEntered()`,
  /// which announces the fetch has reached the stub and then parks it
  /// until the test cancels the task and calls `release()`. `awaitEntry()`
  /// lets the test suspend until entry, so cancellation is guaranteed to
  /// land before the stub's post-hook `checkCancellation()`.
  private actor CancellationHandshake {
    private var entered = false
    private var released = false
    private var entryWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    /// Called by the stub hook: signals entry, then suspends until
    /// `release()`. Returns immediately if already released.
    func hookEntered() async {
      entered = true
      entryWaiter?.resume()
      entryWaiter = nil
      guard !released else { return }
      await withCheckedContinuation { releaseWaiter = $0 }
    }

    /// Called by the test: suspends until the hook has been entered.
    func awaitEntry() async {
      guard !entered else { return }
      await withCheckedContinuation { entryWaiter = $0 }
    }

    /// Called by the test after cancelling: unparks the stub hook.
    func release() {
      released = true
      releaseWaiter?.resume()
      releaseWaiter = nil
    }
  }

  // MARK: - Account validation

  @Test("Non-crypto account → providerMalformedResponse")
  func nonCryptoAccountThrows() async throws {
    let alchemy = RecordingAlchemyClientStub()
    let (engine, _) = makeEngine(alchemy: alchemy)
    let account = Account(
      name: "Bank",
      type: .bank,
      instrument: .AUD,
      walletAddress: Self.wallet,
      chainId: 1)

    await #expect(throws: WalletSyncError.self) {
      _ = try await engine.build(account: account, chain: .ethereum)
    }
    #expect(alchemy.recordedCalls.isEmpty)
  }

  @Test("Missing walletAddress → providerMalformedResponse")
  func missingWalletAddressThrows() async throws {
    let alchemy = RecordingAlchemyClientStub()
    let (engine, _) = makeEngine(alchemy: alchemy)
    var account = makeCryptoAccount(walletAddress: Self.wallet, chain: .ethereum)
    account.walletAddress = nil

    await #expect(throws: WalletSyncError.self) {
      _ = try await engine.build(account: account, chain: .ethereum)
    }
    #expect(alchemy.recordedCalls.isEmpty)
  }

  @Test("Empty walletAddress → providerMalformedResponse")
  func emptyWalletAddressThrows() async throws {
    let alchemy = RecordingAlchemyClientStub()
    let (engine, _) = makeEngine(alchemy: alchemy)
    var account = makeCryptoAccount(walletAddress: Self.wallet, chain: .ethereum)
    account.walletAddress = ""

    await #expect(throws: WalletSyncError.self) {
      _ = try await engine.build(account: account, chain: .ethereum)
    }
    #expect(alchemy.recordedCalls.isEmpty)
  }

}

extension WalletSyncEngineTests {
  // MARK: - Head block

  @Test("Head block is the safe head, including when some transfers are above it")
  func headBlockTracksSafeHead() async throws {
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setSafeHead(25)
    alchemy.setTransfersResponse(
      .transfers([
        makeAlchemyTransfer(
          hash: "0xa", from: Self.counterparty, to: Self.wallet,
          category: .erc20, contractAddress: "0xt1", decimalsHex: "0x12",
          blockNum: "0x10"),  // 16
        makeAlchemyTransfer(
          hash: "0xb", from: Self.counterparty, to: Self.wallet,
          category: .erc20, contractAddress: "0xt2", decimalsHex: "0x12",
          blockNum: "0x20"),  // 32
        makeAlchemyTransfer(
          hash: "0xc", from: Self.counterparty, to: Self.wallet,
          category: .erc20, contractAddress: "0xt3", decimalsHex: "0x12",
          blockNum: "0x18"),  // 24
      ]))
    let (engine, _) = makeEngine(alchemy: alchemy)
    let account = makeCryptoAccount(walletAddress: Self.wallet, chain: .ethereum)

    let result = try await engine.build(account: account, chain: .ethereum)
    #expect(result.headBlockNumber == 25)
    #expect(result.candidates.count == 2)
    #expect(alchemy.recordedCalls.first?.toBlock == 25)
  }

  @Test
  func malformedTransferBlockFailsBuild() async throws {
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setTransfersResponse(
      .transfers([
        makeAlchemyTransfer(
          hash: "0xa", from: Self.counterparty, to: Self.wallet, category: .erc20,
          contractAddress: "0xtoken", decimalsHex: "0x12", blockNum: "invalid")
      ]))
    let (engine, _) = makeEngine(alchemy: alchemy)
    let account = makeCryptoAccount(walletAddress: Self.wallet, chain: .ethereum)
    await #expect(throws: WalletSyncError.self) {
      try await engine.build(account: account, chain: .ethereum)
    }
  }

  @Test("Provider head below prior checkpoint preserves prior checkpoint")
  func headBlockFallsBackToPriorCheckpoint() async throws {
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setSafeHead(1100)
    alchemy.setTransfersResponse(.transfers([]))
    let syncState = RecordingWalletSyncStateRepository()
    let account = makeCryptoAccount(walletAddress: Self.wallet, chain: .ethereum)
    syncState.seed(
      WalletSyncState(
        id: account.id,
        lastSyncedBlockNumber: 1234,
        lastSyncedAt: Date(timeIntervalSince1970: 1_700_000_000),
        lastError: nil))
    let (engine, _) = makeEngine(alchemy: alchemy, syncState: syncState)

    let result = try await engine.build(account: account, chain: .ethereum)
    #expect(result.headBlockNumber == 1234)
  }

  @Test("No transfers + no prior checkpoint → safe head")
  func headBlockGenesisAdvancesToSafeHead() async throws {
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setTransfersResponse(.transfers([]))
    let (engine, _) = makeEngine(alchemy: alchemy)
    let account = makeCryptoAccount(walletAddress: Self.wallet, chain: .ethereum)

    let result = try await engine.build(account: account, chain: .ethereum)
    #expect(result.headBlockNumber == 200_000_000)
  }

  // MARK: - Read-only invariant

  @Test("End-to-end run never writes to WalletSyncStateRepository")
  func endToEndDoesNotWriteRepositories() async throws {
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setTransfersResponse(
      .transfers([
        makeAlchemyTransfer(
          hash: "0xa", from: Self.counterparty, to: Self.wallet, category: .erc20,
          contractAddress: "0xtoken", decimalsHex: "0x12"),
        makeAlchemyTransfer(
          hash: "0xb", from: Self.wallet, to: Self.counterparty, category: .erc20,
          contractAddress: "0xtoken", decimalsHex: "0x12", uniqueIdSuffix: "1"),
      ]))
    let syncState = RecordingWalletSyncStateRepository()
    let (engine, _) = makeEngine(alchemy: alchemy, syncState: syncState)
    let account = makeCryptoAccount(walletAddress: Self.wallet, chain: .ethereum)

    _ = try await engine.build(account: account, chain: .ethereum)

    #expect(syncState.saveCount == 0)
    #expect(syncState.deleteCount == 0)
  }
}
