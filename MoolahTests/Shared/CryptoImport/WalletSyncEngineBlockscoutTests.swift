// MoolahTests/Shared/CryptoImport/WalletSyncEngineBlockscoutTests.swift
import Foundation
import Testing

@testable import Moolah

/// Behavioural tests for `WalletSyncEngine`'s Blockscout integration:
/// Alchemy native rows are dropped and Blockscout is the authoritative
/// native-ETH index; Blockscout failures propagate as `WalletSyncError`
/// without fallback; the reorg-adjusted `fromBlock` is forwarded to
/// Blockscout the same way it is to Alchemy.
@Suite("WalletSyncEngine — Blockscout integration")
struct WalletSyncEngineBlockscoutTests {
  private func makeEngine(
    alchemy: RecordingAlchemyClientStub = .init(),
    blockExplorer: RecordingBlockExplorerClientStub = BlockExplorerTestDoubles.empty,
    syncState: RecordingWalletSyncStateRepository = .init()
  ) -> WalletSyncEngine {
    let subject = makeDiscoverySubject()
    return WalletSyncEngine(
      alchemy: alchemy,
      blockExplorer: blockExplorer,
      discovery: subject.service,
      walletSyncState: syncState,
      checkpoints: InMemoryWalletSyncCheckpointRepository(),
      importOriginFactory: { accountId in makeWalletImportOrigin(for: accountId) })
  }

  @Test("Alchemy external rows dropped; Blockscout native + Alchemy ERC-20 kept")
  func filtersAlchemyToErc20AndSourcesNativeFromBlockscout() async throws {
    let wallet = "0xa4b572ea1b6f734fc88a0a004c5301f8dad54d60"
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setTransfersResponse(
      .transfers([
        AlchemyTransfer(
          hash: "0xNAT", uniqueId: "0xNAT:external:0", from: wallet, to: "0xD",
          category: .external, asset: nil,
          rawContract: .init(address: nil, decimal: nil, rawValue: "0x1"),
          metadata: .init(blockTimestamp: "2024-09-12T12:00:00.000000Z"), blockNum: "0x64"),
        AlchemyTransfer(
          hash: "0xERC", uniqueId: "0xERC:erc20:0", from: "0xS", to: wallet,
          category: .erc20, asset: "USDC",
          rawContract: .init(address: "0xtoken", decimal: "0x6", rawValue: "0xf4240"),
          metadata: .init(blockTimestamp: "2024-09-12T12:00:00.000000Z"), blockNum: "0x65"),
      ]))
    alchemy.setReceiptResponse(
      .receipt(
        AlchemyTransactionReceipt(
          hash: "0xNAT", gasUsed: 21_000, effectiveGasPrice: 1_000_000_000, from: wallet
        )), for: "0xNAT")
    let blockscout = RecordingBlockExplorerClientStub()
    blockscout.setNative(
      .txs([
        BlockscoutTransaction(
          hash: "0xNAT", blockNumber: 100, timestamp: "2024-09-12T12:00:00.000000Z",
          from: .init(hash: wallet), to: .init(hash: "0xD"),
          value: "1", status: "ok", result: "success")
      ]))
    let engine = makeEngine(alchemy: alchemy, blockExplorer: blockscout)
    let result = try await engine.build(
      account: makeCryptoAccount(walletAddress: wallet, chain: .ethereum), chain: .ethereum)
    let externalIds = result.candidates.flatMap { $0.transaction.legs.map(\.externalId) }
    #expect(externalIds.contains("0xERC:erc20:0"))  // Alchemy ERC-20 kept
    #expect(externalIds.contains("0xNAT:external:0"))  // native from Blockscout
    #expect(externalIds.filter { $0 == "0xNAT:external:0" }.count == 1)  // no double-count
  }

