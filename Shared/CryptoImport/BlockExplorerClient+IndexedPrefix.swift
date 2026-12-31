// Shared/CryptoImport/BlockExplorerClient+IndexedPrefix.swift
import Foundation

/// A contiguous range of internal transactions that Blockscout reported
/// complete, including blocks without wallet activity.
struct BlockscoutIndexedInternalTransactions: Sendable {
  let transactions: [BlockscoutInternalTx]
  let throughBlock: UInt64
}

extension BlockExplorerClient {
  /// Find the longest complete prefix of the requested range. Status 2 is
  /// Blockscout's structured pending-index response. Split only those
  /// ranges, checking the older half first, until the first pending block
  /// is isolated. Accept complete empty ranges and never scan past a gap.
  /// Every successful subrange is disjoint, so its rows are fetched once.
  func indexedInternalTransactions(
    chain: ChainConfig, walletAddress: String, fromBlock: UInt64, toBlock: UInt64
  ) async throws -> BlockscoutIndexedInternalTransactions? {
    guard fromBlock <= toBlock else { return nil }
    var remaining = [fromBlock...toBlock]
    var transactions: [BlockscoutInternalTx] = []
    var throughBlock: UInt64?
    while let range = remaining.popLast() {
      try Task.checkCancellation()
      do {
        let rows = try await internalTransactions(
          chain: chain,
          walletAddress: walletAddress,
          fromBlock: range.lowerBound,
          toBlock: range.upperBound)
        transactions.append(contentsOf: rows)
        throughBlock = range.upperBound
      } catch let error as WalletSyncError {
        guard error.isBlockscoutIndexingPending else { throw error }
        guard range.lowerBound < range.upperBound else { break }
        let midpoint = range.lowerBound + (range.upperBound - range.lowerBound) / 2
        remaining.append((midpoint + 1)...range.upperBound)
        remaining.append(range.lowerBound...midpoint)
      }
    }
    try Task.checkCancellation()
    guard let throughBlock else { return nil }
    return BlockscoutIndexedInternalTransactions(
      transactions: transactions, throughBlock: throughBlock)
  }
}
