// swiftlint:disable multiline_arguments
// Reason: swift-format wraps long initialisers / SwiftUI builders across
// multiple lines in a way the multiline_arguments rule disagrees with.

import CloudKit
import ImportExtensionKit
import OSLog
import SwiftUI

// Command-menu definitions live in `MoolahDomainCommands.swift`.

@main
@MainActor
struct MoolahApp: App {
  @Environment(\.scenePhase) private var scenePhase
  // internal (was private) so the `+Lifecycle` extension can use these in
  // scene-phase / URL-scheme handlers.
  let containerManager: ProfileContainerManager
  let syncCoordinator: SyncCoordinator
  /// The seeded profile ID under `--ui-testing`, or `nil` for production
  /// launches. Stored as `let` because `MoolahApp.init` runs once per
  /// process; the value is decided at launch and never changes.
  private let uiTestingProfileId: UUID?
  /// True when the process was launched with `--ui-testing`, regardless of
  /// whether the seed hydrates a profile. Welcome-view seeds intentionally
  /// leave `uiTestingProfileId` unset (see `UITestSeedHydrator`) so we also
  /// need a seed-agnostic flag to drive launcher presentation.
  private let isUITesting: Bool
  /// True for app-hosted unit-test launches. Unit tests need the app binary
  /// loaded, but they must not present SwiftUI windows.
  private let suppressAutomaticMainWindow: Bool
  /// Stable identifier for the primary `WindowGroup(for:)`. Exposed so
  /// `UITestingLauncherView` can call `openWindow(id:)` to open a default
  /// instance with a nil binding — `ProfileWindowView` resolves the
  /// seeded profile (or falls back to `WelcomeView`) on its own.
  static let mainWindowID = "profile-window"
  @State var profileStore: ProfileStore
  // internal (was private) so `+Lifecycle` can log under the shared
  // subsystem/category.
  let logger = Logger(subsystem: "com.moolah.app", category: "BackgroundSync")
  @State var pendingNavigation: PendingNavigation?
  /// App-scope sink for `moolah://` deep links parsed by `DeepLinkRouter`.
  /// One instance per app so every window observes the same pending
  /// destination. The `importStoreProvider` is wired in `init` to resolve
  /// the active profile's `ImportStore` at call time so a deep link picks
  /// up whichever session is currently open (production runs only have
  /// one active session at a time; on macOS the first one is canonical).
  @State var deepLinkCoordinator = DeepLinkCoordinator()
  /// Surfaces unconsumed App Group inbox files (the "Review Later"
  /// workflow) in the main window. App-scope so a single banner state
  /// is shared by every window observing the inbox; the model resolves
  /// the inbox writer once at launch — `InboxWriter.shared()` returns
  /// `nil` when the App Group entitlement is unavailable (e.g. under
  /// `--ui-testing`), in which case the model is rooted at an ephemeral
  /// temp directory so it permanently reports `.none`.
  @State var pendingImportsBannerModel: PendingImportsBannerModel

  #if os(macOS)
    @NSApplicationDelegateAdaptor(ScriptingBridge.self) var scriptingBridge
    @State var mcpController: MCPServerController
    private let backupManager: StoreBackupManager
    // internal so `+Lifecycle` can iterate open sessions for
    // `PRAGMA optimize` on resign-active.
    @State var sessionManager: SessionManager
  #else
    @State private var activeSession: ProfileSession?
    // internal so `+Lifecycle` can iterate open sessions for
    // `PRAGMA optimize` on resign-active.
    @State var sessionManager: SessionManager
  #endif

