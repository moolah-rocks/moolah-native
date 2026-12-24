import Foundation
import Testing

@testable import Moolah

@Suite("ProfileStore")
@MainActor
struct ProfileStoreTestsMore {
  private func makeDefaults() -> UserDefaults {
    guard let defaults = TemporaryUserDefaults.make()
    else { preconditionFailure("Unable to create isolated test defaults") }

    return defaults
  }

  private func makeProfile(label: String = "Test") -> Profile {
    Profile(label: label)
  }

  // MARK: - Cloud profile initial load

  @Test("initial load preserves activeProfileID when cloud profiles are empty")
  func initialLoadPreservesActiveProfileID() throws {
    let defaults = makeDefaults()
    let cloudProfileID = UUID()

    // Simulate a previous session that saved a cloud profile as active
    defaults.set(cloudProfileID.uuidString, forKey: "com.moolah.activeProfileID")

    // Create store with empty ProfileContainerManager (no ProfileRecords stored yet)
    let containerManager = try ProfileContainerManager.forTesting()
    let store = ProfileStore(defaults: defaults, containerManager: containerManager)

    // The active profile ID should be preserved even though no cloud profiles loaded
    #expect(store.activeProfileID == cloudProfileID)
    #expect(store.profiles.isEmpty)
  }

  // Regression: a fresh-install / wiped Mac has no saved active profile
  // but still needs the post-migration retry. Without it the store stays
  // empty for the rest of the session, no `ProfileSession` ever gets
  // constructed for incoming sync events, and CKSyncEngine's first
  // fetch traps in `SyncCoordinator.handlerForProfileZone`.
  @Test("initial load schedules a retry when cloud store is empty even with no active profile")
  func initialLoadSchedulesRetryWhenNoActiveProfile() throws {
    let defaults = makeDefaults()
    // Intentionally do NOT seed `com.moolah.activeProfileID`.

    let containerManager = try ProfileContainerManager.forTesting()
    let store = ProfileStore(defaults: defaults, containerManager: containerManager)

    #expect(store.activeProfileID == nil)
    #expect(store.profiles.isEmpty)
    #expect(store.isCloudLoadPending == true)
  }

  @Test("remote change resets activeProfileID when cloud profile was deleted")
  func remoteChangeResetsActiveProfileID() async throws {
    let defaults = makeDefaults()
    let containerManager = try ProfileContainerManager.forTesting()
    let store = ProfileStore(defaults: defaults, containerManager: containerManager)
    await drainPendingMutations(store)

    // Add two cloud profiles
    let firstProfile = makeProfile(label: "First")
    let secondProfile = makeProfile(label: "Second")
    store.addProfile(firstProfile)
    store.addProfile(secondProfile)
    await drainPendingMutations(store)
    store.setActiveProfile(secondProfile.id)
    #expect(store.activeProfileID == secondProfile.id)

    // Delete the second profile row from GRDB directly (simulates remote deletion)
    _ = try await containerManager.profileIndexRepository.delete(id: secondProfile.id)

    // Simulate a remote change reload — should reset active to remaining profile
    store.loadCloudProfiles(isInitialLoad: false)
    await drainPendingMutations(store)

    #expect(store.activeProfileID == firstProfile.id)
  }

  // MARK: - Remote deletion cleanup

  @Test("loadCloudProfiles calls the confirmed removal hook for remotely-deleted profiles")
  func remoteDeleteCallsOnProfileRemoved() async throws {
    let defaults = makeDefaults()
    let containerManager = try ProfileContainerManager.forTesting()
    let store = ProfileStore(defaults: defaults, containerManager: containerManager)
    await drainPendingMutations(store)

    let cloudProfile = makeProfile(label: "Cloud")
    store.addProfile(cloudProfile)
    await drainPendingMutations(store)
    store.setActiveProfile(cloudProfile.id)

    // Track which profiles the callback reports as removed
    var removedIDs: [UUID] = []
    containerManager.didRemoveProfile = { id in removedIDs.append(id) }

    // Delete the cloud profile from GRDB (simulates remote deletion)
    _ = try await containerManager.profileIndexRepository.delete(id: cloudProfile.id)

    store.loadCloudProfiles(isInitialLoad: false)
    await drainPendingMutations(store)

    #expect(removedIDs == [cloudProfile.id])
  }

