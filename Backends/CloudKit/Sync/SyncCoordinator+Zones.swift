@preconcurrency import CloudKit
import Foundation
import OSLog

// Zone-level handling for `SyncCoordinator`: proactive zone creation, remote
// zone-deletion responses, and iCloud account-change handling.
@MainActor
extension SyncCoordinator {

  // MARK: - Zone Creation

  func ensureZoneExists(_ zoneID: CKRecordZone.ID) async {
    do {
      let zone = CKRecordZone(zoneID: zoneID)
      _ = try await CloudKitContainer.app.privateCloudDatabase.save(zone)
      logger.info("Ensured zone exists: \(zoneID.zoneName)")
    } catch {
      logger.error("Failed to ensure zone exists \(zoneID.zoneName): \(error, privacy: .public)")
    }
  }

  /// Creates a zone and re-queues pending records after creation succeeds.
  /// Records are stored in `pendingZoneCreation` so `nextRecordZoneChangeBatch` skips them.
  func ensureProfileZone(
    _ zoneID: CKRecordZone.ID,
    pendingChanges: [CKSyncEngine.PendingRecordZoneChange]
  ) {
    // Merge with any existing pending changes for this zone
    pendingZoneCreation[zoneID, default: []].append(contentsOf: pendingChanges)

    // Don't start a duplicate task
    guard zoneCreationTasks[zoneID] == nil else { return }

    zoneCreationTasks[zoneID] = Task {
      await self.ensureZoneExists(zoneID)
      // Re-queue the stored records
      if let changes = self.pendingZoneCreation.removeValue(forKey: zoneID) {
        self.syncEngine?.state.add(pendingRecordZoneChanges: changes)
        self.refreshPendingUploadsMirror()
        self.logger.info(
          "Re-queued \(changes.count) changes after zone creation for \(zoneID.zoneName)")
      }
      self.zoneCreationTasks.removeValue(forKey: zoneID)
    }
  }

  // MARK: - Account Changes

  /// Single setter for iCloud availability and its `progress` mirror.
  /// Replaces direct writes to `iCloudAvailability` from `handleAccountChange`
  /// and `completeStart`. When transitioning to `.available` the call also
  /// fires `progress.didStart(iCloudAvailable: true)` so the indicator
  /// enters `.connecting` once the async availability probe resolves —
  /// `completeStart` runs before the probe returns.
  @MainActor
  func applyICloudAvailability(_ availability: ICloudAvailability) {
    let wasAvailable = iCloudAvailability == .available
    iCloudAvailability = availability
    let reason: ICloudAvailability.UnavailableReason?
    if case .unavailable(let unavailableReason) = availability {
      reason = unavailableReason
    } else {
      reason = nil
    }
    progress.setICloudUnavailable(reason: reason)
    if availability == .available && !wasAvailable {
      progress.didStart(iCloudAvailable: true)
    }
  }

  /// Maps a CloudKit account-change type to ``ICloudAvailability`` and
  /// applies it. Pure assignment — safe to call on every event, including
  /// the synthetic first-launch `.signIn`.
  ///
  /// `.signIn` / `.switchAccounts` both mean "we now have a usable
  /// account" → `.available`. `.signOut` → `.unavailable(.notSignedIn)`.
  func applyAvailability(
    from changeType: CKSyncEngine.Event.AccountChange.ChangeType
  ) {
    switch changeType {
    case .signIn, .switchAccounts:
      applyICloudAvailability(.available)
    case .signOut:
      applyICloudAvailability(.unavailable(reason: .notSignedIn))
    @unknown default:
      logger.warning(
        "Unhandled account-change type — iCloudAvailability not updated"
      )
    }
  }

  func handleAccountChange(_ change: CKSyncEngine.Event.AccountChange) async {
    // Update observable availability first — pure assignment that is
    // safe to fire on every event (including the synthetic first-launch
    // `.signIn`), so views react immediately. The isFirstLaunch-gated
    // zone-reset work below runs exactly as before.
    applyAvailability(from: change.changeType)

    switch change.changeType {
    case .signIn:
      if userDefaults.bool(forKey: Self.pendingProfileResetKey), !(await deleteAllLocalData()) {
        pauseForIncompleteProfileReset()
        return
      }
      if isFirstLaunch {
        logger.info("Synthetic sign-in on first launch — skipping re-upload")
        isFirstLaunch = false
      } else {
        logger.info("Account signed in — re-uploading all local data")
        await queueAllExistingRecordsForAllZones()
      }

    case .signOut:
      logger.info("Account signed out — deleting all local data and sync state")
      guard await deleteAllLocalData() else {
        pauseForIncompleteProfileReset()
        return
      }

    case .switchAccounts:
      logger.info("Account switched — full reset")
      guard await deleteAllLocalData() else {
        pauseForIncompleteProfileReset()
        return
      }

    @unknown default:
      break
    }
  }

