import CloudKit
import Foundation
import GRDB
import OSLog
import Observation

/// **`Shared/` location is justified.** `DATABASE_CODE_GUIDE.md` §2 scopes
/// `DatabaseQueue` ownership to `Backends/GRDB/`, `ProfileSession`, and
/// test targets — `Shared/` is outside that scope. `ProfileContainerManager`
/// is an exception because it sits *upstream* of `ProfileSession`:
/// `MoolahApp` constructs the manager once at launch, then every
/// `ProfileSession` borrows queues from it. Moving the manager under
/// `App/` would still leave the `@Environment(ProfileContainerManager.self)`
/// dependency reach into the App layer from every feature view that
/// resolves it, which is a worse coupling than the queue-cache exception
/// here. The cache itself is keyed by profile UUID and never vends raw
/// queues to feature code — only `ProfileSession.init` reads from it.
@Observable
@MainActor
final class ProfileContainerManager {
  /// `true` when the manager was created via `.forTesting()` — every
  /// per-profile GRDB queue is in-memory (otherwise UI tests would
  /// write `data.sqlite` files to the host's Application Support).
  let inMemory: Bool
  /// Stable for this manager's lifetime so reopening an in-memory profile
  /// within the same test can still read its staged files.
  let importStagingRoot: URL
  /// Per-profile GRDB queue cache. Required so `ProfileSession.init` and
  /// the import path see the same queue when the manager is in-memory
  /// (`ProfileDatabase.openInMemory()` returns a fresh queue every
  /// call). On-disk profiles all open the same `data.sqlite` file
  /// regardless of whether the cache hits, but caching avoids a redundant
  /// migrator pass.
  private var databases: [UUID: DatabaseQueue] = [:]
  var importStorageByProfile: [UUID: ProfileSession.ImportStorage] = [:]

  struct ImportStoreReference {
    weak var store: ImportStore?
  }

  var importStores: [UUID: [ImportStoreReference]] = [:]

  struct ProfileStoreReference {
    weak var store: ProfileStore?
  }

  var profileStores: [ProfileStoreReference] = []
  var deletionTasks: [UUID: Task<Bool, Never>] = [:]
  var sessionCleanupTasks: [UUID: [UUID: Task<Void, Never>]] = [:]
  var zoneDeletionTasks: [UUID: Task<Void, Never>] = [:]
  var isResettingAccount = false
  var prepareProfileRemoval: ((UUID) -> Void)?
  var prepareSyncProfileRemoval: (@MainActor (UUID) async -> Void)?
  var didRemoveProfile: ((UUID) -> Void)?
  let removeStorage: @Sendable (URL) throws -> Void

  enum StoreError: Error {
    case profileBeingDeleted
    case accountResetInProgress
  }

  /// Repository over the app-scoped `profile-index.sqlite`. Owned by the
  /// container manager because every consumer that needs a profile list
  /// (sidebar picker, `ProfileStore`, `SyncCoordinator`'s
  /// profile-index handler) already reaches for the manager.
  let profileIndexRepository: GRDBProfileIndexRepository

  /// Underlying GRDB queue for `profile-index.sqlite`. Kept off the
  /// repository's public surface so app-side callers go through the
  /// typed `profileIndexRepository` instead of the raw queue.
  let profileIndexDatabase: DatabaseQueue

  init(
    profileIndexDatabase: DatabaseQueue,
    inMemory: Bool = false,
    importStagingRoot: URL? = nil,
    removeStorage: @escaping @Sendable (URL) throws -> Void = {
      try FileManager.default.removeItem(at: $0)
    }
  ) {
    self.inMemory = inMemory
    self.removeStorage = removeStorage
    self.importStagingRoot =
      importStagingRoot
      ?? (inMemory
        ? ProfileSession.makeTemporaryImportStagingRoot() : ProfileSession.importStagingRoot)
    self.profileIndexDatabase = profileIndexDatabase
    self.profileIndexRepository = GRDBProfileIndexRepository(
      database: profileIndexDatabase)
    migrateLegacyImportPreferences()
  }

