import Foundation

extension ProfileStore {
  /// Adds a profile and does not return until its profile-index row is
  /// durable. Import uses this path so post-import sync cannot construct a
  /// per-profile handler before metadata such as `defaultTaxOwnerId` exists.
  func addProfilePersisting(_ profile: Profile) async throws {
    guard let containerManager else {
      logger.error("Cannot add CloudKit profile without ProfileContainerManager")
      return
    }
    guard !containerManager.isResettingAccount else {
      throw ProfileContainerManager.StoreError.accountResetInProgress
    }
    let previousActiveID = activeProfileID
    profiles.append(profile)
    let isFirstProfile = profiles.count == 1
    if isFirstProfile {
      activeProfileID = profile.id
      saveActiveProfileID()
    }

    let task = scheduleIndexMutation {
      do {
        try await containerManager.profileIndexRepository.upsert(profile)
        self.logger.debug("Added and persisted profile: \(profile.label) (\(profile.id))")
      } catch {
        self.profiles.removeAll { $0.id == profile.id }
        if isFirstProfile, self.activeProfileID == profile.id {
          self.activeProfileID = previousActiveID
          self.saveActiveProfileID()
        }
        throw error
      }
    }
    try await task.value
  }

  /// Import rollback waits for the durable metadata deletion and storage
  /// teardown, preserving a profile if the index write fails.
  func removeProfilePersisting(_ id: UUID) async throws {
    guard containerManager?.isResettingAccount != true else {
      throw ProfileContainerManager.StoreError.accountResetInProgress
    }
    guard profiles.contains(where: { $0.id == id }) else { return }
    let task = scheduleIndexMutation {
      if let containerManager = self.containerManager {
        try await containerManager.profileIndexRepository.deleteKnownProfile(id: id)
      }
      self.profiles.removeAll { $0.id == id }
      if self.activeProfileID == id {
        self.activeProfileID = self.profiles.first?.id
        self.saveActiveProfileID()
      }
      await self.finishProfileDeletion(id)
      self.logger.debug("Removed and persisted profile deletion: \(id)")
    }
    try await task.value
  }

  @discardableResult
  func updateProfilePersisting(
    id: UUID,
    applying update: @escaping (inout Profile) -> Void
  ) async throws -> Profile? {
    guard let containerManager else {
      guard let index = profiles.firstIndex(where: { $0.id == id }) else { return nil }
      update(&profiles[index])
      return profiles[index]
    }

    guard !containerManager.isResettingAccount else {
      throw ProfileContainerManager.StoreError.accountResetInProgress
    }
    // The update is applied against the latest optimistic copy once earlier
    // index writes have finished. The caller's transform is synchronous.
    let task = scheduleIndexMutation { () -> Profile? in
      while true {
        guard let index = self.profiles.firstIndex(where: { $0.id == id }) else { return nil }
        let base = self.profiles[index]
        var updated = base
        update(&updated)
        guard updated != base else { return base }

        guard try await containerManager.profileIndexRepository.updateExisting(updated) else {
          return nil
        }
        guard let currentIndex = self.profiles.firstIndex(where: { $0.id == id }) else {
          return nil
        }
        guard self.profiles[currentIndex] != base else {
          self.profiles[currentIndex] = updated
          self.logger.debug("Updated profile: \(updated.label)")
          return updated
        }
      }
    }
    return try await task.value
  }

}
