import Foundation
import OSLog

/// Run-owned storage for test and preview fixtures. CLI runners remove their
/// root after the app/test process exits. Direct Xcode launches get a unique
/// process directory, removed on normal exit.
enum TemporaryTestStorage {
  private static let configuredDirectory: URL? = {
    guard let path = ProcessInfo.processInfo.environment[UITestEnvironment.storageDirectory],
      !path.isEmpty
    else { return nil }
    return URL(fileURLWithPath: path, isDirectory: true)
  }()

  /// The dedicated Debug-Tests host declares its mode before XCTest injects
  /// the environment. Direct CLI test/benchmark launches also provide an
  /// explicit run-owned directory, and UI tests pass a launch argument.
  static let isIsolatedLaunch =
    Bundle.main.object(forInfoDictionaryKey: "MoolahIsolatedTestStorage") as? String == "YES"
    || CommandLine.arguments.contains("--ui-testing") || configuredDirectory != nil

  static let directory = configuredDirectory ?? processDirectory

  private static let processDirectory: URL = {
    let directory = URL.temporaryDirectory.appending(
      path: "moolah-test-storage-\(UUID().uuidString)", directoryHint: .isDirectory)
    atexit {
      do {
        try FileManager.default.removeItem(at: TemporaryTestStorage.processDirectory)
      } catch let error as NSError
        where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError
      {
        // No fixture wrote to this root.
      } catch {
        Logger(subsystem: "com.moolah.app", category: "TemporaryTestStorage").warning(
          "Could not clean temporary test storage: \(error.localizedDescription, privacy: .public)")
      }
    }
    return directory
  }()
}
