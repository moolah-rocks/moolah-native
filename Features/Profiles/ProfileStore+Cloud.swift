import CloudKit
import Foundation

// Cloud-profile loading, iCloud validation helpers, and UserDefaults
// persistence for `ProfileStore`. All members execute on the main
// actor (`ProfileStore` is `@MainActor`).
extension ProfileStore {

  // MARK: - Cloud Profile Loading

  /// Load an authoritative index snapshot only after optimistic index
  /// mutations have settled. Generation checks reject a stale read that
  /// completes after a newer load or mutation has started.
  func loadCloudProfiles(isInitialLoad: Bool = false) {
    guard let containerManager else { return }
    guard indexMutationCount == 0, !isApplyingCloudLoad else {
      needsCloudReload = true
      return
    }
    cloudLoadGeneration &+= 1
    let generation = cloudLoadGeneration
    let repo = containerManager.profileIndexRepository
    let task = Task { [weak self] in
      do {
        let snapshot = try await repo.lifecycleSnapshot()
        guard let self, self.cloudLoadGeneration == generation, self.indexMutationCount == 0,
          !Task.isCancelled
        else { return }
        self.isApplyingCloudLoad = true
        defer {
          self.isApplyingCloudLoad = false
          self.resumeDeferredCloudLoad()
        }
        await self.applyLoadedProfiles(
          snapshot, isInitialLoad: isInitialLoad, generation: generation)
      } catch {
        self?.logger.error("Failed to load cloud profiles: \(error, privacy: .public)")
      }
    }
    trackMutation(task)
  }

  private func applyLoadedProfiles(
    _ snapshot: GRDBProfileIndexRepository.LifecycleSnapshot, isInitialLoad: Bool, generation: Int
  ) async {
    containerManager?.migrateLegacyImportPreferences()
    let loaded = snapshot.profiles
    let loadedIDs = Set(loaded.map(\.id))
    if isInitialLoad {
      let deletedIDs = Set(snapshot.pendingCleanupIDs)
      let localOnly = profiles.filter { !loadedIDs.contains($0.id) && !deletedIDs.contains($0.id) }
      profiles = loaded + localOnly
    } else {
      profiles = loaded
    }
    if let activeProfileID, snapshot.pendingCleanupIDs.contains(activeProfileID) {
      self.activeProfileID = profiles.first?.id
      saveActiveProfileID()
    }
    logger.debug("Loaded \(self.profiles.count) cloud profiles")

    // If this load produced cloud profiles, any pending retry is now
    // redundant — cancel it so we don't do unnecessary work after the
    // store is ready.
    if !profiles.isEmpty {
      cancelPendingRetry()
    }

    reconcileActiveProfile()

    // Process only durable cleanup intents from committed deletions or
    // account resets, never infer destructive work from a snapshot diff.
    for id in snapshot.pendingCleanupIDs where !loadedIDs.contains(id) {
      guard cloudLoadGeneration == generation, indexMutationCount == 0 else { break }
      if await finishProfileDeletion(id) {
        logger.info("Removed local storage for deleted profile \(id)")
      }
    }
  }

  private func reconcileActiveProfile() {
    // Auto-select a profile when none is active AND there is exactly one
    // profile in total (e.g. new device receiving its first cloud profile
    // from another device). Suppressed when `WelcomeView` is mid-create —
    // see design spec §3.3 race condition. With two or more profiles, the
    // `WelcomeView` picker (state 5) lets the user choose explicitly.
    if activeProfileID == nil,
      profiles.count == 1,
      let first = profiles.first,
      welcomePhase != .creating
    {
      self.activeProfileID = first.id
      saveActiveProfileID()
      logger.debug("Auto-selected profile: \(first.id)")
    } else if welcomePhase == .creating {
      logger.debug("Skipped auto-select — welcomePhase == .creating")
    } else if activeProfileID == nil, profiles.count > 1 {
      let profileCount = profiles.count
      logger.debug(
        "Skipped auto-select — \(profileCount) profiles present, picker will choose"
      )
    }

    // Recover from a stale `activeProfileID` that points to a profile
    // not in the loaded set. Two ways to reach this state:
    // (1) the profile was deleted on another device while this device
    //     was offline; or
    // (2) the user switched between Debug and Release builds — both
    //     share the bundle id (and so the UserDefaults domain), but
    //     they target different CloudKit containers
    //     (`iCloud.rocks.moolah.app.test` vs `…app.v2`), so the saved
    //     id can be valid in one container and unknown in the other.
    // The recovery runs on the initial load too, gated on a non-empty
    // result so a stale-empty initial read can't drop a legitimate
    // active id. `welcomePhase != .creating` mirrors the auto-activate
    // path's race protection so an in-flight WelcomeView "Create
    // Profile" tap isn't overwritten by a concurrent cloud load.
    if !profiles.isEmpty,
      let staleID = activeProfileID,
      !profiles.contains(where: { $0.id == staleID }),
      welcomePhase != .creating
    {
      self.activeProfileID = profiles.first?.id
      saveActiveProfileID()
      logger.debug(
        "stale activeProfileID \(staleID) → \(self.activeProfileID?.uuidString ?? "nil")"
      )
    }
  }

