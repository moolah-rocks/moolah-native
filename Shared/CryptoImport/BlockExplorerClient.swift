// Shared/CryptoImport/BlockExplorerClient.swift
import Foundation
import OSLog
import os

/// Block-explorer source for native-ETH enumeration. Blockscout's
/// API is indexed by *transaction* (and exposes
/// contract-internal transfers), so unlike Alchemy's Transfer-log
/// index it surfaces zero-value / `approve()` / failed signed txs
/// (#919) and OP-stack internal ETH credits (#918).
protocol BlockExplorerClient: Sendable {
  /// Highest block recorded in the explorer's index.
  func indexedHead(chain: ChainConfig) async throws -> UInt64

  /// Every mined transaction touching the address in the inclusive range,
  /// including zero-value, failed and approve transactions that paid gas.
  func nativeTransactions(
    chain: ChainConfig, walletAddress: String, fromBlock: UInt64, toBlock: UInt64
  ) async throws -> [BlockscoutTransaction]

  /// Contract-internal ETH transfers in the inclusive range. A pending
  /// indexing status fails the range so the caller can keep its checkpoint.
  func internalTransactions(
    chain: ChainConfig, walletAddress: String, fromBlock: UInt64, toBlock: UInt64
  ) async throws -> [BlockscoutInternalTx]
}

private enum BlockscoutTransactionAction: String {
  case native = "txlist"
  case internalTx = "txlistinternal"

  var stage: String {
    switch self {
    case .native: "blockscout.transactions"
    case .internalTx: "blockscout.internalTransactions"
    }
  }

  var emptyMessage: String {
    switch self {
    case .native: "No transactions found"
    case .internalTx: "No internal transactions found"
    }
  }
}

/// Live client over Blockscout's authenticated, bounded RPC API.
/// Resolves the current API key for every HTTP attempt, including retries.
struct LiveBlockscoutClient: Sendable {
  private let session: URLSession
  private let apiKeyProvider: @Sendable () -> String?
  private let rateLimiter: RateLimiter
  private let retryPolicy: HTTPRetryPolicy
  private let sleeper: @Sendable (TimeInterval) async throws -> Void
  private let logger: Logger

