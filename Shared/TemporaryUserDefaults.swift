import Foundation

/// An isolated preferences suite stored in a temporary file. An absolute
/// suite name keeps Foundation's normal UserDefaults behavior while avoiding
/// persistent domains in the developer's Library/Preferences directory.
enum TemporaryUserDefaults {
  static func make(directory: URL = testDirectory) -> UserDefaults? {
    make(suiteURL: directory.appending(path: "moolah-test-\(UUID().uuidString)"))
  }

  static let sharedSuiteURL = testDirectory.appending(
    path: "moolah-test-shared-\(UUID().uuidString)")

  static func makeShared() -> UserDefaults? {
    make(suiteURL: sharedSuiteURL)
  }

  private static func make(suiteURL: URL) -> UserDefaults? {
    do {
      try FileManager.default.createDirectory(
        at: suiteURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    } catch {
      return nil
    }
    return UserDefaults(suiteName: suiteURL.path)
  }

  /// CLI runners own a per-run directory they remove after the test process
  /// exits. Xcode and previews can use a process-specific temporary directory.
  static let testDirectory: URL = {
    if let path = ProcessInfo.processInfo.environment[UITestEnvironment.preferencesDirectory],
      !path.isEmpty
    {
      return URL(fileURLWithPath: path, isDirectory: true)
    }
    return processDirectory
  }()

  private static let processDirectory: URL = {
    let directory = URL.temporaryDirectory.appending(
      path: "moolah-test-preferences-\(UUID().uuidString)", directoryHint: .isDirectory)
    atexit {
      try? FileManager.default.removeItem(at: TemporaryUserDefaults.processDirectory)
    }
    return directory
  }()
}