  @discardableResult
  func deleteAllLocalData() async -> Bool {
    userDefaults.set(true, forKey: Self.pendingProfileResetKey)
    await containerManager.beginAccountReset()
    await drainIndexAppliesForAccountReset()
    // The index wipe journals each removed profile before deleting its row.
    // Keep the reset gate until every local removal and state reset succeeds.
    do {
      try profileIndexHandler.deleteLocalData()
      let removed = await containerManager.replayLocalProfileCleanup()
      notifyIndexObservers()
      guard removed else { return false }
      try removeStateSerialization()
      try await containerManager.profileIndexRepository.clearResetRemovalMarkers()
      clearAllBackfillScanFlags()
      isFetchingChanges = false
      dataHandlers.removeAll()
      cachedGRDBRepositories.removeAll()
      userDefaults.removeObject(forKey: Self.pendingProfileResetKey)
      containerManager.isResettingAccount = false
      return true
    } catch {
      logger.error(
        "Profile reset could not complete: \(error.localizedDescription, privacy: .public)")
      return false
    }
  }

  /// A failed reset must not send/fetch with the old account's state. Retry
  /// through the normal startup gate, which can also resume after relaunch.
  func pauseForIncompleteProfileReset() {
    stop()
    applyICloudAvailability(.unavailable(reason: .temporarilyUnavailable))
    guard isCloudKitAvailable else { return }
    launchTask = Task { @MainActor [weak self] in
      do {
        try await Task.sleep(for: .seconds(30))
        guard !Task.isCancelled else { return }
        self?.start()
      } catch is CancellationError {
        // The coordinator was stopped.
      } catch {
        self?.logger.error(
          "Profile reset retry interrupted: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  // MARK: - Fetched Database Changes (Zone Deletions)

  func handleFetchedDatabaseChanges(
    _ changes: CKSyncEngine.Event.FetchedDatabaseChanges
  ) async {
    for deletion in changes.deletions {
      let zoneType = Self.parseZone(deletion.zoneID)

      switch deletion.reason {
      case .deleted:
        await handleZoneDeleted(deletion.zoneID, zoneType: zoneType)

      case .purged:
        await handleZonePurged(deletion.zoneID, zoneType: zoneType)

      case .encryptedDataReset:
        handleEncryptedDataReset(deletion.zoneID, zoneType: zoneType)

      @unknown default:
        logger.warning("Unknown zone deletion reason for \(deletion.zoneID.zoneName)")
      }
    }
  }

  func handleZoneDeleted(_ zoneID: CKRecordZone.ID, zoneType: ZoneType) async {
    switch zoneType {
    case .profileIndex:
      logger.warning("Profile-index zone was deleted remotely — removing local data")
      guard await deleteAllLocalData() else {
        pauseForIncompleteProfileReset()
        return
      }

    case .profileData(let profileId):
      logger.warning("Profile zone deleted: \(profileId) — removing local data")
      if let handler = try? handlerForProfileZone(profileId: profileId, zoneID: zoneID) {
        _ = handler.deleteLocalData()
      }
      // Records have been wiped; any re-created zone starts with no system fields and
      // must be re-scanned. Clear the flag so the next backfill pass picks it up.
      clearBackfillScanFlag(for: profileId)

    case .unknown:
      break
    }
  }

  func handleZonePurged(_ zoneID: CKRecordZone.ID, zoneType: ZoneType) async {
    // Purge: delete data AND state file (forces full re-fetch of all zones)
    switch zoneType {
    case .profileIndex:
      logger.warning("Profile-index zone purged — deleting data and state")
      guard await deleteAllLocalData() else {
        pauseForIncompleteProfileReset()
        return
      }

    case .profileData(let profileId):
      logger.warning("Profile zone purged: \(profileId) — deleting data")
      if let handler = try? handlerForProfileZone(profileId: profileId, zoneID: zoneID) {
        _ = handler.deleteLocalData()
      }
      clearBackfillScanFlag(for: profileId)

    case .unknown:
      break
    }
    // Delete shared state file — all zones re-fetch
    deleteStateSerialization()
  }

  func handleEncryptedDataReset(_ zoneID: CKRecordZone.ID, zoneType: ZoneType) {
    // Delete state file, clear system fields, re-queue records
    deleteStateSerialization()

    switch zoneType {
    case .profileIndex:
      logger.warning("Encrypted data reset for profile-index — re-uploading")
      profileIndexHandler.clearAllSystemFields()
      let recordIDs = profileIndexHandler.queueAllExistingRecords()
      if !recordIDs.isEmpty {
        syncEngine?.state.add(
          pendingRecordZoneChanges: recordIDs.map { .saveRecord($0) })
        refreshPendingUploadsMirror()
      }

    case .profileData(let profileId):
      logger.warning("Encrypted data reset for profile \(profileId) — re-uploading")
      if let handler = try? handlerForProfileZone(profileId: profileId, zoneID: zoneID) {
        handler.clearAllSystemFields()
        let recordIDs = handler.queueAllExistingRecords()
        if !recordIDs.isEmpty {
          syncEngine?.state.add(
            pendingRecordZoneChanges: recordIDs.map { .saveRecord($0) })
          refreshPendingUploadsMirror()
        }
      }
      // System fields were cleared; if a later crash happens before the re-upload
      // persists, the next backfill scan must revisit this profile instead of
      // trusting a stale "complete" flag from before the reset.
      clearBackfillScanFlag(for: profileId)

    case .unknown:
      break
    }
  }
}