  init(
    session: URLSession = APIHTTPSession.shared,
    apiKeyProvider: @escaping @Sendable () -> String?,
    rateLimiter: RateLimiter,
    retryPolicy: HTTPRetryPolicy = HTTPRetryPolicy(
      honorsRetryAfterInPlace: true),
    sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = {
      try await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000))
    }
  ) {
    self.session = session
    self.apiKeyProvider = apiKeyProvider
    self.rateLimiter = rateLimiter
    self.retryPolicy = retryPolicy
    self.sleeper = sleeper
    self.logger = Logger(subsystem: "com.moolah.app", category: "BlockscoutClient")
  }

  /// The provider caps the entire RPC result window at 10,000 records.
  /// Split saturated ranges at a block boundary and fetch both halves;
  /// offset pagination cannot reach records past that limit.
  private static let resultLimit = 10_000

  private func fetchRows(
    chain: ChainConfig,
    walletAddress: String,
    range: ClosedRange<UInt64>,
    action: BlockscoutTransactionAction
  ) async throws -> [BlockscoutRPCRow] {
    let signpostID = OSSignpostID(log: Signposts.cryptoSync)
    os_signpost(
      .begin,
      log: Signposts.cryptoSync,
      name: "blockscout.fetch",
      signpostID: signpostID,
      "chain %{public}d",
      chain.chainId)
    defer {
      os_signpost(.end, log: Signposts.cryptoSync, name: "blockscout.fetch", signpostID: signpostID)
    }
    var rows: [BlockscoutRPCRow] = []
    var remaining = [range]
    while let window = remaining.popLast() {
      try Task.checkCancellation()
      let page = try await fetchPage(
        chain: chain, walletAddress: walletAddress, range: window, action: action)
      if page.count < Self.resultLimit {
        rows.append(contentsOf: page)
        continue
      }
      guard window.lowerBound < window.upperBound else {
        throw WalletSyncError.providerError(
          stage: action.stage,
          code: 0,
          message:
            "Transaction limit reached for block \(window.lowerBound). Report this block number to Moolah support."
        )
      }
      let midpoint = window.lowerBound + (window.upperBound - window.lowerBound) / 2
      remaining.append(window.lowerBound...midpoint)
      remaining.append((midpoint + 1)...window.upperBound)
    }
    return rows
  }

  private func fetchPage(
    chain: ChainConfig,
    walletAddress: String,
    range: ClosedRange<UInt64>,
    action: BlockscoutTransactionAction
  ) async throws -> [BlockscoutRPCRow] {
    let request = try buildRequest(
      chain: chain,
      module: "account",
      action: action.rawValue,
      parameters: [
        .init(name: "address", value: walletAddress),
        .init(name: "startblock", value: String(range.lowerBound)),
        .init(name: "endblock", value: String(range.upperBound)),
        .init(name: "sort", value: "desc"),
        .init(name: "page", value: "1"),
        .init(name: "offset", value: String(Self.resultLimit)),
        .init(name: "include_zero_value", value: "true"),
      ])
    let data = try await send(request: request, stage: action.stage)
    let page: BlockscoutRPCPage
    do {
      page = try JSONDecoder().decode(BlockscoutRPCPage.self, from: data)
    } catch {
      throw WalletSyncError.providerMalformedResponse(stage: action.stage)
    }
    if page.status == "2" {
      throw WalletSyncError.providerError(
        stage: action.stage,
        code: 2,
        message:
          "Internal transactions in blocks \(range.lowerBound)–\(range.upperBound) are still being indexed. Retry shortly."
      )
    }
    let items = page.result
    guard page.status == "1" || (page.status == "0" && page.message == action.emptyMessage) else {
      throw WalletSyncError.providerError(
        stage: action.stage, code: Int(page.status) ?? 0, message: page.message)
    }
    guard
      page.status == "1" || items.isEmpty,
      items.allSatisfy({ row in
        guard let block = UInt64(row.blockNumber) else { return false }
        return range.contains(block)
      })
    else {
      throw WalletSyncError.providerMalformedResponse(stage: action.stage)
    }
    return items
  }

  private func buildRequest(
    chain: ChainConfig, module: String, action: String, parameters: [URLQueryItem] = []
  ) throws -> URLRequest {
    var components = URLComponents()
    components.scheme = "https"
    components.host = "api.blockscout.com"
    components.path = "/v2/api"
    components.queryItems =
      [
        .init(name: "chain_id", value: String(chain.chainId)),
        .init(name: "module", value: module),
        .init(name: "action", value: action),
      ] + parameters
    guard let url = components.url else {
      throw WalletSyncError.network(underlyingDescription: "Malformed Blockscout URL")
    }
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    return request
  }

  private func send(request: URLRequest, stage: String) async throws -> Data {
    let timed: URLRequest = {
      var request = request
      request.timeoutInterval = retryPolicy.requestTimeout
      return request
    }()
    do {
      return try await withRetry(
        policy: retryPolicy,
        classify: { HTTPRetryClassifier.decision(for: $0, idempotent: true) },
        sleep: sleeper,
        operation: { @Sendable in
          try await self.attempt(request: timed, stage: stage)
        }
      )
    } catch let urlError as URLError where urlError.code == .cancelled {
      throw CancellationError()
    } catch is CancellationError {
      throw CancellationError()
    } catch let walletError as WalletSyncError {
      throw walletError
    } catch let signal as HTTPRetrySignal {
      if let retryAfter = signal.retryAfter {
        logger.error(
          "Blockscout \(stage, privacy: .public) rate-limit retry exhausted (Retry-After \(retryAfter, privacy: .public)s)"
        )
        throw WalletSyncError.rateLimited(
          retryAfter: Date().addingTimeInterval(retryAfter))
      }
      logger.error(
        "Blockscout \(stage, privacy: .public) retry exhausted (server error)"
      )
      throw WalletSyncError.network(
        underlyingDescription: "retry exhausted (server error)")
    } catch {
      logger.error(
        "Blockscout \(stage, privacy: .public) network failure: \(error.localizedDescription, privacy: .public)"
      )
      throw WalletSyncError.network(
        underlyingDescription: error.localizedDescription)
    }
  }

  /// One transport attempt. Returns body on 2xx; throws `HTTPRetrySignal` when
  /// the response is retryable, or a terminal `WalletSyncError` otherwise. A
  /// raw transient `URLError` propagates so the classifier can retry it.
  private func attempt(request: URLRequest, stage: String) async throws -> Data {
    try await rateLimiter.acquire()
    guard let key = apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines),
      !key.isEmpty
    else {
      throw WalletSyncError.missingApiKey
    }
    var authenticated = request
    authenticated.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    let (data, response) = try await session.data(for: authenticated)
    try classifyBlockscout(response: response, stage: stage)
    return data
  }

  /// Blockscout-specific HTTP status classification: 2xx is success;
  /// 429/418/503 (and other 5xx) become an `HTTPRetrySignal` so `withRetry`
  /// can retry or wait; everything else is a terminal `WalletSyncError`.
  private func classifyBlockscout(
    response: URLResponse, stage: String
  ) throws {
    guard let http = response as? HTTPURLResponse else {
      throw WalletSyncError.network(underlyingDescription: "No HTTP response")
    }
    let retryAfter = http.retryAfterSeconds(now: Date())
    switch http.statusCode {
    case 200...299:
      return
    case 429, 418:
      if retryPolicy.honorsRetryAfterInPlace, let wait = retryAfter,
        wait <= retryPolicy.maxRateLimitWait
      {
        throw HTTPRetrySignal(retryAfter: wait)
      }
      throw WalletSyncError.rateLimited(
        retryAfter: retryAfter.map { Date().addingTimeInterval($0) })
    case 503:
      if retryPolicy.honorsRetryAfterInPlace, let wait = retryAfter,
        wait <= retryPolicy.maxRateLimitWait
      {
        throw HTTPRetrySignal(retryAfter: wait)
      }
      if let retryAfter {
        throw WalletSyncError.rateLimited(
          retryAfter: Date().addingTimeInterval(retryAfter))
      }
      throw HTTPRetrySignal(retryAfter: nil)
    case 500...599:
      throw HTTPRetrySignal(retryAfter: nil)
    default:
      throw terminalHTTPError(status: http.statusCode, stage: stage)
    }
  }

  private func terminalHTTPError(status: Int, stage: String) -> WalletSyncError {
    logger.error("Blockscout \(stage, privacy: .public): HTTP \(status, privacy: .public)")
    switch status {
    case 401, 403:
      return .invalidApiKey
    case 402:
      return .network(underlyingDescription: "Check your Blockscout plan and remaining credits")
    default:
      return .network(underlyingDescription: "HTTP \(status)")
    }
  }

}

