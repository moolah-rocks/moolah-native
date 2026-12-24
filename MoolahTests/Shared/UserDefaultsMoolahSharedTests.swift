import Foundation
import Testing

@testable import Moolah

@Suite("UserDefaults+MoolahShared")
@MainActor
struct UserDefaultsMoolahSharedTests {
  @Test
  func developmentUsesDottedLowercaseEnvironmentSuffix() {
    #expect(UserDefaults.sharedSuiteName(for: .development) == "rocks.moolah.app.development")
  }

  @Test
  func productionUsesDottedLowercaseEnvironmentSuffix() {
    #expect(UserDefaults.sharedSuiteName(for: .production) == "rocks.moolah.app.production")
  }

  @Test
  func testHostUsesTemporarySharedDefaults() throws {
    try #require(
      Bundle.main.object(forInfoDictionaryKey: "MoolahIsolatedTestStorage") as? String == "YES")
    let defaults = UserDefaults.moolahShared
    let key = "moolah.test.\(UUID().uuidString)"
    defer { defaults.removeObject(forKey: key) }
    defaults.set("test", forKey: key)
    #expect(defaults.synchronize())
    let suite = TemporaryUserDefaults.sharedSuiteURL.path
    #expect(defaults.persistentDomain(forName: suite)?[key] as? String == "test")
  }
}
