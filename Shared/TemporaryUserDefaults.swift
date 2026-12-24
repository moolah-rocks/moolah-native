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

  static let testDirectory = TemporaryTestStorage.directory.appending(
    path: "preferences", directoryHint: .isDirectory)
}