extension LiveBlockscoutClient: BlockExplorerClient {
  func indexedHead(chain: ChainConfig) async throws -> UInt64 {
    try await attributingErrors(to: .blockExplorer) {
      let stage = "blockscout.indexedHead"
      let request = try buildRequest(chain: chain, module: "block", action: "eth_block_number")
      let data = try await send(request: request, stage: stage)
      let envelope: JSONRPCResponse<String>
      do {
        envelope = try JSONDecoder().decode(JSONRPCResponse<String>.self, from: data)
      } catch {
        throw WalletSyncError.providerMalformedResponse(stage: stage)
      }
      if let error = envelope.error {
        throw WalletSyncError.providerError(stage: stage, code: error.code, message: error.message)
      }
      guard let result = envelope.result, let block = RPCHex.parseUInt64(result) else {
        throw WalletSyncError.providerMalformedResponse(stage: stage)
      }
      return block
    }
  }

  func nativeTransactions(
    chain: ChainConfig, walletAddress: String, fromBlock: UInt64, toBlock: UInt64
  ) async throws -> [BlockscoutTransaction] {
    try await attributingErrors(to: .blockExplorer) {
      guard fromBlock <= toBlock else { return [] }
      let rows = try await fetchRows(
        chain: chain, walletAddress: walletAddress, range: fromBlock...toBlock, action: .native)
      return try rows.map { try $0.nativeTransaction() }
    }
  }

  func internalTransactions(
    chain: ChainConfig, walletAddress: String, fromBlock: UInt64, toBlock: UInt64
  ) async throws -> [BlockscoutInternalTx] {
    try await attributingErrors(to: .blockExplorer) {
      guard fromBlock <= toBlock else { return [] }
      let rows = try await fetchRows(
        chain: chain, walletAddress: walletAddress, range: fromBlock...toBlock, action: .internalTx)
      return try rows.map { try $0.internalTransaction() }
    }
  }
}
