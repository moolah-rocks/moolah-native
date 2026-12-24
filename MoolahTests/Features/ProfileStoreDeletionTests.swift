import Foundation
import GRDB
import Testing

@testable import Moolah

@MainActor
struct ProfileStoreDeletionTests {
  @Test("removeProfile re-inserts profile when GRDB delete fails")
  func removeProfileRollsBackOnFailure() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let store = ProfileStore(
      defaults: try #require(TemporaryUserDefaults.make()), containerManager: manager)

    let first = Profile(label: "First")
    let second = Profile(label: "Second")
    store.addProfile(first)
    store.addProfile(second)
    await drainPendingMutations(store)

    // Install a `BEFORE DELETE` trigger that always aborts so the
    // delete throws. Distinct from the insert-side helper because
    // upsert/delete travel different SQLite codepaths.
    try await manager.profileIndexDatabase.write { database in
      try database.execute(
        sql: """
          CREATE TRIGGER fail_profile_store_delete
          BEFORE DELETE ON profile
          BEGIN
              SELECT RAISE(ABORT, 'forced delete failure for rollback test');
          END;
          """)
    }

    let session = try ProfileSession(
      resources: .disconnected, profile: first, containerManager: manager)
    let queue = try manager.database(for: first.id)
    let id = UUID()
    let failed = FailedImportFile(
      id: id, originalFilename: "pending.csv",
      stagingPath: await session.importStore.staging.stagingPath(for: id),
      error: "test", parsedAt: Date())
    let bytes = Data("pending import".utf8)
    try await session.importStore.staging.stageFailed(failed, data: bytes)
    var prepared: [UUID] = []
    var removed: [UUID] = []
    manager.prepareProfileRemoval = { prepared.append($0) }
    manager.didRemoveProfile = { removed.append($0) }
    store.setActiveProfile(first.id)
    let priorIDs = store.profiles.map(\.id)
    store.removeProfile(first.id)
    // Optimistic removal lands synchronously.
    #expect(!store.profiles.contains { $0.id == first.id })
    #expect(store.activeProfileID == second.id)

    await drainPendingMutations(store)
    // Rolled back: the profile is back at its original index, and the
    // active id is restored.
    #expect(store.profiles.map(\.id) == priorIDs)
    #expect(store.activeProfileID == first.id)
    let onDisk = try await manager.profileIndexRepository.fetchAll()
    #expect(Set(onDisk.map(\.id)) == Set(priorIDs))
    #expect(prepared.isEmpty)
    #expect(removed.isEmpty)
    #expect(try manager.database(for: first.id) === queue)
    #expect(try await session.importStore.staging.data(forFailedId: id) == bytes)
    #expect(session.importStore.acceptsImports)
  }

