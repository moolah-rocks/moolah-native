// Features/Settings/CryptoTokenStore.swift
import Foundation
import OSLog

/// Per-session façade over the app-level `SharedRegistryStore`. Owns
/// the per-session UI state (`error`, `isLoading`) and keychain reads.
/// Registry data
/// (`registrations`, `instruments`, `providerMappings`,
/// `registrationsVersion`) lives on the shared store so a mutation
/// from any session is immediately visible to every session's UI.
///
/// **Two construction shapes.** Production passes a `sharedStore`
/// reference (production wires it from
/// `SyncCoordinator.sharedRegistryStore`); legacy preview / test
/// callers omit it and the store falls back to local storage —
/// equivalent to the pre-shared-registry behaviour.
@MainActor
@Observable
final class CryptoTokenStore {

  /// Shared backing store, if wired. When non-nil, every data read
  /// proxies through it so cross-session mutations are observed
  /// transparently. When nil (preview / legacy tests), the store
  /// keeps its own local copies and behaves as before.
  private let sharedStore: SharedRegistryStore?

  // MARK: - Local fallback storage (preview / legacy tests)

  private var localRegistrations: [CryptoRegistration] = []
  private var localInstruments: [Instrument] = []
  private var localProviderMappings: [String: CryptoProviderMapping] = [:]
  private var localRegistrationsVersion: Int = 0

  // MARK: - Proxied data

  var registrations: [CryptoRegistration] {
    sharedStore?.registrations ?? localRegistrations
  }
  var instruments: [Instrument] {
    sharedStore?.instruments ?? localInstruments
  }
  var providerMappings: [String: CryptoProviderMapping] {
    sharedStore?.providerMappings ?? localProviderMappings
  }
  /// Monotonic version bumped after every successful registry mutation
  /// (`setStatus`, `removeRegistration`). Views that derive per-account
  /// valued positions pin a `.task(id:)` against this so a `.spam` flip
  /// in preferences re-fires the per-row valuator without the user
  /// having to navigate away. Issue #790.
  var registrationsVersion: Int {
    sharedStore?.registrationsVersion ?? localRegistrationsVersion
  }

  // MARK: - Per-session UI state

  private(set) var isLoading = false

  private(set) var error: String?

  /// Fired after a successful RPC-endpoint edit (not the revert path) — wired
  /// by `ProfileSession` to reset the live `RPCEndpointResolver`.
  var onRPCEndpointsChanged: (@MainActor () -> Void)?

  private let registry: any InstrumentRegistryRepository
  private let cryptoPriceService: CryptoPriceService
  private let conversionService: any InstrumentConversionService

  /// Internal (not `private`) so the `CryptoTokenStore+APIKeys`
  /// extension in its own file can log keychain failures through the
  /// same category.
  let logger = Logger(
    subsystem: "com.moolah.app",
    category: "CryptoTokenStore")

  // The API-key keychain stores are internal (not `private`) so
  // the `CryptoTokenStore+APIKeys` extension — which lives in a sibling
  // file to keep this type under the file-length limit — can read and
  // write them. The save / has / clear surface lives in that extension.
  let apiKeyStore: KeychainStore

  /// Keychain entry for the Alchemy API key, used by the crypto-wallet
  /// auto-import. Service / account strings are pinned to the values
  /// `ProfileSession+CryptoSync` reads on the sync side so reads pick
  /// up whatever the settings UI writes here. Production wires this to
  /// the iCloud-synced keychain (`synchronizable: true`); tests inject a
  /// non-synced `KeychainStore` since the test runner cannot write to
  /// the synced keychain in CI.
  let alchemyKeyStore: KeychainStore
  let blockscoutKeyStore: KeychainStore

  private(set) var blockscoutKeyError: String?
  private let blockscoutCredentialRevision: BlockscoutCredentialRevision
  var blockscoutKeyRevision: Int { blockscoutCredentialRevision.value }

  /// Backing store for the custom JSON-RPC endpoint list (the "Custom
  /// RPC Endpoints" Settings section). Internal (not `private`) so the
  /// `CryptoTokenStore+RPCEndpoints` extension — split into its own file
  /// to keep this file under the file-length limit — can read it.
  /// Typed as the protocol (not the concrete `CryptoRPCEndpointsStore`)
  /// so store-level tests can inject a double whose `save(_:)` throws
  /// deterministically, exercising the rollback-on-failure path.
  let rpcEndpointsStore: any CryptoRPCEndpointsStoring

  /// Cached copy of `rpcEndpointsStore.load()`, refreshed by every
  /// `addRPCEndpoint`/`removeRPCEndpoint` call — an array worth showing
  /// in a `ForEach`, so it's cached rather than reloaded on every render
  /// (unlike the single-boolean API-key `has…` properties). `private(set)`,
  /// like `error`; mutated only through `setRPCEndpoints(_:)` below.
  private(set) var rpcEndpoints: [String]

