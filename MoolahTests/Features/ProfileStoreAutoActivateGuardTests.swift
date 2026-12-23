import Foundation
import Testing

@testable import Moolah

@Suite("ProfileStore — auto-activate guard")
@MainActor
struct ProfileStoreAutoActivateGuardTests {
  private func makeDefaults() throws -> UserDefaults {
    let defaults = try #require(TemporaryUserDefaults.make())
    return defaults
  }

  @Test("loadCloudProfiles auto-activates when welcomePhase == .landing")
  func autoActivatesWhenLanding() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let store = ProfileStore(
      defaults: try makeDefaults(),
      containerManager: manager
    )
    await drainPendingMutations(store)
    let profile = try await seedCloudProfile(manager)
    store.welcomePhase = .landing

    store.loadCloudProfiles()
    await drainPendingMutations(store)

    #expect(store.activeProfileID == profile.id)
  }

  @Test("loadCloudProfiles does NOT auto-activate when welcomePhase == .creating")
  func doesNotAutoActivateWhenCreating() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let store = ProfileStore(
      defaults: try makeDefaults(),
      containerManager: manager
    )
    await drainPendingMutations(store)
    _ = try await seedCloudProfile(manager)
    store.welcomePhase = .creating

    store.loadCloudProfiles()
    await drainPendingMutations(store)

    #expect(store.activeProfileID == nil)
    #expect(store.profiles.count == 1)
  }

  @Test("loadCloudProfiles auto-activates when welcomePhase is nil")
  func autoActivatesWhenPhaseNil() async throws {
    let manager = try ProfileContainerManager.forTesting()
    let store = ProfileStore(
      defaults: try makeDefaults(),
      containerManager: manager
    )
    await drainPendingMutations(store)
    let profile = try await seedCloudProfile(manager)
    store.welcomePhase = nil

    store.loadCloudProfiles()
    await drainPendingMutations(store)

    #expect(store.activeProfileID == profile.id)
  }
}
