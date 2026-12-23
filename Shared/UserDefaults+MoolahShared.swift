import Foundation

extension UserDefaults {
  /// Defaults suite scoped to the current CloudKit environment so a
  /// Development build cannot read or write state owned by a Production
  /// build (and vice versa). Production code paths inject this in place
  /// of `.standard`. Tests continue to inject their own
  /// `TemporaryUserDefaults` for isolation.
  ///
  @MainActor static let moolahShared: UserDefaults = {
    // The dedicated Debug-Tests host declares its storage mode in the
    // bundle, so isolation is available even before XCTest injects its
    // launch environment. UI-test launches also opt in explicitly.
    if Bundle.main.object(forInfoDictionaryKey: "MoolahIsolatedPreferences") as? String == "YES"
      || CommandLine.arguments.contains("--ui-testing")
    {
      guard let defaults = TemporaryUserDefaults.makeShared() else {
        preconditionFailure("Unable to create isolated shared test defaults")
      }
      return defaults
    }
    return makeSharedSuite(for: .resolved())
  }()

  // MARK: - Key constants

  /// Kill-switch for the on-device narration feature. Absent key is treated as
  /// `true` (default on) — check `object(forKey:) == nil` before reading to
  /// distinguish "absent" from "explicitly off".
  static let insightsNarrationEnabledKey = "insightsNarrationEnabled"

  // MARK: - Factory

  /// Factory used by `moolahShared`. Exposed so tests can verify the
  /// suite-name format for both environments without process-level
  /// Info.plist swapping. Mirrors the `CloudKitEnvironment.resolve(from:)`
  /// pattern that `CloudKitEnvironmentTests` uses.
  static func sharedSuiteName(for env: CloudKitEnvironment) -> String {
    "rocks.moolah.app.\(env.storageSubdirectory.lowercased())"
  }

  static func makeSharedSuite(for env: CloudKitEnvironment) -> UserDefaults {
    let suiteName = sharedSuiteName(for: env)
    // `UserDefaults(suiteName:)` returns `nil` only for reserved suite
    // names (e.g. literal `"Apple Global Domain"`). Neither of our
    // env-suffixed names is reserved, so the fallback is unreachable in
    // practice but keeps the return type non-optional.
    return UserDefaults(suiteName: suiteName) ?? .standard
  }
}
