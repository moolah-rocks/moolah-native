import Foundation
import Testing

@testable import Moolah

@MainActor
struct ProfileSessionImportStorageTests {
  @Test
  func inMemorySessionStagesInsideRunStorage() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let profile = Profile(label: "CSV staging test")
    let session = try ProfileSession(
      resources: .disconnected, profile: profile, containerManager: manager)
    let path = await session.importStore.staging.stagingPath(for: UUID())

    #expect(path.path.hasPrefix(TemporaryTestStorage.directory.path + "/"))
    #expect(!FileManager.default.fileExists(atPath: manager.importStagingRoot.path))
  }

  @Test
  func reopenedSessionCanReadStagedFilesForSameInMemoryProfile() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let profile = Profile(label: "CSV staging test")
    let first = try ProfileSession(
      resources: .disconnected, profile: profile, containerManager: manager)
    let id = UUID()
    let path = await first.importStore.staging.stagingPath(for: id)
    let bytes = Data("test".utf8)
    let failed = FailedImportFile(
      id: id, originalFilename: "test.csv", stagingPath: path,
      error: "test", parsedAt: Date())
    try await first.importStore.staging.stageFailed(failed, data: bytes)

    let reopened = try ProfileSession(
      resources: .disconnected, profile: profile, containerManager: manager)
    #expect(first.importStore.staging === reopened.importStore.staging)
    #expect(try await reopened.importStore.staging.data(forFailedId: id) == bytes)
    let secondID = UUID()
    let second = FailedImportFile(
      id: secondID, originalFilename: "second.csv",
      stagingPath: await reopened.importStore.staging.stagingPath(for: secondID),
      error: "test", parsedAt: Date())
    async let restage: Void = first.importStore.staging.stageFailed(failed, data: bytes)
    async let additional: Void = reopened.importStore.staging.stageFailed(second, data: bytes)
    _ = try await (restage, additional)
    #expect(try await reopened.importStore.staging.failedFiles().count == 2)
  }

  @Test
  func injectedDatabaseWithoutManagerUsesTemporaryStaging() async throws {
    let session = try ProfileSession(
      resources: .disconnected, profile: Profile(label: "CSV staging test"),
      database: ProfileDatabase.openInMemory())
    let path = await session.importStore.staging.stagingPath(for: UUID())

    #expect(path.path.hasPrefix(TemporaryTestStorage.directory.path + "/"))
  }

  @Test
  func deletingProfileRemovesItsStagingDirectory() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let profile = Profile(label: "CSV staging test")
    let session = try ProfileSession(
      resources: .disconnected, profile: profile, containerManager: manager)
    let id = UUID()
    let path = await session.importStore.staging.stagingPath(for: id)
    let failed = FailedImportFile(
      id: id, originalFilename: "test.csv", stagingPath: path,
      error: "test", parsedAt: Date())
    try await session.importStore.staging.stageFailed(failed, data: Data("test".utf8))
    let profileDirectory = path.deletingLastPathComponent().deletingLastPathComponent()

    session.importPreferences.deleteAfterImportFolderDefault = true
    let gate = AsyncGate()
    let started = AsyncGate()
    let admitted = Task {
      await session.importStore.enqueueImport {
        await started.open()
        await gate.wait()
        // A cancelled-but-admitted operation can still finish an atomic write.
        let completion = Task {
          try await session.importStore.staging.stageFailed(failed, data: Data("test".utf8))
        }
        _ = await completion.result
        return .cancelled
      }
    }
    await started.wait()
    let deletion = Task { await manager.deleteStore(for: profile.id) }
    await expectEventually("import admission to close") { !session.importStore.acceptsImports }
    #expect(FileManager.default.fileExists(atPath: profileDirectory.path))
    await gate.open()
    _ = await admitted.value
    #expect(await deletion.value)

    #expect(!FileManager.default.fileExists(atPath: profileDirectory.path))
    await #expect(throws: ImportStagingStore.StagingError.invalidated) {
      try await session.importStore.staging.stageFailed(failed, data: Data("test".utf8))
    }
    session.importPreferences.deleteAfterImportFolderDefault = false
    #expect(!FileManager.default.fileExists(atPath: profileDirectory.path))
  }

  @Test
  func onDiskStagingRootSurvivesManagerRecreation() async throws {
    let root = ProfileSession.makeTemporaryImportStagingRoot()
    let profile = Profile(label: "Persistent staging")
    let index = try ProfileIndexDatabase.openInMemory()
    let manager = ProfileContainerManager(profileIndexDatabase: index, importStagingRoot: root)
    let session = try ProfileSession(
      resources: .disconnected, profile: profile, containerManager: manager,
      database: ProfileDatabase.openInMemory())
    let id = UUID()
    let file = FailedImportFile(
      id: id, originalFilename: "test.csv",
      stagingPath: await session.importStore.staging.stagingPath(for: id),
      error: "test", parsedAt: Date())
    let bytes = Data("persistent staged bytes".utf8)
    try await session.importStore.staging.stageFailed(file, data: bytes)
    session.importPreferences.deleteAfterImportFolderDefault = true

    let reopenedManager = ProfileContainerManager(
      profileIndexDatabase: index, importStagingRoot: root)
    let reopened = try ProfileSession(
      resources: .disconnected, profile: profile, containerManager: reopenedManager,
      database: ProfileDatabase.openInMemory())
    #expect(try await reopened.importStore.staging.data(forFailedId: id) == bytes)
    #expect(reopened.importPreferences.deleteAfterImportFolderDefault)
  }

  @Test
  func perProfileImportPreferencesAreIsolatedAndMigrated() async throws {
    let root = ProfileSession.makeTemporaryImportStagingRoot()
    let index = try ProfileIndexDatabase.openInMemory()
    let first = Profile(label: "First")
    let second = Profile(label: "Second")
    let repository = GRDBProfileIndexRepository(database: index)
    try await repository.upsert(first)
    try await repository.upsert(second)
    let legacy = ImportPreferences(directory: root)
    legacy.deleteAfterImportFolderDefault = true

    let manager = ProfileContainerManager(
      profileIndexDatabase: index, inMemory: true, importStagingRoot: root)
    let firstStorage = try manager.importStorage(for: first.id)
    let secondStorage = try manager.importStorage(for: second.id)
    #expect(firstStorage.preferences.deleteAfterImportFolderDefault)
    #expect(secondStorage.preferences.deleteAfterImportFolderDefault)
    #expect(
      !FileManager.default.fileExists(atPath: root.appending(path: "import-preferences.json").path))
    firstStorage.preferences.deleteAfterImportFolderDefault = false
    #expect(secondStorage.preferences.deleteAfterImportFolderDefault)
    let newStorage = try manager.importStorage(for: UUID())
    #expect(!newStorage.preferences.deleteAfterImportFolderDefault)
    _ = try await repository.delete(id: first.id)
    #expect(await manager.deleteStore(for: first.id))
    #expect(FileManager.default.fileExists(atPath: root.appending(path: second.id.uuidString).path))
  }

  @Test
  func legacySettingsMigrateWhenProfilesArriveAfterManagerInitialization() async throws {
    let root = ProfileSession.makeTemporaryImportStagingRoot()
    let legacy = ImportPreferences(directory: root)
    legacy.deleteAfterImportFolderDefault = true
    let manager = ProfileContainerManager(
      profileIndexDatabase: try ProfileIndexDatabase.openInMemory(), inMemory: true,
      importStagingRoot: root)
    let profile = Profile(label: "Migrated")
    try await manager.profileIndexRepository.upsert(profile)
    #expect(try manager.importStorage(for: profile.id).preferences.deleteAfterImportFolderDefault)
    #expect(
      !FileManager.default.fileExists(atPath: root.appending(path: "import-preferences.json").path))
  }

}