  init() {
    // Anchor the upcoming-card first-paint timer at process start. Without
    // this eager reference, the tracker's `launchTime` lazy global only
    // initializes when the view first reads it (after the data has loaded),
    // making the measured elapsed time uselessly close to zero. See
    // `plans/2026-04-27-upcoming-card-cold-load-plan.md`.
    UpcomingFirstPaintTracker.anchorLaunchTime()

    // UI-testing launch mode: swap the on-disk profile index for an
    // in-memory one and hydrate it from UI_TESTING_SEED. CloudKit sync and
    // telemetry are skipped entirely — the app runs against `TestBackend`
    // shaped storage (in-memory `CloudKitBackend`) so XCUITest flows never
    // touch the user's iCloud. See guides/UI_TEST_GUIDE.md §6.
    let uiTestingSeed = Self.uiTestingSeed(from: CommandLine.arguments)
    let isUITestingLaunch = uiTestingSeed != nil

    // One-shot removal of the obsolete `Caches/{exchange,stock,crypto}`
    // JSON cache directories; rate caches live in per-profile SQLite.
    // Isolated test launches must never mutate the host user's caches
    // or persistent application-support directory.
    if !TemporaryTestStorage.isIsolatedLaunch {
      Self.cleanupLegacyRateCachesOnce()
      Self.cleanupLegacySwiftDataStoresOnce()
    }
    let setup = Self.makeContainerSetup(uiTestingSeed: uiTestingSeed)

    // Build the app-level shared instrument registry + market-data
    // services pointed at the profile-index DB, construct the
    // SyncCoordinator, and rotate the registry's sync hooks in. See
    // MoolahApp+Setup for details.
    let coordinator = Self.bootstrapSyncCoordinator(setup: setup)
    containerManager = setup.manager
    syncCoordinator = coordinator
    uiTestingProfileId = setup.uiTestingProfileId
    isUITesting = isUITestingLaunch
    suppressAutomaticMainWindow = Self.shouldSuppressAutomaticMainWindow(
      isUITesting: isUITestingLaunch,
      isRunningTests: TemporaryTestStorage.isIsolatedLaunch || Self.isRunningUnderXCTest())
    Self.applySeedProgressFixtures(seed: uiTestingSeed, coordinator: coordinator)

    // UI-testing mode must NOT read the user's real UserDefaults; remote
    // profiles are persisted there by `ProfileStore.loadFromDefaults` and
    // would bleed into the seeded container otherwise. A per-launch
    // suite gives the store an isolated, ephemeral defaults store.
    let storeDefaults = Self.profileStoreDefaults(isUITesting: isUITestingLaunch)
    let store = ProfileStore(
      defaults: storeDefaults,
      containerManager: setup.manager,
      syncCoordinator: coordinator
    )
    _profileStore = State(initialValue: store)

    Self.configureSyncCoordinator(
      store: store,
      coordinator: coordinator,
      isUITesting: isUITestingLaunch)

    let sessionManager = Self.makeSessionManager(
      setup: setup, store: store, coordinator: coordinator)

    #if os(macOS)
      backupManager = StoreBackupManager()
    #endif
    _sessionManager = State(initialValue: sessionManager)

    // Wire the deep-link coordinator + banner model as a pair. The
    // coordinator resolves the active session's `ImportStore` at call
    // time, and the banner taps drain through it. See
    // `makeDeepLinkAndBannerModel` for the rationale.
    let (deepLink, bannerModel) = Self.makeDeepLinkAndBannerModel(
      sessionManager: sessionManager)
    _deepLinkCoordinator = State(initialValue: deepLink)
    _pendingImportsBannerModel = State(initialValue: bannerModel)
    #if os(macOS)
      let mcp = Self.makeMCPController(
        sessions: sessionManager,
        isolated: TemporaryTestStorage.isIsolatedLaunch || Self.isRunningUnderXCTest())
      _mcpController = State(initialValue: mcp)
      scriptingBridge.mcpController = mcp
    #endif
  }

