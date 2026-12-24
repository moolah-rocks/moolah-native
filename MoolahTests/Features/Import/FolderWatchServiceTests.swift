#if os(macOS)
  import Foundation
  import Testing

  @testable import Moolah

  @MainActor
  struct FolderWatchServiceTests {
    @Test
    func stoppingDuringCatchupPreventsStreamRestart() async throws {
      let root = ProfileSession.makeTemporaryImportStagingRoot()
      let watched = root.appending(path: "watched", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
      let preferences = ImportPreferences(directory: root)
      preferences.setWatchedFolder(watched)
      let resolved = try #require(preferences.resolveWatchedFolder())
      if resolved.startedAccess { resolved.url.stopAccessingSecurityScopedResource() }
      let (backend, _) = try TestBackend.create()
      let storage = try ImportStagingStore(directory: root.appending(path: "staging"))
      let importStore = ImportStore(
        backend: backend, staging: storage,
        transferDetection: TransferDetectionCoordinator(
          transactions: backend.transactions, suggestions: backend.transferSuggestions))
      let started = AsyncGate()
      let gate = AsyncGate()
      let watcher = FolderWatchService(
        importStore: importStore, preferences: preferences,
        scan: {
          await started.open()
          await gate.wait()
        })
      let start = Task { await watcher.start() }
      await started.wait()
      watcher.stop()
      await gate.open()
      await start.value
      #expect(!watcher.isWatching)
    }
  }
#endif
