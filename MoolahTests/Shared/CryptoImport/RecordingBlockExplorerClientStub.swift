// MoolahTests/Shared/CryptoImport/RecordingBlockExplorerClientStub.swift
import Foundation

@testable import Moolah

/// Scriptable, recording `BlockExplorerClient` stub. Provides the same
/// lock-discipline as `RecordingAlchemyClientStub`: all mutable state
/// lives behind an `NSLock` so `@unchecked Sendable` is safe even under
/// Swift Testing's parallel-suite execution. Defaults to empty results so
/// engine tests that don't exercise Blockscout compile and run without any
/// extra setup.
final class RecordingBlockExplorerClientStub: BlockExplorerClient, @unchecked Sendable {
  struct BlockExplorerCall: Sendable, Hashable {
    let chainId: Int
    let walletAddress: String
    let fromBlock: UInt64
    let toBlock: UInt64
  }

  enum NativeResponse: Sendable {
    case txs([BlockscoutTransaction])
    case failure(any Error)
  }
  enum InternalResponse: Sendable {
    case txs([BlockscoutInternalTx])
    case failure(any Error)
  }

  private let lock = NSLock()
  private var native: NativeResponse = .txs([])
  private var indexedBlock: UInt64 = 200_000_001
  private var internalTx: InternalResponse = .txs([])
  private var pendingInternalBlock: UInt64?
  private var nativeCalls: [BlockExplorerCall] = []
  private var internalCalls: [BlockExplorerCall] = []

  func indexedHead(chain: ChainConfig) async throws -> UInt64 {
    lock.withLock { indexedBlock }
  }

  func setIndexedHead(_ block: UInt64) {
    lock.withLock { indexedBlock = block }
  }

  func setNative(_ response: NativeResponse) { lock.withLock { self.native = response } }
  func setInternal(_ response: InternalResponse) { lock.withLock { self.internalTx = response } }

  func setPendingInternalBlock(_ block: UInt64?) {
    lock.withLock { pendingInternalBlock = block }
  }

  var recordedNativeCalls: [BlockExplorerCall] {
    lock.withLock { nativeCalls }
  }

  var recordedInternalCalls: [BlockExplorerCall] {
    lock.withLock { internalCalls }
  }

  func nativeTransactions(
    chain: ChainConfig, walletAddress: String, fromBlock: UInt64, toBlock: UInt64
  ) async throws -> [BlockscoutTransaction] {
    let response = lock.withLock { () -> NativeResponse in
      nativeCalls.append(
        BlockExplorerCall(
          chainId: chain.chainId,
          walletAddress: walletAddress,
          fromBlock: fromBlock, toBlock: toBlock))
      return native
    }
    switch response {
    case .txs(let txs): return txs
    case .failure(let error): throw error
    }
  }

  func internalTransactions(
    chain: ChainConfig, walletAddress: String, fromBlock: UInt64, toBlock: UInt64
  ) async throws -> [BlockscoutInternalTx] {
    let response = lock.withLock { () -> InternalResponse in
      internalCalls.append(
        BlockExplorerCall(
          chainId: chain.chainId,
          walletAddress: walletAddress,
          fromBlock: fromBlock, toBlock: toBlock))
      if let block = pendingInternalBlock, (fromBlock...toBlock).contains(block) {
        return .failure(
          WalletSyncError.providerError(
            stage: "blockscout.internalTransactions", code: 2, message: "changed provider wording"))
      }
      return internalTx
    }
    switch response {
    case .txs(let txs):
      return txs.filter {
        $0.blockNumber >= 0 && (fromBlock...toBlock).contains(UInt64($0.blockNumber))
      }
    case .failure(let error): throw error
    }
  }
}

/// Shared empty Blockscout stub for engine-construction sites that
/// don't exercise the Blockscout path.
///
/// Returns a **fresh** `RecordingBlockExplorerClientStub` on every access.
/// Tests that need to observe recorded calls must capture the instance before
/// passing it to the engine — asserting on `BlockExplorerTestDoubles.empty`
/// directly would always see an empty call list (a different instance).
enum BlockExplorerTestDoubles {
  static var empty: RecordingBlockExplorerClientStub { RecordingBlockExplorerClientStub() }
}
