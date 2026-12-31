// MoolahTests/Shared/CryptoImport/LiveBlockscoutClientTests.swift
import Foundation
import Testing

@testable import Moolah

@Suite("LiveBlockscoutClient", .serialized)
struct LiveBlockscoutClientTests {
  private func makeClient(
    apiKeyProvider: @escaping @Sendable () -> String? = { "proapi_test" },
    handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
  ) -> LiveBlockscoutClient {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [BlockscoutURLProtocolStub.self]
    let session = URLSession(configuration: config)
    BlockscoutURLProtocolStub.requestHandler = handler
    BlockscoutURLProtocolStub.lastRequest = nil
    return LiveBlockscoutClient(
      session: session, apiKeyProvider: apiKeyProvider,
      rateLimiter: RateLimiter(permitsPerSecond: 1_000))
  }

  @Test
  func nativeTransactionsHitsCorrectHostAndPath() async throws {
    let fixture = try AlchemyTestSupport.loadFixture("blockscout-tx-value")
    let client = makeClient { req in
      BlockscoutURLProtocolStub.captureRequest(req)
      return (AlchemyTestSupport.okResponse(for: req), fixture)
    }
    let txs = try await client.nativeTransactions(
      chain: .ethereum, walletAddress: "0xABC", fromBlock: 0, toBlock: 200_000_000)
    let url = try #require(BlockscoutURLProtocolStub.lastRequest?.url)
    #expect(url.host == "api.blockscout.com")
    #expect(url.path == "/v2/api")
    let params = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
    #expect(params.contains(.init(name: "chain_id", value: "1")))
    #expect(params.contains(.init(name: "action", value: "txlist")))
    #expect(params.contains(.init(name: "startblock", value: "0")))
    #expect(params.contains(.init(name: "endblock", value: "200000000")))
    #expect(
      BlockscoutURLProtocolStub.lastRequest?.value(forHTTPHeaderField: "Authorization")
        == "Bearer proapi_test")
    #expect(txs.count == 1)
  }

  @Test
  func internalTransactionsHitsCorrectPath() async throws {
    let fixture = try AlchemyTestSupport.loadFixture("blockscout-internal")
    let client = makeClient { req in
      BlockscoutURLProtocolStub.captureRequest(req)
      return (AlchemyTestSupport.okResponse(for: req), fixture)
    }
    _ = try await client.internalTransactions(
      chain: .optimism, walletAddress: "0xABC", fromBlock: 0, toBlock: 200_000_000)
    let url = try #require(BlockscoutURLProtocolStub.lastRequest?.url)
    #expect(url.host == "api.blockscout.com")
    #expect(url.path == "/v2/api")
    let params = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
    #expect(params.contains(.init(name: "chain_id", value: "10")))
    #expect(params.contains(.init(name: "action", value: "txlistinternal")))
    #expect(params.contains(.init(name: "startblock", value: "0")))
    #expect(params.contains(.init(name: "endblock", value: "200000000")))
  }

  @Test
  func indexedHeadUsesBlockscoutDatabaseHead() async throws {
    let response = Data(#"{"jsonrpc":"2.0","id":1,"result":"0x1234"}"#.utf8)
    let client = makeClient { request in
      BlockscoutURLProtocolStub.captureRequest(request)
      return (AlchemyTestSupport.okResponse(for: request), response)
    }
    #expect(try await client.indexedHead(chain: .optimism) == 0x1234)
    let url = try #require(BlockscoutURLProtocolStub.lastRequest?.url)
    let params = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
    #expect(params.contains(.init(name: "module", value: "block")))
    #expect(params.contains(.init(name: "action", value: "eth_block_number")))
  }

  @Test
  func emptyCompletedBoundedInternalHistorySucceeds() async throws {
    let response = Data(
      #"{"status":"0","message":"No internal transactions found","result":[]}"#.utf8)
    let client = makeClient { request in
      (AlchemyTestSupport.okResponse(for: request), response)
    }
    let transfers = try await client.internalTransactions(
      chain: .optimism, walletAddress: "0xabc", fromBlock: 120, toBlock: 200)
    #expect(transfers.isEmpty)
  }

  @Test
  func cappedResultSplitsRangeWithoutLosingBoundaryBlocks() async throws {
    let row =
      #"{"blockNumber":"10","timeStamp":"1700000000","hash":"0xa","from":"0xabc","to":"0xdef","value":"1","isError":"0"}"#
    let capped = Data(
      (#"{"status":"1","message":"OK","result":["#
        + Array(repeating: row, count: 10_000).joined(separator: ",") + "]}").utf8)
    let client = makeClient { request in
      let query = request.url?.query ?? ""
      if query.contains("startblock=10") && query.contains("endblock=20") {
        return (AlchemyTestSupport.okResponse(for: request), capped)
      }
      let block = query.contains("endblock=15") ? 15 : 16
      let item = row.replacingOccurrences(
        of: #""blockNumber":"10""#, with: #""blockNumber":"\#(block)""#)
      let response = Data((#"{"status":"1","message":"OK","result":["# + item + "]}").utf8)
      return (AlchemyTestSupport.okResponse(for: request), response)
    }
    let txs = try await client.nativeTransactions(
      chain: .ethereum, walletAddress: "0xabc", fromBlock: 10, toBlock: 20)
    #expect(txs.map(\.blockNumber) == [16, 15])
  }

  @Test
  func pendingInternalTransactionsFailSync() async throws {
    let response = Data(
      #"{"status":"2","message":"pending","result":[]}"#.utf8)
    let client = makeClient { request in
      (AlchemyTestSupport.okResponse(for: request), response)
    }
    let expected = WalletSyncError.providerError(
      stage: "blockscout.internalTransactions",
      code: 2,
      message: "Internal transactions in blocks 0–200000000 are still being indexed. Retry shortly."
    ).attributed(to: .blockExplorer)
    await #expect(throws: expected) {
      _ = try await client.internalTransactions(
        chain: .optimism, walletAddress: "0xabc", fromBlock: 0, toBlock: 200_000_000)
    }
  }

  @Test
  func indexedPrefixStopsAtFirstPendingBlockUsingStatusCode() async throws {
    let client = makeClient { request in
      let url = try #require(request.url)
      let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
      let fromValue = try #require(items.first { $0.name == "startblock" }?.value)
      let toValue = try #require(items.first { $0.name == "endblock" }?.value)
      let from = try #require(UInt64(fromValue))
      let to = try #require(UInt64(toValue))
      let range = from...to
      let response: String
      if range.contains(19) {
        response = #"{"status":"2","message":"completely different provider wording","result":[]}"#
      } else if range.contains(15) {
        response = #"{"status":"2","result":[{"partial":"ignored"}]}"#
      } else if range.contains(10) {
        response =
          #"{"status":"1","message":"OK","result":[{"blockNumber":"10","timeStamp":"1700000000","transactionHash":"0xhash","index":"1","from":"0xabc","to":"0xdef","value":"1","isError":"0"}]}"#
      } else {
        response = #"{"status":"0","message":"No internal transactions found","result":[]}"#
      }
      return (AlchemyTestSupport.okResponse(for: request), Data(response.utf8))
    }

    let result = try await client.indexedInternalTransactions(
      chain: .optimism, walletAddress: "0xabc", fromBlock: 10, toBlock: 20)
    #expect(result?.throughBlock == 14)
    #expect(result?.transactions.map(\.blockNumber) == [10])
  }

  @Test
  func indexedPrefixPropagatesNonPendingProviderError() async throws {
    let response = Data(#"{"status":"0","message":"Unavailable","result":"error"}"#.utf8)
    let client = makeClient { request in
      (AlchemyTestSupport.okResponse(for: request), response)
    }
    await #expect(throws: WalletSyncError.self) {
      try await client.indexedInternalTransactions(
        chain: .optimism, walletAddress: "0xabc", fromBlock: 10, toBlock: 20)
    }
  }

  @Test(arguments: [nil, "", "  "] as [String?])
  func missingKeyPreventsBothRequests(apiKey: String?) async throws {
    let client = makeClient(
      apiKeyProvider: { apiKey },
      handler: { _ in
        Issue.record("Blockscout must not be called without a key")
        throw URLError(.unknown)
      })
    let expected = WalletSyncError.missingApiKey.attributed(to: .blockExplorer)
    await #expect(throws: expected) {
      _ = try await client.indexedHead(chain: .ethereum)
    }
    await #expect(throws: expected) {
      _ = try await client.nativeTransactions(
        chain: .ethereum, walletAddress: "0xabc", fromBlock: 0, toBlock: 200_000_000)
    }
    await #expect(throws: expected) {
      _ = try await client.internalTransactions(
        chain: .optimism, walletAddress: "0xabc", fromBlock: 0, toBlock: 200_000_000)
    }
  }

  @Test(arguments: [401, 403])
  func rejectedKeyIsAttributed(status: Int) async throws {
    let client = makeClient { request in
      (AlchemyTestSupport.response(for: request, statusCode: status), Data())
    }
    await #expect(throws: WalletSyncError.invalidApiKey.attributed(to: .blockExplorer)) {
      _ = try await client.nativeTransactions(
        chain: .ethereum, walletAddress: "0xabc", fromBlock: 0, toBlock: 200_000_000)
    }
  }

  @Test
  func mapsHTTP429ToRateLimited() async throws {
    let client = makeClient { req in
      (AlchemyTestSupport.response(for: req, statusCode: 429), Data())
    }
    do {
      _ = try await client.nativeTransactions(
        chain: .ethereum, walletAddress: "0xabc", fromBlock: 0, toBlock: 200_000_000)
      Issue.record("Expected WalletSyncError.rateLimited")
    } catch let error as WalletSyncError {
      guard case .rateLimited = error.kind else {
        Issue.record("Expected WalletSyncError.rateLimited, got \(error)")
        return
      }
      // expected
    } catch {
      Issue.record("Expected WalletSyncError.rateLimited, got \(error)")
    }
  }

  @Test
  func malformedJSONThrowsProviderMalformedResponse() async throws {
    let client = makeClient { req in
      (AlchemyTestSupport.okResponse(for: req), Data("not json".utf8))
    }
    do {
      _ = try await client.nativeTransactions(
        chain: .ethereum, walletAddress: "0xabc", fromBlock: 0, toBlock: 200_000_000)
      Issue.record("Expected WalletSyncError.providerMalformedResponse")
    } catch let error as WalletSyncError {
      guard case .providerMalformedResponse(let stage) = error.kind else {
        Issue.record("Expected .providerMalformedResponse, got \(error.kind)")
        return
      }
      #expect(stage == "blockscout.transactions")
      #expect(error.provider == .blockExplorer)
    } catch {
      Issue.record("Expected WalletSyncError, got \(error)")
    }
  }
}

