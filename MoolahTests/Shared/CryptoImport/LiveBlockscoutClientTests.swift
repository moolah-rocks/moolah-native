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
      chain: .ethereum, walletAddress: "0xABC", fromBlock: 0)
    let url = try #require(BlockscoutURLProtocolStub.lastRequest?.url)
    #expect(url.host == "api.blockscout.com")
    #expect(url.path == "/1/api/v2/addresses/0xABC/transactions")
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
      chain: .optimism, walletAddress: "0xABC", fromBlock: 0)
    let url = try #require(BlockscoutURLProtocolStub.lastRequest?.url)
    #expect(url.host == "api.blockscout.com")
    #expect(url.path == "/10/api/v2/addresses/0xABC/internal-transactions")
  }

  @Test
  func paginatesUntilCursorAbsentAndStopsBelowFromBlock() async throws {
    // Page 1: one item at block 100, cursor → block 50.
    // Page 2: one item at block 40 (below fromBlock 45) → stop, no page 3.
    let page1 = Data(
      #"""
      {"items":[{"hash":"0xaa","block_number":100,"timestamp":"2024-01-01T00:00:00.000000Z","from":{"hash":"0xabc"},"to":{"hash":"0xdef"},"value":"10","status":"ok","result":"success"}],"next_page_params":{"block_number":50,"index":1}}
      """#.utf8)
    let page2 = Data(
      #"""
      {"items":[{"hash":"0xbb","block_number":40,"timestamp":"2024-01-01T00:00:00.000000Z","from":{"hash":"0xabc"},"to":{"hash":"0xdef"},"value":"10","status":"ok","result":"success"}],"next_page_params":{"block_number":10,"index":1,"items_count":50}}
      """#.utf8)
    let calls = TestCallRecorder()
    let client = makeClient { req in
      #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer proapi_test")
      calls.record(request: req)
      let hasCursor = req.url?.query?.contains("block_number=50") ?? false
      return (AlchemyTestSupport.okResponse(for: req), hasCursor ? page2 : page1)
    }
    let txs = try await client.nativeTransactions(
      chain: .ethereum, walletAddress: "0xabc", fromBlock: 45)
    #expect(txs.map(\.hash) == ["0xaa", "0xbb"])
    #expect(calls.captured.count == 2)  // stopped: page2's last block 40 < fromBlock 45
  }

  @Test
  func pendingInternalTransactionsFailSync() async throws {
    let response = Data(
      #"{"items":[],"next_page_params":null,"meta":{"status":2,"message":"pending"}}"#.utf8)
    let client = makeClient { request in
      (AlchemyTestSupport.okResponse(for: request), response)
    }
    let expected = WalletSyncError.providerError(
      stage: "blockscout.internalTransactions",
      code: 2,
      message: "Internal transactions are still being indexed. Retry shortly."
    ).attributed(to: .blockExplorer)
    await #expect(throws: expected) {
      _ = try await client.internalTransactions(
        chain: .optimism, walletAddress: "0xabc", fromBlock: 0)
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
      _ = try await client.nativeTransactions(
        chain: .ethereum, walletAddress: "0xabc", fromBlock: 0)
    }
    await #expect(throws: expected) {
      _ = try await client.internalTransactions(
        chain: .optimism, walletAddress: "0xabc", fromBlock: 0)
    }
  }

  @Test(arguments: [401, 403])
  func rejectedKeyIsAttributed(status: Int) async throws {
    let client = makeClient { request in
      (AlchemyTestSupport.response(for: request, statusCode: status), Data())
    }
    await #expect(throws: WalletSyncError.invalidApiKey.attributed(to: .blockExplorer)) {
      _ = try await client.nativeTransactions(
        chain: .ethereum, walletAddress: "0xabc", fromBlock: 0)
    }
  }

  @Test
  func mapsHTTP429ToRateLimited() async throws {
    let client = makeClient { req in
      (AlchemyTestSupport.response(for: req, statusCode: 429), Data())
    }
    do {
      _ = try await client.nativeTransactions(
        chain: .ethereum, walletAddress: "0xabc", fromBlock: 0)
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
        chain: .ethereum, walletAddress: "0xabc", fromBlock: 0)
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
