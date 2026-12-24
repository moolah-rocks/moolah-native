import Foundation
import OSLog

extension ProfileSession {
  // MARK: - Import Pipeline

  /// Bundle of the full CSV import pipeline: the `ImportStore`, the import-rule
  /// store, and the three folder-watch pieces. Returned from `makeImportPipeline`
  /// so `ProfileSession.init` can assign all five fields in one step.
  struct ImportPipeline {
    let importStore: ImportStore
    let importRuleStore: ImportRuleStore
    let preferences: ImportPreferences
    let scanner: FolderScanService
    let watcher: FolderWatchService
  }

  /// One storage instance for a profile, shared by its sessions until
  /// permanent deletion. Settings stay device-local alongside staged files.
  struct ImportStorage {
    let staging: ImportStagingStore
    let preferences: ImportPreferences
  }

  /// Builds the complete CSV import pipeline for a profile: staging store,
  /// import rules, folder watch, and wires the delete-after-import default
  /// closure into `ImportStore` before returning.
  static func makeImportPipeline(
    backend: BackendProvider,
    profileId: UUID,
    containerManager: ProfileContainerManager?,
    usesInjectedDatabase: Bool
  ) throws -> ImportPipeline {
    let storage =
      try containerManager?.importStorage(for: profileId)
      ?? makeImportStorage(
        root: usesInjectedDatabase ? makeTemporaryImportStagingRoot() : importStagingRoot,
        profileId: profileId,
        logger: Logger(subsystem: "com.moolah.app", category: "ProfileSession"))
    let transferDetection = TransferDetectionCoordinator(
      transactions: backend.transactions, suggestions: backend.transferSuggestions)
    let importStore = ImportStore(
      backend: backend, staging: storage.staging, transferDetection: transferDetection)
    containerManager?.registerImportStore(importStore, for: profileId)
    let importRuleStore = ImportRuleStore(
      repository: backend.importRules,
      instrumentChanges: backend.instrumentChangeObserver)
    let folderWatch = Self.makeFolderWatch(
      preferences: storage.preferences,
      profileId: profileId,
      importStore: importStore
    )
    importStore.folderWatchDeleteAfterImport = { [preferences = folderWatch.preferences] in
      preferences.deleteAfterImportFolderDefault
    }
    return ImportPipeline(
      importStore: importStore,
      importRuleStore: importRuleStore,
      preferences: folderWatch.preferences,
      scanner: folderWatch.scanner,
      watcher: folderWatch.watcher
    )
  }

  // MARK: - Folder Watch Services

  /// Bundle of the services that make up folder-watch ingestion for a
  /// profile: the on-disk `ImportPreferences`, the catch-up `FolderScanService`,
  /// and the live `FolderWatchService`. Returned from `makeFolderWatch` so
  /// `ProfileSession.init` can assign each field in one step.
  struct FolderWatchServices {
    let preferences: ImportPreferences
    let scanner: FolderScanService
    let watcher: FolderWatchService
  }

  /// Builds folder-watch services using the profile-owned settings.
  static func makeFolderWatch(
    preferences: ImportPreferences,
    profileId: UUID,
    importStore: ImportStore
  ) -> FolderWatchServices {
    let scanner = FolderScanService(
      profileId: profileId,
      importStore: importStore,
      preferences: preferences)
    let watcher = FolderWatchService(
      importStore: importStore,
      preferences: preferences,
      scan: { await scanner.scanForNewFiles() })
    return FolderWatchServices(preferences: preferences, scanner: scanner, watcher: watcher)
  }

  /// Opens the per-profile CSV import staging store. Falls back to a scratch
  /// directory in the tmp dir (which cannot fail in practice on Apple
  /// platforms) if the real directory can't be opened, so the pipeline
  /// remains functional in the degraded mode.
  ///
  /// The tmp-dir fallback is itself fallible; if it raises (unwritable system
  /// tmp directory or sandbox denial that also denies the fallback), the
  /// failure is logged at fault level and the app crashes — there is no
  /// further degradation path that keeps the user's data safe.
  static func makeImportStorage(
    root: URL,
    profileId: UUID,
    logger: Logger
  ) -> ImportStorage {
    let directory = importStagingDirectory(for: profileId, root: root)
    let preferences = ImportPreferences(directory: directory)
    do {
      let staging = try ImportStagingStore(directory: directory)
      return ImportStorage(staging: staging, preferences: preferences)
    } catch {
      let fallback = importStagingFallbackDirectory(for: profileId, root: root)
      logger.error(
        "Failed to open CSV import staging at \(directory.path, privacy: .public): \(error.localizedDescription, privacy: .public). Falling back to tmp."
      )
      guard let staging = try? ImportStagingStore(directory: fallback) else {
        logger.fault(
          "Failed to open CSV import staging fallback at \(fallback.path, privacy: .public). Profile \(profileId, privacy: .public)."
        )
        fatalError(
          "ImportStagingStore failed to open at both primary and tmp fallback paths.")
      }
      return ImportStorage(staging: staging, preferences: preferences)
    }
  }
}