  @Test("loadCloudProfiles cleans up local store for remotely-deleted profiles")
  func remoteDeleteCleansUpLocalStore() async throws {
    let defaults = makeDefaults()
    let containerManager = try ProfileContainerManager.forTesting()
    let store = ProfileStore(defaults: defaults, containerManager: containerManager)
    await drainPendingMutations(store)

    let cloudProfile = makeProfile(label: "Cloud")
    store.addProfile(cloudProfile)
    await drainPendingMutations(store)

    // Force creation of the per-profile database (simulates normal app usage)
    let firstQueue = try containerManager.database(for: cloudProfile.id)

    // Delete the cloud profile from GRDB (simulates remote deletion)
    _ = try await containerManager.profileIndexRepository.delete(id: cloudProfile.id)

    store.loadCloudProfiles(isInitialLoad: false)
    await drainPendingMutations(store)

    // The per-profile DatabaseQueue cache should have been evicted by
    // the store's cleanup path. Reopening yields a fresh in-memory queue
    // (`ProfileDatabase.openInMemory()` returns a new instance every
    // time the cache is empty), so the identity differs.
    #expect(throws: ProfileContainerManager.StoreError.self) {
      try containerManager.database(for: cloudProfile.id)
    }
    try await containerManager.profileIndexRepository.upsert(cloudProfile)
    let reopenedQueue = try containerManager.database(for: cloudProfile.id)
    #expect(firstQueue !== reopenedQueue)
  }

  @Test
  func reloadDuringOptimisticAddPreservesNewProfileAndStaging() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let store = ProfileStore(defaults: makeDefaults(), containerManager: manager)
    await drainPendingMutations(store)
    let profile = makeProfile(label: "New profile")
    store.loadCloudProfiles()
    store.addProfile(profile)
    store.loadCloudProfiles()
    let session = try ProfileSession(
      resources: .disconnected, profile: profile, containerManager: manager)
    let id = UUID()
    let failed = FailedImportFile(
      id: id, originalFilename: "new.csv",
      stagingPath: await session.importStore.staging.stagingPath(for: id),
      error: "test", parsedAt: Date())
    let bytes = Data("pending".utf8)
    try await session.importStore.staging.stageFailed(failed, data: bytes)
    await drainPendingMutations(store)
    #expect(store.profiles.map(\.id) == [profile.id])
    #expect(try await session.importStore.staging.data(forFailedId: id) == bytes)
  }

  @Test
  func reinsertDuringRemoteDeletionDrainKeepsStagedData() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let store = ProfileStore(defaults: makeDefaults(), containerManager: manager)
    let profile = makeProfile(label: "Cloud profile")
    try await store.addProfilePersisting(profile)
    await drainPendingMutations(store)
    let session = try ProfileSession(
      resources: .disconnected, profile: profile, containerManager: manager)
    let id = UUID()
    let failed = FailedImportFile(
      id: id, originalFilename: "pending.csv",
      stagingPath: await session.importStore.staging.stagingPath(for: id),
      error: "test", parsedAt: Date())
    let bytes = Data("pending".utf8)
    try await session.importStore.staging.stageFailed(failed, data: bytes)
    let started = AsyncGate()
    let gate = AsyncGate()
    let importTask = Task {
      await session.importStore.enqueueImport {
        await started.open()
        await gate.wait()
        return .cancelled
      }
    }
    await started.wait()
    var removed: [UUID] = []
    manager.didRemoveProfile = { removed.append($0) }
    let repository = manager.profileIndexRepository
    try await Task.detached {
      try repository.applyRemoteChangesSync(saved: [], deleted: [profile.id])
    }.value
    store.loadCloudProfiles()
    await expectEventually("remote deletion to close import admission") {
      !session.importStore.acceptsImports
    }
    try await Task.detached {
      try repository.applyRemoteChangesSync(saved: [ProfileRow(domain: profile)], deleted: [])
    }.value
    store.loadCloudProfiles()
    await gate.open()
    _ = await importTask.value
    await drainPendingMutations(store)
    let reopened = try ProfileSession(
      resources: .disconnected, profile: profile, containerManager: manager)
    #expect(store.profiles.map(\.id) == [profile.id])
    #expect(removed.isEmpty)
    #expect(try await reopened.importStore.staging.data(forFailedId: id) == bytes)
  }

}
