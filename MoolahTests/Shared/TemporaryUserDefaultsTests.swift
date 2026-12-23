import Foundation
import Testing

@testable import Moolah

struct TemporaryUserDefaultsTests {
  @Test
  func writesPreferencesInsideTemporaryDirectory() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let defaults = try #require(TemporaryUserDefaults.make(directory: directory))
    defaults.set("test", forKey: "value")
    #expect(defaults.synchronize())
    let files = try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil)
    let file = try #require(files.first)
    let data = try Data(contentsOf: file)
    let plist = try #require(
      PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    #expect(plist["value"] as? String == "test")
  }

  @Test
  func instancesHaveIndependentPreferences() throws {
    let first = try #require(TemporaryUserDefaults.make())
    let second = try #require(TemporaryUserDefaults.make())
    first.set("first", forKey: "value")
    #expect(second.string(forKey: "value") == nil)
  }
}