  @Test("Blockscout failure propagates as WalletSyncError, not swallowed")
  func blockscoutFailurePropagatesAsWalletSyncError() async throws {
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setTransfersResponse(.transfers([]))
    let blockscout = RecordingBlockExplorerClientStub()
    blockscout.setNative(
      .failure(WalletSyncError.network(underlyingDescription: "blockscout down")))
    let engine = makeEngine(alchemy: alchemy, blockExplorer: blockscout)
    await #expect(throws: WalletSyncError.self) {
      _ = try await engine.build(
        account: makeCryptoAccount(walletAddress: "0xabc", chain: .ethereum), chain: .ethereum)
    }
  }

  @Test("Native wrap (ETH→WETH) pairs with the synthesized WETH leg into one trade")
  func wrapSynthesizesPairedTradeLegs() async throws {
    let wallet = "0x1111111111111111111111111111111111111111"
    let weth = "0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2"
    let depositTopic =
      "0xe1fffcc4923d04b559f4d29a8bfc6cda04eb5b0d3c460751c2402c5c5cc9109c"
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setTransfersResponse(.transfers([]))
    alchemy.setReceiptResponse(
      .receipt(
        AlchemyTransactionReceipt(
          hash: "0xwrap",
          gasUsed: Decimal(21_000),
          effectiveGasPrice: Decimal(1_000_000_000),
          from: wallet,
          logs: [
            ReceiptLog(
              address: weth,
              topics: [depositTopic, RPCHex.addressTopic(wallet)],
              data: "0xde0b6b3a7640000",
              logIndex: 3)
          ])),
      for: "0xwrap")
    let blockscout = RecordingBlockExplorerClientStub()
    blockscout.setNative(
      .txs([
        BlockscoutTransaction(
          hash: "0xwrap", blockNumber: 100, timestamp: "2024-09-12T12:00:00.000000Z",
          from: .init(hash: wallet), to: .init(hash: weth),
          value: "1000000000000000000", status: "ok", result: "success")
      ]))
    let engine = makeEngine(alchemy: alchemy, blockExplorer: blockscout)

    let result = try await engine.build(
      account: makeCryptoAccount(walletAddress: wallet, chain: .ethereum), chain: .ethereum)

    #expect(result.candidates.count == 1)
    let transaction = try #require(result.candidates.first?.transaction)
    let ethLeg = try #require(transaction.legs.first { $0.externalId == "0xwrap:external:0" })
    let wethLeg = try #require(transaction.legs.first { $0.externalId == "0xwrap:erc20:3" })
    #expect(ethLeg.type == .trade)
    #expect(wethLeg.type == .trade)
    #expect(ethLeg.instrument == ChainConfig.ethereum.nativeInstrument)
    #expect(ethLeg.quantity < 0)  // ETH leaves the wallet
    #expect(wethLeg.quantity > 0)  // WETH is credited back
    // The wrap's receipt is fetched once by WrapUnwrapDetector and shared
    // with TransferEventBuilder's gas-leg coalescer via prefetchedReceipts
    // — it must not be fetched a second time for the same outbound hash.
    #expect(alchemy.recordedReceiptCalls.filter { $0 == "0xwrap" }.count == 1)
  }

  @Test("Blockscout receives reorg-adjusted fromBlock from prior sync state")
  func blockscoutReceivesReorgAdjustedFromBlock() async throws {
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setTransfersResponse(.transfers([]))
    let blockscout = RecordingBlockExplorerClientStub()
    let syncState = RecordingWalletSyncStateRepository()
    let account = makeCryptoAccount(walletAddress: "0xabc", chain: .ethereum)
    syncState.seed(
      WalletSyncState(
        id: account.id,
        lastSyncedBlockNumber: 100,
        lastSyncedAt: Date(timeIntervalSince1970: 1_700_000_000),
        lastError: nil))
    let engine = makeEngine(alchemy: alchemy, blockExplorer: blockscout, syncState: syncState)

    _ = try await engine.build(account: account, chain: .ethereum)

    #expect(blockscout.recordedNativeCalls.first?.fromBlock == 68)  // 100 - 32
    #expect(blockscout.recordedInternalCalls.first?.fromBlock == 68)  // 100 - 32
  }
  @Test(arguments: ChainConfig.all)
  func singleShotBoundsAllSourcesToExplorerHead(chain: ChainConfig) async throws {
    let start = chain.earliestScannableBlock
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setSafeHead(start + 150)
    alchemy.setTransfersResponse(.transfers([]))
    let blockscout = RecordingBlockExplorerClientStub()
    blockscout.setIndexedHead(start + 140)
    let engine = makeEngine(alchemy: alchemy, blockExplorer: blockscout)
    let account = makeCryptoAccount(walletAddress: "0xabc", chain: chain)
    let result = try await engine.build(account: account, chain: chain)
    #expect(blockscout.recordedNativeCalls.first?.fromBlock == start)
    #expect(blockscout.recordedNativeCalls.first?.toBlock == start + 139)
    #expect(blockscout.recordedInternalCalls.first?.toBlock == start + 139)
    #expect(alchemy.recordedCalls.first?.toBlock == start + 139)
    #expect(result.headBlockNumber == start + 139)
  }

  @Test(arguments: ChainConfig.all)
  func singleShotBoundsAllSourcesToChainSafeHead(chain: ChainConfig) async throws {
    let head = chain.earliestScannableBlock + 100
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setSafeHead(head)
    alchemy.setTransfersResponse(.transfers([]))
    let blockscout = RecordingBlockExplorerClientStub()
    blockscout.setIndexedHead(head + 50)
    let engine = makeEngine(alchemy: alchemy, blockExplorer: blockscout)
    let result = try await engine.build(
      account: makeCryptoAccount(walletAddress: "0xabc", chain: chain), chain: chain)
    #expect(blockscout.recordedNativeCalls.first?.toBlock == head)
    #expect(blockscout.recordedInternalCalls.first?.toBlock == head)
    #expect(alchemy.recordedCalls.first?.toBlock == head)
    #expect(result.headBlockNumber == head)
  }

}

