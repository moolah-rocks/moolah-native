// Shared/CryptoImport/ChainDataClient.swift
import Foundation

/// Provider-neutral seam for on-chain data (asset transfers and transaction
/// receipts). Conformers are `LiveAlchemyClient`, `DirectRPCChainClient`
/// (raw JSON-RPC), and `RoutingChainDataClient` (dispatches per chain to one
/// of the former). A protocol so `WalletSyncEngine` injects a `ChainDataClient`
/// rather than a concrete struct, and so test stubs can replace the live client.
protocol ChainDataClient: Sendable {
  /// The on-chain block tagged `safe`. A provider that cannot supply it
  /// must fail the sync rather than substituting the unsafe chain tip.
  func safeHead(chain: ChainConfig) async throws -> UInt64

  /// Safe head for the resumable windowed path, or nil for indexed
  /// providers that prefer a single bounded fetch (Alchemy).
  func currentHead(chain: ChainConfig) async throws -> UInt64?

  /// Returns transfers in the inclusive block range. A nil upper bound
  /// means resolve the safe head first. Normal wallet sync supplies a
  /// common numeric upper bound to all data providers.
  func getAssetTransfers(
    chain: ChainConfig,
    walletAddress: String,
    fromBlock: UInt64,
    toBlock: UInt64?
  ) async throws -> [AlchemyTransfer]

  /// Fetches the on-chain receipt for `hash` so the wallet sync
  /// pipeline can compute the gas-leg quantity (`gasUsed *
  /// effectiveGasPrice`). Alchemy's `alchemy_getAssetTransfers` doesn't
  /// include gas-cost data per transfer, so callers fetch one receipt
  /// per unique outbound `txHash`.
  ///
  /// Throws `WalletSyncError.providerMalformedResponse(stage:
  /// "getTransactionReceipt")` when the JSON-RPC `result` is `null`
  /// (rare — only when the hash isn't on chain yet, or the node has
  /// pruned it) or when the response payload can't be decoded.
  func getTransactionReceipt(
    chain: ChainConfig,
    hash: String
  ) async throws -> AlchemyTransactionReceipt
}
