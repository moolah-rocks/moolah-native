// Shared/CryptoImport/BlockscoutWireFormat.swift
import Foundation

enum BlockscoutWireFormat {}

/// A bounded Etherscan-compatible Blockscout response. A successful or
/// explicitly empty result must carry an array. Pending/error responses
/// cannot establish a complete history and their rows must not be imported.
struct BlockscoutRPCPage: Decodable, Sendable {
  let status: String
  let message: String
  let result: [BlockscoutRPCRow]
}

extension BlockscoutRPCPage {
  private enum CodingKeys: String, CodingKey {
    case status, message, result
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    status = try container.decode(String.self, forKey: .status)
    // Pending status is authoritative regardless of the provider's message
    // or partial result shape.
    if status == "2" {
      message = ""
      result = []
      return
    }
    message = try container.decode(String.self, forKey: .message)
    if status == "1" || (status == "0" && Self.emptyMessages.contains(message)) {
      result = try container.decode([BlockscoutRPCRow].self, forKey: .result)
    } else {
      result = []
    }
  }

  private static let emptyMessages = ["No transactions found", "No internal transactions found"]
}

/// Shared wire fields of txlist and txlistinternal. Normalizes decimal
/// quantities, Unix timestamps and the provider's stable internal index.
struct BlockscoutRPCRow: Decodable, Sendable {
  let blockNumber: String
  let timeStamp: String
  let from: String
  let to: String
  let contractAddress: String?
  let value: String
  let isError: String
  let hash: String?
  let transactionHash: String?
  let index: String?

  func nativeTransaction() throws -> BlockscoutTransaction {
    let stage = "blockscout.transactions"
    guard let hash, !hash.isEmpty else {
      throw WalletSyncError.providerMalformedResponse(stage: stage)
    }
    return BlockscoutTransaction(
      hash: hash,
      blockNumber: try parsedBlock(stage: stage),
      timestamp: try parsedTimestamp(stage: stage),
      from: BlockscoutAddress(hash: from),
      to: recipient,
      value: try parsedValue(stage: stage),
      status: try parsedSuccess(stage: stage) ? "ok" : "error",
      result: nil)
  }

  func internalTransaction() throws -> BlockscoutInternalTx {
    let stage = "blockscout.internalTransactions"
    guard let transactionHash, !transactionHash.isEmpty,
      let index, let ordinal = Int(index), ordinal >= 0
    else {
      throw WalletSyncError.providerMalformedResponse(stage: stage)
    }
    return BlockscoutInternalTx(
      transactionHash: transactionHash,
      blockNumber: try parsedBlock(stage: stage),
      timestamp: try parsedTimestamp(stage: stage),
      from: BlockscoutAddress(hash: from),
      to: recipient,
      value: try parsedValue(stage: stage),
      index: ordinal,
      success: try parsedSuccess(stage: stage))
  }

  private var recipient: BlockscoutAddress? {
    let address = to.isEmpty ? contractAddress : to
    guard let address, !address.isEmpty else { return nil }
    return BlockscoutAddress(hash: address)
  }

  private func parsedBlock(stage: String) throws -> Int {
    guard let block = Int(blockNumber), block >= 0 else {
      throw WalletSyncError.providerMalformedResponse(stage: stage)
    }
    return block
  }

  private func parsedTimestamp(stage: String) throws -> String {
    guard let seconds = Int64(timeStamp), seconds >= 0 else {
      throw WalletSyncError.providerMalformedResponse(stage: stage)
    }
    let date = Date(timeIntervalSince1970: TimeInterval(seconds))
    guard date <= Date.distantFuture else {
      throw WalletSyncError.providerMalformedResponse(stage: stage)
    }
    return date.ISO8601Format()
  }

  private func parsedValue(stage: String) throws -> String {
    guard !value.isEmpty,
      value.utf8.allSatisfy({ (48...57).contains($0) }),
      value.drop(while: { $0 == "0" }).count <= 38
    else {
      throw WalletSyncError.providerMalformedResponse(stage: stage)
    }
    return value
  }

  private func parsedSuccess(stage: String) throws -> Bool {
    switch isError {
    case "0": return true
    case "1": return false
    default: throw WalletSyncError.providerMalformedResponse(stage: stage)
    }
  }
}

/// Normalized address used by the native transfer adapter.
struct BlockscoutAddress: Sendable, Hashable {
  let hash: String
}

/// Normalized native transaction. `value` is wei as
/// a decimal string. Success is derived from `status`/`result` so a
/// reverted tx is still enumerated (it paid gas —
/// https://github.com/moolah-rocks/moolah-native/issues/919).
struct BlockscoutTransaction: Sendable, Hashable {
  let hash: String
  let blockNumber: Int
  let timestamp: String?
  let from: BlockscoutAddress
  let to: BlockscoutAddress?
  let value: String
  let status: String?
  let result: String?

  /// `true` unless the receipt status / execution result indicates a
  /// revert. Blockscout uses `status:"ok"|"error"` and a textual
  /// `result` (`"success"` vs an error string). A failed tx is still a
  /// real signed tx that paid gas, so this only affects the *value*
  /// leg, never whether the tx contributes a gas leg.
  var isSuccess: Bool {
    if let status { return status.lowercased() == "ok" }
    if let result { return result.lowercased() == "success" }
    return true
  }
}

/// Normalized internal transaction. `index` is
/// Blockscout's stable per-call ordinal — used to build a deterministic
/// `externalId` so re-syncs dedup idempotently.
struct BlockscoutInternalTx: Sendable, Hashable {
  let transactionHash: String
  let blockNumber: Int
  let timestamp: String?
  let from: BlockscoutAddress
  let to: BlockscoutAddress?
  let value: String
  let index: Int
  let success: Bool

}
