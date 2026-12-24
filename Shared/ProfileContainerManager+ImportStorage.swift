import Foundation

extension ProfileContainerManager {
  /// A cleanup intent blocks opening the deleted profile, including the
  /// startup interval before ProfileStore or the sync coordinator replays it.
  func requireAvailableProfile(_ profileId: UUID) throws {
    guard !isResettingAccount, deletionTasks[profileId] == nil,
      try !profileIndexRepository.isProfileStorageUnavailableSync(id: profileId)
    else { throw StoreError.profileBeingDeleted }
  }

  func migrateLegacyImportPreferences() {
    let legacy = importStagingRoot.appending(path: "import-preferences.json")
    guard FileManager.default.fileExists(atPath: legacy.path) else { return }
    do {
      try ImportPreferences.migrateSharedPreferences(
        root: importStagingRoot, profileIDs: profileIndexRepository.fetchAllSync().map(\.id))
      for storage in importStorageByProfile.values { storage.preferences.reloadFromDisk() }
    } catch {
      logger.error(
        "Could not migrate shared import settings: \(error.localizedDescription, privacy: .public)")
    }
  }

  func importStorage(for profileId: UUID) throws -> ProfileSession.ImportStorage {
    try requireAvailableProfile(profileId)
    migrateLegacyImportPreferences()
    if let existing = importStorageByProfile[profileId] { return existing }
    let storage = ProfileSession.makeImportStorage(
      root: importStagingRoot, profileId: profileId, logger: logger)
    importStorageByProfile[profileId] = storage
    return storage
  }

  func registerImportStore(_ store: ImportStore, for profileId: UUID) {
    // Keep weak references to stores whose sessions have been evicted but
    // whose admitted imports may still be completing.
    var references = importStores[profileId, default: []].filter { $0.store != nil }
    references.append(ImportStoreReference(store: store))
    importStores[profileId] = references
  }
}