  // MARK: - Validation

  func validateiCloudAvailability() async -> Bool {
    isValidating = true
    validationError = nil
    defer { isValidating = false }

    guard CloudKitAuthProvider.isCloudKitAvailable else {
      // No CloudKit entitlements — allow local-only profiles.
      return true
    }

    do {
      let status = try await CloudKitContainer.app.accountStatus()
      if status == .available {
        return true
      } else {
        validationError = "iCloud is not available. Please sign in to iCloud in Settings."
        return false
      }
    } catch {
      validationError = "Could not check iCloud availability"
      return false
    }
  }

  // MARK: - Retry scheduling

  /// Recovers from a stale-empty initial load by retrying once after
  /// a short delay. The launch-time SwiftData → GRDB profile-index
  /// migration may still be in flight when `ProfileStore.init` runs
  /// its synchronous and async fetches, so both can return zero
  /// rows even when the user has profiles. Without the retry the
  /// re-read never happens: `SessionManager.session(for:)` is
  /// driven by `profiles`, so an empty list means no
  /// `ProfileSession` is constructed, and any subsequent CKSyncEngine
  /// fetch for that profile's data zone traps in
  /// `SyncCoordinator.handlerForProfileZone(profileId:zoneID:)`.
  ///
  /// The retry fires whenever `profiles.isEmpty`, regardless of
  /// `activeProfileID`. A fresh-install or wiped device legitimately
  /// has no saved active profile but still needs the post-migration
  /// re-read so the chain above can complete.
  ///
  /// Mechanism: cancels any prior retry, flips `isCloudLoadPending`
  /// while it sleeps for one second, then calls `loadCloudProfiles()`
  /// (which itself populates `profiles` from GRDB).
  func scheduleRetryIfNeeded() {
    guard profiles.isEmpty else { return }

    // Cancel any existing retry before starting a new one so we never run
    // two pending retries concurrently.
    retryTask?.cancel()

    isCloudLoadPending = true
    logger.debug("Cloud profiles empty on initial load, scheduling retry")
    retryTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(1))
      guard !Task.isCancelled, let self, self.profiles.isEmpty else {
        self?.isCloudLoadPending = false
        self?.retryTask = nil
        return
      }
      self.logger.debug("Retrying cloud profile load")
      self.loadCloudProfiles()
      self.isCloudLoadPending = false
      self.retryTask = nil
    }
  }

  /// Cancels any in-flight retry task. Called when an external event (such as
  /// a remote change notification driving `loadCloudProfiles()`) makes the
  /// pending retry redundant.
  func cancelPendingRetry() {
    guard retryTask != nil else { return }
    retryTask?.cancel()
    retryTask = nil
    isCloudLoadPending = false
  }

  // MARK: - Persistence

  func loadFromDefaults() {
    let savedIDString = defaults.string(forKey: Self.activeProfileKey)
    if let idString = savedIDString,
      let id = UUID(uuidString: idString)
    {
      // Validate against all profiles after cloud profiles are loaded;
      // for now just restore the saved ID
      activeProfileID = id
      logger.debug("Restored active profile: \(id)")
    } else {
      activeProfileID = nil
      logger.debug(
        "No saved active profile (saved=\(savedIDString ?? "nil"))"
      )
    }
  }

  func saveActiveProfileID() {
    if let activeProfileID {
      defaults.set(activeProfileID.uuidString, forKey: Self.activeProfileKey)
      logger.debug("Saved active profile: \(activeProfileID)")
    } else {
      defaults.removeObject(forKey: Self.activeProfileKey)
      logger.debug("Cleared active profile key")
    }
  }
}