  @Test
  func failedStorageRemovalRetainsIntentForNextLaunch() async throws {
    let root = ProfileSession.makeTemporaryImportStagingRoot()
    let index = try ProfileIndexDatabase.openInMemory()
    let profile = Profile(label: "Deleted")
    let directory = ProfileSession.importStagingDirectory(for: profile.id, root: root)
    let manager = ProfileContainerManager(
      profileIndexDatabase: index, inMemory: true, importStagingRoot: root,
      removeStorage: { url in
        if url == directory { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.removeItem(at: url)
      })
    let repository = manager.profileIndexRepository
    try await repository.upsert(profile)
    let storage = try manager.importStorage(for: profile.id)
    storage.preferences.deleteAfterImportFolderDefault = true
    _ = try await repository.delete(id: profile.id)
    var removed = false
    manager.didRemoveProfile = { _ in removed = true }
    let deleted = await manager.deleteStore(for: profile.id)
    #expect(!deleted)
    #expect(!removed)
    #expect(FileManager.default.fileExists(atPath: directory.path))
    #expect(try await repository.lifecycleSnapshot().pendingCleanupIDs == [profile.id])
    #expect(try await repository.zoneDeletionIntentIfAbsent(id: profile.id) == nil)

    let reopened = ProfileContainerManager(
      profileIndexDatabase: index, inMemory: true, importStagingRoot: root)
    #expect(throws: ProfileContainerManager.StoreError.self) {
      try reopened.database(for: profile.id)
    }
    let store = ProfileStore(
      defaults: try #require(TemporaryUserDefaults.make()), containerManager: reopened)
    reopened.didRemoveProfile = { _ in removed = true }
    await drainPendingMutations(store)
    #expect(removed)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    #expect(try await repository.lifecycleSnapshot().pendingCleanupIDs.isEmpty)
    #expect(try await repository.zoneDeletionIntentIfAbsent(id: profile.id) != nil)
  }

  @Test
  func accountResetFinishesStorageCleanupAndDropsZoneDeletionIntents() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let repository = manager.profileIndexRepository
    let first = Profile(label: "Live")
    let second = Profile(label: "Already deleted")
    try await repository.upsert(first)
    try await repository.upsert(second)
    let firstStorage = try manager.importStorage(for: first.id)
    let secondStorage = try manager.importStorage(for: second.id)
    firstStorage.preferences.deleteAfterImportFolderDefault = true
    secondStorage.preferences.deleteAfterImportFolderDefault = true
    _ = try await repository.delete(id: second.id)
    #expect(try await repository.pendingProfileZoneDeletions().count == 1)
    let coordinator = SyncCoordinator(
      containerManager: manager, userDefaults: try #require(TemporaryUserDefaults.make()))
    await coordinator.deleteAllLocalData()
    #expect(try await repository.fetchAll().isEmpty)
    #expect(try await repository.lifecycleSnapshot().pendingCleanupIDs.isEmpty)
    #expect(try await repository.pendingProfileZoneDeletions().isEmpty)
    for id in [first.id, second.id] {
      let path = ProfileSession.importStagingDirectory(for: id, root: manager.importStagingRoot)
      #expect(!FileManager.default.fileExists(atPath: path.path))
    }
    // A later account may legitimately contain the same UUID (for example
    // after the user signed out, then re-uploaded the profile on sign-in).
    try await Task.detached {
      try repository.applyRemoteChangesSync(saved: [ProfileRow(domain: first)], deleted: [])
    }.value
    #expect(try await repository.fetchAll().map(\.id) == [first.id])
    _ = try manager.database(for: first.id)
  }

  @Test
  func staleRemoteSaveCannotResurrectExplicitlyDeletedProfile() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let repository = manager.profileIndexRepository
    let profile = Profile(label: "Existing")
    try await repository.upsert(profile)
    _ = try await repository.delete(id: profile.id)
    let intent = try #require(try await repository.pendingProfileZoneDeletions().first)
    try await Task.detached {
      try repository.applyRemoteChangesSync(saved: [ProfileRow(domain: profile)], deleted: [])
    }.value
    #expect(try await repository.fetchAll().isEmpty)
    #expect(try await repository.lifecycleSnapshot().pendingCleanupIDs == [profile.id])
    #expect(try await repository.zoneDeletionIntentIfAbsent(id: profile.id) == nil)
    #expect(try await repository.pendingProfileZoneDeletions() == [intent])
    #expect(await manager.deleteStore(for: profile.id))
    #expect(try await repository.zoneDeletionIntentIfAbsent(id: profile.id) == intent)
    try await repository.confirmProfileZoneDeletion(intent)
    #expect(try await repository.pendingProfileZoneDeletions().isEmpty)
    try await Task.detached {
      try repository.applyRemoteChangesSync(saved: [ProfileRow(domain: profile)], deleted: [])
    }.value
    #expect(try await repository.fetchAll().isEmpty)
    #expect(try await repository.updateExisting(profile) == false)
    try await repository.upsert(profile)
    #expect(try await repository.fetchAll().map(\.id) == [profile.id])
  }