  /// Opens (and caches) the per-profile GRDB queue. In-memory managers
  /// must serve the same queue across every call so `ProfileSession`
  /// and the import path share writes; on-disk managers re-open the
  /// same `data.sqlite` either way but caching avoids redundant
  /// migrator runs.
  ///
  /// **Cache-fill safety.** This method is `@MainActor`-isolated, so
  /// the check-then-store sequence below is atomic with respect to
  /// other callers — Swift serialises every entry to `database(for:)`
  /// through the main actor's executor. The `ProfileDatabase.open(at:)`
  /// call may block briefly on disk I/O, but the next `database(for:)`
  /// call cannot run until this one returns and the cache is populated.
  /// If this type is ever made non-isolated, this routine needs an
  /// explicit lock around the dictionary mutation.
  func database(for profileId: UUID) throws -> DatabaseQueue {
    try requireAvailableProfile(profileId)
    if let existing = databases[profileId] {
      return existing
    }
    let database: DatabaseQueue
    if inMemory {
      database = try ProfileDatabase.openInMemory()
    } else {
      let url = ProfileSession.profileDatabaseDirectory(for: profileId)
        .appendingPathComponent("data.sqlite")
      database = try ProfileDatabase.open(at: url)
    }
    databases[profileId] = database
    return database
  }

  let logger = Logger(subsystem: "com.moolah.app", category: "ProfileContainerManager")

  isolated deinit {
    for task in zoneDeletionTasks.values { task.cancel() }
  }

  /// Evicts the per-profile `DatabaseQueue` cache entry for a profile
  /// without touching any on-disk state. Idempotent — callers that may
  /// run before `deleteStore` (e.g. an import-rollback path that wants
  /// the synchronous eviction without the disk teardown) call this
  /// first; `deleteStore` invokes it internally so a single eviction
  /// holds across both paths.
  func evictCachedStore(for profileId: UUID) {
    databases.removeValue(forKey: profileId)
  }

  /// Closing the writer is the final database lifetime barrier. GRDB waits
  /// for admitted queue work and rejects subsequent accesses from retained
  /// repository references. A busy close keeps the cached queue for retry.
  func closeCachedStore(for profileId: UUID) async throws {
    guard let database = databases[profileId] else { return }
    try await Self.closeDatabase(database)
    evictCachedStore(for: profileId)
  }

  @concurrent
  private static func closeDatabase(_ database: DatabaseQueue) async throws {
    try database.close()
  }

  /// Returns all known profile IDs from the GRDB profile-index DB.
  /// Reads through the repository's async helper so the calling thread
  /// (typically `@MainActor`) doesn't block on the GRDB queue.
  func allProfileIds() async -> [UUID] {
    do {
      return try await profileIndexRepository.allRowIds()
    } catch {
      logger.error(
        "Failed to fetch profile ids from GRDB index DB: \(error.localizedDescription, privacy: .public)"
      )
      return []
    }
  }

  #if DEBUG
    /// Test-only: expose the profile-index repository as the protocol
    /// type used by `SessionManager`. Production code constructs the
    /// concrete `GRDBProfileIndexRepository` in `MoolahApp+Setup.swift`
    /// and passes it through; tests can reach for the same surface
    /// through this accessor without depending on `Backends/GRDB/`.
    var profileIndexRepositoryForTesting: any ProfileIndexRepository {
      profileIndexRepository
    }
  #endif

  /// Creates a test-only manager with an in-memory profile-index DB.
  static func forTesting() throws -> ProfileContainerManager {
    let profileIndexDatabase = try ProfileIndexDatabase.openInMemory()
    return ProfileContainerManager(
      profileIndexDatabase: profileIndexDatabase,
      inMemory: true
    )
  }
}