  /// Latest probe results from `probeEndpoints()`, keyed implicitly by
  /// `Probe.url`. The Settings screen's per-row status badge looks up
  /// the matching entry; an endpoint with no matching `Probe` (not yet
  /// probed) renders as "not probed" rather than "unreachable".
  /// `private(set)`; mutated only through `setRPCProbes(_:)` below.
  private(set) var rpcProbes: [RPCEndpointResolver.Probe] = []

  /// Error from the most recent `addRPCEndpoint`/`removeRPCEndpoint`
  /// persistence attempt, surfaced by the RPC section's own footer —
  /// kept separate from `error` (the Alchemy section's slot) so a failed
  /// save isn't mis-attributed to both sections. Mutated only through
  /// `setRPCEndpointsError(_:)` below.
  private(set) var rpcEndpointsError: String?

  /// Test seam for `probeEndpoints()`: when non-`nil`, its result is used
  /// instead of building a live `RPCEndpointResolver`. Store-level tests
  /// (and the UI-test harness) inject a fake here to get deterministic
  /// `Probe` results without a network round trip. `internal` (not
  /// `private`) so both the sibling extension file and `@testable`
  /// test targets can set it.
  var rpcProbeOverride: (@Sendable ([String]) async -> [RPCEndpointResolver.Probe])?

  /// Designated initialiser — accepts the keychain stores explicitly.
  /// Production constructs the stores against the iCloud-synced
  /// keychain at the canonical service / account ids (see the
  /// `convenience init` below). Tests inject non-synchronisable
  /// instances since the macOS test runner cannot write to the synced
  /// keychain. Internal access (not `private`) so tests in the same
  /// module can reach it; the production convenience initialiser stays
  /// the public surface.
  init(
    registry: any InstrumentRegistryRepository,
    cryptoPriceService: CryptoPriceService,
    conversionService: any InstrumentConversionService,
    apiKeyStore: KeychainStore,
    alchemyKeyStore: KeychainStore,
    blockscoutKeyStore: KeychainStore,
    blockscoutCredentialRevision: BlockscoutCredentialRevision = BlockscoutCredentialRevision(),
    rpcEndpointsStore: any CryptoRPCEndpointsStoring = CryptoRPCEndpointsStore(),
    sharedStore: SharedRegistryStore? = nil,
    removeObsoleteCredential: @Sendable () -> Void = {
      KeychainStore(
        service: KeychainServices.apiKeys,
        account: "cryptocompare",
        synchronizable: true
      ).clear()
    }
  ) {
    self.registry = registry
    self.cryptoPriceService = cryptoPriceService
    self.conversionService = conversionService
    self.apiKeyStore = apiKeyStore
    self.alchemyKeyStore = alchemyKeyStore
    self.blockscoutKeyStore = blockscoutKeyStore
    self.blockscoutCredentialRevision = blockscoutCredentialRevision
    self.rpcEndpointsStore = rpcEndpointsStore
    self.rpcEndpoints = rpcEndpointsStore.load()
    self.sharedStore = sharedStore
    removeObsoleteCredential()
  }

  /// Production convenience initialiser — wires the keychain stores to
  /// the iCloud-synced keychain at the canonical service / account ids.
  /// The shape mirrors `ProfileSession.resolveAlchemyApiKey()`'s
  /// keychain coordinates so a write from settings is picked up by
  /// the next sync cycle without further plumbing.
  convenience init(
    registry: any InstrumentRegistryRepository,
    cryptoPriceService: CryptoPriceService,
    conversionService: any InstrumentConversionService,
    rpcEndpointsStore: any CryptoRPCEndpointsStoring = CryptoRPCEndpointsStore(),
    sharedStore: SharedRegistryStore? = nil,
    removeObsoleteCredential: @Sendable () -> Void = {
      KeychainStore(
        service: KeychainServices.apiKeys,
        account: "cryptocompare",
        synchronizable: true
      ).clear()
    }
  ) {
    self.init(
      registry: registry,
      cryptoPriceService: cryptoPriceService,
      conversionService: conversionService,
      apiKeyStore: KeychainStore(
        service: KeychainServices.apiKeys,
        account: "coingecko",
        synchronizable: true),
      alchemyKeyStore: KeychainStore(
        service: KeychainServices.apiKeys,
        account: "alchemy",
        synchronizable: true),
      blockscoutKeyStore: KeychainStore(
        service: KeychainServices.apiKeys,
        account: "blockscout",
        synchronizable: true),
      blockscoutCredentialRevision: .shared,
      rpcEndpointsStore: rpcEndpointsStore,
      sharedStore: sharedStore,
      removeObsoleteCredential: removeObsoleteCredential)
  }

  // MARK: - Filtered registrations

  /// Subset of `registrations` with `pricingStatus == .priced` — the set
  /// the "Registered Tokens" list shows. Excludes `.unpriced` (the
  /// Discovered Tokens inbox) and `.spam` (the Spam tokens list) so the
  /// three partition predicates all read from `registrations` as the
  /// single source of truth.
  var pricedRegistrations: [CryptoRegistration] {
    registrations.filter { $0.pricingStatus == .priced }
  }