extension WalletSyncEngineBlockscoutTests {
  @Test
  func singleShotImportsOnlyThroughIndexedInternalPrefix() async throws {
    let wallet = "0xabc"
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setSafeHead(200)
    alchemy.setTransfersResponse(
      .transfers([
        makeAlchemyTransfer(
          hash: "0xerc20before", from: "0xother", to: wallet, category: .erc20,
          contractAddress: "0xtoken", decimalsHex: "0x12", blockNum: "0x63"),
        makeAlchemyTransfer(
          hash: "0xerc20after", from: "0xother", to: wallet, category: .erc20,
          contractAddress: "0xtoken", decimalsHex: "0x12", blockNum: "0x65"),
      ]))
    let blockscout = RecordingBlockExplorerClientStub()
    blockscout.setPendingInternalBlock(100)
    blockscout.setInternal(
      .txs([
        BlockscoutInternalTx(
          transactionHash: "0xinternalbefore", blockNumber: 75,
          timestamp: "2024-09-12T12:00:00Z", from: .init(hash: "0xother"),
          to: .init(hash: wallet), value: "100", index: 1, success: true),
        BlockscoutInternalTx(
          transactionHash: "0xinternalafter", blockNumber: 120,
          timestamp: "2024-09-12T12:00:00Z", from: .init(hash: "0xother"),
          to: .init(hash: wallet), value: "100", index: 1, success: true),
      ]))
    let engine = makeEngine(alchemy: alchemy, blockExplorer: blockscout)
    let account = makeCryptoAccount(walletAddress: wallet, chain: .ethereum)

    let result = try await engine.build(account: account, chain: .ethereum)
    #expect(result.headBlockNumber == 99)
    #expect(result.isIndexingPending)
    #expect(blockscout.recordedNativeCalls.first?.toBlock == 99)
    #expect(alchemy.recordedCalls.first?.toBlock == 99)
    let ids = result.candidates.flatMap { $0.transaction.legs.map(\.externalId) }
    #expect(ids.contains("0xinternalbefore:internal:1"))
    #expect(ids.contains { $0?.hasPrefix("0xerc20before:") == true })
    #expect(ids.count == 2)
  }

  @Test
  func singleShotPendingFirstBlockPreservesPriorCheckpoint() async throws {
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setSafeHead(200)
    let blockscout = RecordingBlockExplorerClientStub()
    let syncState = RecordingWalletSyncStateRepository()
    let account = makeCryptoAccount(walletAddress: "0xabc", chain: .ethereum)
    syncState.seed(
      WalletSyncState(
        id: account.id, lastSyncedBlockNumber: 150, lastSyncedAt: .distantPast, lastError: nil))
    blockscout.setPendingInternalBlock(118)  // First block in the 32-block overlap.
    let engine = makeEngine(alchemy: alchemy, blockExplorer: blockscout, syncState: syncState)

    let result = try await engine.build(account: account, chain: .ethereum)
    #expect(result.headBlockNumber == 150)
    #expect(result.isIndexingPending)
    #expect(result.candidates.isEmpty)
    #expect(blockscout.recordedNativeCalls.isEmpty)
    #expect(alchemy.recordedCalls.isEmpty)

    syncState.seed(
      WalletSyncState(
        id: account.id, lastSyncedBlockNumber: 150, lastSyncedAt: .distantPast,
        lastError: .blockscoutIndexingPending))
    blockscout.setIndexedHead(140)
    let lagging = try await engine.build(account: account, chain: .ethereum)
    #expect(lagging.headBlockNumber == 150)
    #expect(lagging.isIndexingPending)
    #expect(alchemy.recordedCalls.isEmpty)
  }

  @Test
  func signedTransactionReceiptFailurePreventsCheckpoint() async throws {
    let wallet = "0xwallet"
    let alchemy = RecordingAlchemyClientStub()
    alchemy.setTransfersResponse(.transfers([]))
    alchemy.setReceiptResponse(
      .failure(WalletSyncError.network(underlyingDescription: "offline")), for: "0xapprove")
    let blockscout = RecordingBlockExplorerClientStub()
    blockscout.setNative(
      .txs([
        BlockscoutTransaction(
          hash: "0xapprove", blockNumber: 100, timestamp: "2024-09-12T12:00:00Z",
          from: .init(hash: wallet), to: .init(hash: "0xcontract"), value: "0",
          status: "ok", result: "success")
      ]))
    let engine = makeEngine(alchemy: alchemy, blockExplorer: blockscout)
    let account = makeCryptoAccount(walletAddress: wallet, chain: .ethereum)
    await #expect(throws: WalletSyncError.self) {
      try await engine.build(account: account, chain: .ethereum)
    }

    alchemy.setReceiptResponse(
      .receipt(
        AlchemyTransactionReceipt(
          hash: "0xapprove", gasUsed: 21_000, effectiveGasPrice: 1_000_000_000, from: wallet
        )), for: "0xapprove")
    let result = try await engine.build(account: account, chain: .ethereum)
    #expect(result.candidates.first?.transaction.legs.first?.externalId == "0xapprove:gas")
  }
}
