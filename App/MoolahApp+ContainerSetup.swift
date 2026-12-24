import Foundation
import GRDB

extension MoolahApp {
  /// Build the `ProfileContainerManager` — either backed by the user's
  /// on-disk profile index or, under UI testing, by an in-memory one
  /// hydrated from the requested seed.
  static func makeContainerSetup(uiTestingSeed: UITestSeed?) -> ContainerSetup {
    do {
      if let seed = uiTestingSeed {
        UnifiedInstrumentIdentityMigration.resetGateFlag(in: .moolahShared)
        UnifiedInstrumentIdentityAliasCleanup.resetGateFlag(in: .moolahShared)
        let manager = try ProfileContainerManager.forTesting()
        let profile = try UITestSeedHydrator.hydrate(seed, into: manager)
        return ContainerSetup(manager: manager, uiTestingProfileId: profile?.id)
      }

      if TemporaryTestStorage.isIsolatedLaunch {
        return ContainerSetup(
          manager: try ProfileContainerManager.forTesting(), uiTestingProfileId: nil)
      }

      let profileIndexURL = URL.moolahScopedApplicationSupport
        .appending(path: "Moolah", directoryHint: .isDirectory)
        .appending(path: "profile-index.sqlite")
      let profileIndexDatabase = try ProfileIndexDatabase.open(at: profileIndexURL)

      let manager = ProfileContainerManager(profileIndexDatabase: profileIndexDatabase)
      return ContainerSetup(manager: manager, uiTestingProfileId: nil)
    } catch {
      fatalError("Failed to initialize ProfileContainerManager: \(error)")
    }
  }

}