  /// Subset of `registrations` with `pricingStatus == .unpriced`. Drives
  /// the Discovered Tokens inbox row count + the sidebar badge.
  var unpricedRegistrations: [CryptoRegistration] {
    registrations.filter { $0.pricingStatus == .unpriced }
  }

  /// Convenience for the sidebar / preferences badge — number of
  /// unresolved tokens awaiting user attention.
  var unpricedCount: Int { unpricedRegistrations.count }

  /// Subset of `registrations` with `pricingStatus == .spam`. Drives the
  /// Spam tokens management list.
  var spamRegistrations: [CryptoRegistration] {
    registrations.filter { $0.pricingStatus == .spam }
  }

  /// The instruments of all `.spam`-flagged registrations.
  ///
  /// Derived from `spamRegistrations`; updates automatically whenever
  /// `registrations` changes. Returns an empty set when no registrations
  /// carry `.spam` status.
  var spamInstruments: Set<Instrument> {
    Set(spamRegistrations.map(\.instrument))
  }

  func loadRegistrations() async {
    isLoading = true
    defer { isLoading = false }
    if let sharedStore {
      await sharedStore.loadRegistrations()
      error = nil
      return
    }
    do {
      let loaded = try await registry.allCryptoRegistrations()
      localRegistrations = loaded
      localInstruments = loaded.map(\.instrument)
      localProviderMappings = Dictionary(
        loaded.map { ($0.mapping.instrumentId, $0.mapping) },
        uniquingKeysWith: { _, last in last }
      )
      error = nil
    } catch is CancellationError {
      // `.task`-driven load cancelled by view teardown — never surface;
      // a re-mount issues its own `loadRegistrations`.
      return
    } catch {
      logger.error(
        "Failed to load crypto registrations: \(error, privacy: .public)")
      self.error = error.localizedDescription
    }
  }

  func removeRegistration(_ registration: CryptoRegistration) async {
    do {
      if let sharedStore {
        try await sharedStore.removeRegistration(registration)
      } else {
        try await registry.remove(id: registration.id)
        localRegistrations.removeAll { $0.id == registration.id }
        localInstruments.removeAll { $0.id == registration.id }
        localProviderMappings.removeValue(forKey: registration.id)
        localRegistrationsVersion &+= 1
      }
      // Per-session side effect: purge this session's price cache
      // for the removed instrument so a future conversion refetches
      // rather than serving a now-orphan cached price.
      await cryptoPriceService.purgeCache(instrumentId: registration.id)
      error = nil
    } catch {
      logger.error("Failed to remove registration: \(error, privacy: .public)")
      self.error = error.localizedDescription
    }
  }

  func removeInstrument(_ instrument: Instrument) async {
    guard let registration = registrations.first(where: { $0.instrument.id == instrument.id })
    else { return }
    await removeRegistration(registration)
  }

  /// Persists a new `pricingStatus` for an existing registration and
  /// synchronously invalidates this session's cached conversion derived
  /// from the instrument so the next aggregation reads fresh data. Used
  /// by the Discovered Tokens inbox + Spam tokens management UI to flip
  /// a registration between `.priced` / `.unpriced` / `.spam`.
  ///
  /// On failure the registry write rolls back and `error` is set.
  /// Cache invalidation only runs after the registry write succeeds —
  /// we never invalidate on behalf of a write that didn't happen.
  func setStatus(
    _ status: TokenPricingStatus,
    for registration: CryptoRegistration
  ) async {
    var updated = registration
    updated.pricingStatus = status
    do {
      if let sharedStore {
        try await sharedStore.setStatus(status, for: registration)
      } else {
        try await registry.update(updated)
        if let index = localRegistrations.firstIndex(where: { $0.id == registration.id }) {
          localRegistrations[index] = updated
        }
        localRegistrationsVersion &+= 1
      }
      // Per-session conversion-cache invalidation. Fires on every
      // path so a mutation through the local fallback OR the shared
      // store flushes this session's `FullConversionService` cache.
      await conversionService.invalidateCache(for: registration.instrument)
      error = nil
    } catch {
      logger.error("Failed to set pricing status: \(error, privacy: .public)")
      self.error = error.localizedDescription
    }
  }

  func setBlockscoutKeyError(_ error: String?) {
    blockscoutKeyError = error
  }

  func blockscoutKeyDidChange() {
    blockscoutCredentialRevision.advance()
    blockscoutKeyError = nil
  }

  /// Internal write seam for `error`, used by `CryptoTokenStore+APIKeys`
  /// (a sibling file) which cannot reach the `private(set)` setter
  /// directly.
  func setError(_ message: String?) {
    self.error = message
  }

  /// Internal write seams for `rpcEndpoints`/`rpcProbes`/`rpcEndpointsError`,
  /// mirroring `setError(_:)` — used by `CryptoTokenStore+RPCEndpoints`.
  func setRPCEndpoints(_ endpoints: [String]) {
    self.rpcEndpoints = endpoints
  }

  func setRPCProbes(_ probes: [RPCEndpointResolver.Probe]) {
    self.rpcProbes = probes
  }

  func setRPCEndpointsError(_ message: String?) {
    self.rpcEndpointsError = message
  }
}
