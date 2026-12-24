import CloudKit
import Foundation

extension ProfileContainerManager {
  /// Coalesce cleanup from account resets, profile reloads and explicit
  /// user deletion. An admitted cleanup completes even if a caller is cancelled.
  @discardableResult
  func deleteStore(for profileId: UUID) async -> Bool {
    if let existing = deletionTasks[profileId] { return await existing.value }
    let task = Task { @MainActor in
      defer { self.deletionTasks.removeValue(forKey: profileId) }
      do {
        guard try await self.profileIndexRepository.beginProfileCleanup(id: profileId) else {
          return false
        }
        try await self.drainProfileResources(profileId)
        guard try await self.profileIndexRepository.commitProfileCleanup(id: profileId) else {
          return false
        }
        let paths = self.storagePaths(for: profileId)
        let removeStorage = self.removeStorage
        let removed = try await self.profileIndexRepository.completeProfileCleanup(id: profileId) {
          for path in paths { try Self.removeIfPresent(path, remove: removeStorage) }
        }
        guard removed else { return false }
        self.didRemoveProfile?(profileId)
        self.scheduleCloudKitZoneDeletion(for: profileId)
        return true
      } catch {
        self.logger.error(
          "Could not finish profile deletion: \(error.localizedDescription, privacy: .public)")
        return false
      }
    }
    deletionTasks[profileId] = task
    return await task.value
  }

  private func drainProfileResources(_ profileId: UUID) async throws {
    let stores = importStores.removeValue(forKey: profileId)?.compactMap(\.store) ?? []
    for store in stores { store.stopAcceptingImports() }
    prepareProfileRemoval?(profileId)
    await prepareSyncProfileRemoval?(profileId)
    for store in stores { await store.drainImports() }
    let cleanups = Array(sessionCleanupTasks[profileId, default: [:]].values)
    for task in cleanups { await task.value }
    if let storage = importStorageByProfile.removeValue(forKey: profileId) {
      storage.preferences.invalidate()
      await storage.staging.invalidate()
    }
    try await closeCachedStore(for: profileId)
  }

  func registerSessionCleanup(_ task: Task<Void, Never>, for profileId: UUID) {
    let id = UUID()
    sessionCleanupTasks[profileId, default: [:]][id] = task
    Task { @MainActor [weak self] in
      await task.value
      self?.sessionCleanupTasks[profileId]?.removeValue(forKey: id)
      if self?.sessionCleanupTasks[profileId]?.isEmpty == true {
        self?.sessionCleanupTasks.removeValue(forKey: profileId)
      }
    }
  }

  private func storagePaths(for profileId: UUID) -> [URL] {
    var paths = [
      ProfileSession.importStagingDirectory(for: profileId, root: importStagingRoot),
      ProfileSession.importStagingFallbackDirectory(for: profileId, root: importStagingRoot),
    ]
    if !inMemory {
      paths.append(
        URL.moolahScopedApplicationSupport.appending(
          path: "Moolah-\(profileId.uuidString).syncstate"))
      paths.append(ProfileSession.profileDatabaseDirectory(for: profileId))
    }
    return paths
  }

  nonisolated private static func removeIfPresent(
    _ url: URL, remove: @Sendable (URL) throws -> Void
  ) throws {
    do {
      try remove(url)
    } catch let error as NSError
      where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError
    {
      // The path was already absent.
    }
  }

  @discardableResult
  func replayLocalProfileCleanup() async -> Bool {
    do {
      let snapshot = try await profileIndexRepository.lifecycleSnapshot()
      for id in snapshot.pendingCleanupIDs {
        _ = await deleteStore(for: id)
      }
      return try await profileIndexRepository.lifecycleSnapshot().pendingCleanupIDs.isEmpty
    } catch {
      logger.error(
        "Could not read pending profile cleanup: \(error.localizedDescription, privacy: .public)")
      return false
    }
  }

  /// The journal contains only explicit user zone deletes. Local-only
  /// cleanup after a remote deletion or account reset has no remote intent.
  func replayCloudKitZoneDeletions() async {
    guard !inMemory, !isResettingAccount else { return }
    do {
      for intent in try await profileIndexRepository.pendingProfileZoneDeletions() {
        if let id = UUID(uuidString: intent.recordName) { scheduleCloudKitZoneDeletion(for: id) }
      }
    } catch {
      logger.error(
        "Could not read pending zone deletions: \(error.localizedDescription, privacy: .public)")
    }
  }

  private func scheduleCloudKitZoneDeletion(for profileId: UUID) {
    guard !inMemory, !isResettingAccount, zoneDeletionTasks[profileId] == nil else { return }
    let repository = profileIndexRepository
    let logger = logger
    let task = Task { @MainActor [weak self] in
      defer { self?.zoneDeletionTasks.removeValue(forKey: profileId) }
      do {
        guard let intent = try await repository.zoneDeletionIntentIfAbsent(id: profileId),
          self?.isResettingAccount == false, !Task.isCancelled
        else { return }
        let zoneID = CKRecordZone.ID(
          zoneName: DeletionJournal.dataZoneName(for: profileId),
          ownerName: CKCurrentUserDefaultName)
        do {
          try await CloudKitContainer.app.privateCloudDatabase.deleteRecordZone(withID: zoneID)
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem
        {
          // An already-deleted zone is confirmed too.
        }
        guard !Task.isCancelled else { return }
        try await repository.confirmProfileZoneDeletion(intent)
        logger.info("Deleted CloudKit zone for profile \(profileId, privacy: .public)")
      } catch {
        if !Task.isCancelled {
          logger.error(
            "Failed to delete CloudKit zone for profile \(profileId, privacy: .public): \(error.localizedDescription, privacy: .public)"
          )
        }
      }
    }
    zoneDeletionTasks[profileId] = task
  }

  func cancelCloudKitZoneDeletion(for profileId: UUID) {
    zoneDeletionTasks[profileId]?.cancel()
  }

  func cancelCloudKitZoneDeletions() {
    for task in zoneDeletionTasks.values { task.cancel() }
  }

  func registerProfileStore(_ store: ProfileStore) {
    profileStores.removeAll { $0.store == nil }
    profileStores.append(ProfileStoreReference(store: store))
  }

  func beginAccountReset() async {
    isResettingAccount = true
    let tasks = Array(zoneDeletionTasks.values)
    for task in tasks { task.cancel() }
    for task in tasks { await task.value }
    // No new ProfileStore mutations are admitted while the reset gate is
    // set. Finish already-admitted writes before wiping their index rows.
    for store in profileStores.compactMap(\.store) {
      await store.drainIndexMutationsForAccountReset()
    }
  }
}