/// Dedicated URLProtocol stub for `LiveBlockscoutClientTests`, with its own
/// static handler state so it cannot race `AlchemyURLProtocolStub` — or any
/// other suite's stub — when Swift Testing runs suites in parallel.
/// `nonisolated(unsafe)` on the statics is safe because this suite is marked
/// `.serialized` (no two tests *within this suite* touch the statics
/// concurrently) AND this stub is exclusively used by this suite: other
/// suites that stub Blockscout traffic (e.g.
/// `LiveBlockscoutClientAttributionTests`) declare their own dedicated stub
/// type rather than sharing this one, so there is no cross-suite race.
class BlockscoutURLProtocolStub: URLProtocol {
  nonisolated(unsafe) static var requestHandler:
    (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?
  nonisolated(unsafe) static var lastRequest: URLRequest?

  /// Records the request that was just received. Tests opt-in by calling
  /// this from their handler closure.
  static func captureRequest(_ request: URLRequest) {
    lastRequest = request
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let handler = BlockscoutURLProtocolStub.requestHandler else {
      client?.urlProtocol(self, didFailWithError: URLError(.unknown))
      return
    }
    do {
      let (response, data) = try handler(request)
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    } catch {
      client?.urlProtocol(self, didFailWithError: error)
    }
  }

  override func stopLoading() {}
}