  @Test
  func failedAccountResetPreservesStateUntilRetrySucceeds() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let repository = manager.profileIndexRepository
    let profile = Profile(label: "Previous account")
    try await repository.upsert(profile)
    let storage = try manager.importStorage(for: profile.id)
    storage.preferences.deleteAfterImportFolderDefault = true
    let defaults = try #require(TemporaryUserDefaults.make())
    let coordinator = SyncCoordinator(containerManager: manager, userDefaults: defaults)
    let state = coordinator.stateFileURL
    try FileManager.default.createDirectory(
      at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
    let marker = Data("existing sync state".utf8)
    try marker.write(to: state)
    try await manager.profileIndexDatabase.write { database in
      try database.execute(
        sql: """
          CREATE TRIGGER fail_account_reset BEFORE DELETE ON profile
          BEGIN SELECT RAISE(ABORT, 'forced account reset failure'); END;
          """)
    }
    let result = await coordinator.deleteAllLocalData()
    #expect(!result)
    #expect(try await repository.fetchAll().map(\.id) == [profile.id])
    #expect(try Data(contentsOf: state) == marker)
    #expect(defaults.bool(forKey: SyncCoordinator.pendingProfileResetKey))
    #expect(manager.isResettingAccount)
    #expect(throws: ProfileContainerManager.StoreError.self) {
      try manager.database(for: profile.id)
    }
    try await manager.profileIndexDatabase.write { database in
      try database.execute(sql: "DROP TRIGGER fail_account_reset")
    }
    #expect(await coordinator.deleteAllLocalData())
    #expect(try await repository.fetchAll().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: state.path))
    #expect(!defaults.bool(forKey: SyncCoordinator.pendingProfileResetKey))
    #expect(!manager.isResettingAccount)
  }

  @Test
  func resetDrainsPreviouslyQueuedProfileCreationAndRejectsNewCreation() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let defaults = try #require(TemporaryUserDefaults.make())
    let store = ProfileStore(defaults: defaults, containerManager: manager)
    let coordinator = SyncCoordinator(containerManager: manager, userDefaults: defaults)
    _ = coordinator.addIndexObserver { store.loadCloudProfiles() }
    let started = AsyncGate()
    let gate = AsyncGate()
    _ = store.scheduleIndexMutation {
      await started.open()
      await gate.wait()
    }
    await started.wait()
    let beforeReset = Profile(label: "Before reset")
    store.addProfile(beforeReset)
    let reset = Task { await coordinator.deleteAllLocalData() }
    await expectEventually("account reset to block new profile writes") {
      manager.isResettingAccount
    }
    let duringReset = Profile(label: "During reset")
    store.addProfile(duringReset)
    #expect(!store.profiles.contains { $0.id == duringReset.id })
    await gate.open()
    #expect(await reset.value)
    await drainPendingMutations(store)
    #expect(try await manager.profileIndexRepository.fetchAll().isEmpty)
    #expect(store.profiles.isEmpty)
  }

  @Test
  func explicitDeletionRecordsIntentEvenWhenRemoteDeletionWonTheRace() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let store = ProfileStore(
      defaults: try #require(TemporaryUserDefaults.make()), containerManager: manager)
    let profile = Profile(label: "Already removed remotely")
    try await store.addProfilePersisting(profile)
    await drainPendingMutations(store)
    let repository = manager.profileIndexRepository
    try await Task.detached {
      try repository.applyRemoteChangesSync(saved: [], deleted: [profile.id])
    }.value
    #expect(try await repository.pendingProfileZoneDeletions().isEmpty)
    store.removeProfile(profile.id)
    await drainPendingMutations(store)
    #expect(try await repository.zoneDeletionIntentIfAbsent(id: profile.id) != nil)
    try await Task.detached {
      try repository.applyRemoteChangesSync(saved: [ProfileRow(domain: profile)], deleted: [])
    }.value
    #expect(try await repository.fetchAll().isEmpty)
  }

}

extension ProfileStoreDeletionTests {
  @Test
  func completedRemoteCleanupRejectsLaterStaleProfileSaves() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let repository = manager.profileIndexRepository
    let profile = Profile(label: "Remotely deleted")
    try await repository.upsert(profile)
    let queue = try manager.database(for: profile.id)
    try await Task.detached {
      try repository.applyRemoteChangesSync(saved: [], deleted: [profile.id])
    }.value
    #expect(await manager.deleteStore(for: profile.id))
    try await Task.detached {
      try repository.applyRemoteChangesSync(saved: [ProfileRow(domain: profile)], deleted: [])
    }.value
    #expect(try await repository.fetchAll().isEmpty)
    #expect(throws: ProfileContainerManager.StoreError.self) {
      try manager.database(for: profile.id)
    }
    #expect(throws: DatabaseError.self) { try queue.read { try AccountRow.fetchCount($0) } }
    #expect(try await repository.pendingProfileZoneDeletions().isEmpty)
  }

}
