// MoolahTests/Shared/CryptoImport/BlockscoutWireFormatDecodingTests.swift
import Foundation
import Testing

@testable import Moolah

@Suite("Blockscout wire-format decoding")
struct BlockscoutWireFormatDecodingTests {
  private func decodeTxPage(_ fixture: String) throws -> BlockscoutRPCPage {
    let data = try AlchemyTestSupport.loadFixture(fixture)
    return try JSONDecoder().decode(BlockscoutRPCPage.self, from: data)
  }

  @Test
  func decodesValueTransaction() throws {
    let page = try decodeTxPage("blockscout-tx-value")
    let transaction = try #require(page.result.first).nativeTransaction()
    #expect(
      transaction.hash
        == "0x7ce005a7bc9ca2d793ee9e57426f4103b06c2d02e8505f791b2291d9aa202df1")
    #expect(transaction.blockNumber == 19_002_820)
    #expect(transaction.value == "90000000000000000")
    #expect(transaction.timestamp == "2024-01-14T04:44:11Z")
    #expect(transaction.isSuccess == true)
  }

  @Test
  func decodesApproveAsZeroValueSuccess() throws {
    let page = try decodeTxPage("blockscout-tx-approve")
    let transaction = try #require(page.result.first).nativeTransaction()
    #expect(transaction.blockNumber == 21_833_612)
    #expect(transaction.value == "0")
    #expect(transaction.isSuccess == true)
    #expect(transaction.to != nil)
  }

  @Test
  func decodesFailedTransaction() throws {
    let page = try decodeTxPage("blockscout-tx-failed")
    let transaction = try #require(page.result.first).nativeTransaction()
    #expect(transaction.isSuccess == false)
  }

  @Test
  func decodesInternalTransfer() throws {
    let data = try AlchemyTestSupport.loadFixture("blockscout-internal")
    let page = try JSONDecoder().decode(BlockscoutRPCPage.self, from: data)
    let itx = try #require(page.result.first).internalTransaction()
    #expect(
      itx.transactionHash
        == "0x039e6d039d65a078bdd90df9e27e73efae745e26ddb32fae42ac99e1f1da55c3")
    #expect(itx.value == "809501222242281153")
    #expect(itx.index == 12)
    #expect(itx.success)
    #expect(itx.timestamp == "2024-11-30T05:22:11Z")
  }

  @Test(arguments: ["-1", "invalid", "1705207451000", String(Int64.max)])
  func rejectsInvalidTimestamp(timestamp: String) throws {
    let row = BlockscoutRPCRow(
      blockNumber: "123", timeStamp: timestamp, from: "0xfrom", to: "0xto",
      contractAddress: nil, value: "1", isError: "0", hash: "0xhash",
      transactionHash: "0xhash", index: "1")
    #expect(throws: WalletSyncError.self) { try row.nativeTransaction() }
    #expect(throws: WalletSyncError.self) { try row.internalTransaction() }
  }

  @Test(arguments: ["", "-1", "invalid", String(repeating: "9", count: 39)])
  func rejectsInvalidValue(value: String) throws {
    let row = BlockscoutRPCRow(
      blockNumber: "123", timeStamp: "1705207451", from: "0xfrom", to: "0xto",
      contractAddress: nil, value: value, isError: "0", hash: "0xhash",
      transactionHash: "0xhash", index: "1")
    #expect(throws: WalletSyncError.self) { try row.nativeTransaction() }
    #expect(throws: WalletSyncError.self) { try row.internalTransaction() }
  }

  @Test(arguments: [
    #"{"status":"1","message":"OK"}"#, #"{"status":"1","message":"OK","result":null}"#,
  ])
  func missingSuccessfulResultIsMalformed(json: String) {
    let data = Data(json.utf8)
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(BlockscoutRPCPage.self, from: data)
    }
  }
}