  var body: some Scene {
    #if os(macOS)
      WindowGroup(id: Self.mainWindowID, for: Profile.ID.self) { $profileID in
        // UI-testing mode pins the window to the seeded profile; the
        // per-window binding is used only in production launches.
        ProfileWindowView(profileID: uiTestingProfileId ?? profileID)
          .defaultAppStorage(TemporaryTestStorage.isIsolatedLaunch ? .moolahShared : .standard)
          .environment(profileStore)
          .environment(sessionManager)
          .environment(containerManager)
          .environment(syncCoordinator)
          .environment(deepLinkCoordinator)
          .environment(pendingImportsBannerModel)
          .environment(\.pendingNavigation, $pendingNavigation)
          .onOpenURL { url in handleURL(url) }
          .task {
            // Isolated fixture containers are ephemeral and must never
            // write backups to the user's Application Support directory.
            guard !TemporaryTestStorage.isIsolatedLaunch else { return }
            await backupManager.performDailyBackup(
              profiles: profileStore.profiles,
              containerManager: containerManager
            )
            // Cancellation-aware loop instead of `Timer.scheduledTimer`,
            // which would outlive the `.task` body and leak when the
            // window goes away. SwiftUI cancels this `.task` on view
            // disappearance, so the sleep throws and the loop exits.
            while !Task.isCancelled {
              try? await Task.sleep(for: .seconds(86400))
              guard !Task.isCancelled else { break }
              await backupManager.performDailyBackup(
                profiles: profileStore.profiles,
                containerManager: containerManager
              )
            }
          }
      }
      // Opt out of SwiftUI's external-event auto-spawn. `WindowGroup(for:)`
      // listens to incoming `NSUserActivity` continuations on a channel
      // that is independent of `NSApplicationDelegate.application(_:continue:)`
      // — returning `true` from the delegate signals AppKit but does NOT
      // suppress this channel, so without the opt-out every Handoff
      // continuation spawns a second window behind the active one
      // (`#386`). Handoff payloads are routed in-process through
      // `ScriptingBridge.application(_:continue:)` → `HandoffContinuationHandler`
      // → `NavigationBridge`, so the WindowGroup never needs to handle
      // external events itself. `UITestingLauncherView` deliberately uses
      // `openWindow(id:)` rather than `openWindow(value:)` because the
      // empty match set also blocks cross-scene `openWindow(value:)`
      // routing into this group.
      .handlesExternalEvents(matching: [])
      // Opt out of NSWindow state restoration under `--ui-testing` so a
      // stale window from a previous test (e.g. one that ended on the
      // Analysis view with a CancellationError) cannot get restored into
      // the next test's launch as a phantom second window. Production
      // launches keep the default `.automatic` behaviour.
      .restorationBehavior(suppressAutomaticMainWindow || isUITesting ? .disabled : .automatic)
      .defaultLaunchBehavior(suppressAutomaticMainWindow ? .suppressed : .automatic)
      .onChange(of: scenePhase) { _, newPhase in
        handleScenePhaseChange(newPhase)
      }
      .commands {
        AboutCommands()
        ProfileCommands(
          profileStore: profileStore, sessionManager: sessionManager,
          containerManager: containerManager, syncCoordinator: syncCoordinator)
        NewItemCommands()
        TransactionFileCommands()
        RefreshCommands()
        SidebarCommands()
        ToolbarCommands()
        InspectorCommands()
        ViewMenuToggleCommands()
        MoolahDomainCommands()
      }

      // The auxiliary Windows below all opt out of SwiftUI's external-event
      // auto-spawn for the same reason as the main `WindowGroup` above
      // (`#386`). When the main group declines an incoming `NSUserActivity`,
      // SwiftUI falls through to the next scene in declaration order whose
      // match set still accepts it — without this opt-out, every Handoff
      // continuation would spawn the About window (or whichever scene came
      // next). `openWindow(id:)` from menu items is unaffected, since it
      // does not route through external-event matching.
      Window("About Moolah", id: "about") {
        AboutView()
      }
      .windowResizability(.contentSize)
      .windowStyle(.hiddenTitleBar)
      .handlesExternalEvents(matching: [])

      Window("Keyboard Shortcuts", id: "keyboard-shortcuts") {
        KeyboardShortcutsView()
      }
      .windowResizability(.contentSize)
      .handlesExternalEvents(matching: [])

      Settings {
        SettingsView()
          .defaultAppStorage(TemporaryTestStorage.isIsolatedLaunch ? .moolahShared : .standard)
          .environment(mcpController)
          .environment(profileStore)
          .environment(sessionManager)
          .environment(containerManager)
          .environment(syncCoordinator)
      }
      .windowResizability(.contentMinSize)

      // Auto-open the main window on `--ui-testing` launches.
      // `WindowGroup(for: Profile.ID.self)` does not present without an
      // explicit value, so a hidden launcher Window with
      // `.defaultLaunchBehavior(.presented)` calls `openWindow(…)` and
      // immediately dismisses itself. Presented for every UI-testing launch
      // — including Welcome seeds that leave `uiTestingProfileId` nil, so
      // `WelcomeView` still gets a window to render into. Suppressed in
      // production, where normal scene restoration opens the window.
      Window("UI Testing Launcher", id: "ui-testing-launcher") {
        UITestingLauncherView()
      }
      .windowResizability(.contentSize)
      .defaultLaunchBehavior(isUITesting ? .presented : .suppressed)
      .handlesExternalEvents(matching: [])
    #else
      WindowGroup {
        ProfileRootView(activeSession: $activeSession)
          .defaultAppStorage(TemporaryTestStorage.isIsolatedLaunch ? .moolahShared : .standard)
          .environment(profileStore)
          .environment(sessionManager)
          .environment(containerManager)
          .environment(syncCoordinator)
          .environment(deepLinkCoordinator)
          .environment(pendingImportsBannerModel)
          .environment(\.pendingNavigation, $pendingNavigation)
          .onOpenURL { url in handleURL(url) }
      }
      .onChange(of: scenePhase) { _, newPhase in
        handleScenePhaseChange(newPhase)
      }
      .commands {
        NewItemCommands()
        RefreshCommands()
        ViewMenuToggleCommands()
      }
    #endif
  }

}
