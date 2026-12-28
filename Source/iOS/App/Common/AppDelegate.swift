// Copyright 2022 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import UIKit

private let fileLog = ICubeLog.logger("AppDelegate")

class AppDelegate: UIResponder, UIApplicationDelegate {
  var window: UIWindow?

  func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    // Before anything logs: a JIT debugger's undrained stdio pipe must not block main (ICUBE-AC).
    DebuggerStdio.makeStdioNonBlocking()
    #if DEBUG && os(iOS)
    if let mode = ProcessInfo.processInfo.environment["ICUBE_QA_TXM"], mode == "observe" || mode == "seed" {
      let manager = JitManager.shared()
      NSLog("[QA397] launch cookie=%d", manager.txmHandshakeBlocked ? 1 : 0)
      if mode == "seed" {
        manager.beginTXMHandshake()
        NSLog("[QA397] persisted interrupted-handshake fixture=%d", manager.txmHandshakeBlocked ? 1 : 0)
      }
    }
    #endif
    #if os(iOS)
    // SkinKit's log hooks, before the first skin or catalog line.
    SkinKitSetup.configure()
    #endif
    // Where TV bezels are stored and logged, before the first game resolves one.
    ICubeBezels.configure()
    // Where the shared lookup databases are, before the first game is looked up.
    LookupDatabaseSetup.configure()
    MotionSettings.registerDefaults()
    DSUSettings.registerDefaults()

    // Start Sentry as early as possible so it captures crashes during app launch. Configuration
    // lives in SentryTelemetryService (emulation-gated tracing + hang tracking).
    SentryTelemetryService.configure()
    // Before the launch's real work, so a launch that dies in it is noticed by the next one.
    LaunchSurvivalReporter.start(application: application)
    #if canImport(MetricKit) && !os(tvOS)
    // The app extensions can't receive MetricKit payloads; their signposts arrive here.
    ExtensionMetricsReporter.start()
    // Crashes and exits the crash handler cannot see: watchdog and memory kills.
    MetricKitDiagnosticsReporter.start()
    #endif

    // Settings-sync backbone: one global Config-changed hook (debounced auto-save of menu changes so
    // settings persist between runs, + a coalesced refresh notification so open settings UI re-reads
    // live Config after resets/external changes).
    DOLConfigBridge.startConfigAutoSyncBridge()

    // Single app-lifetime listener that resolves the resume/boot-into-state decision for
    // every emulation boot (see SaveStateService.resumeOrBootIntoPendingState()). Installed
    // once, here, instead of per-`EmulationScreen`-appearance so a navigation transition can
    // never leave two observers racing to consume the one-shot "Start Fresh" flag.
    SaveStateService.installDidStartObserver()
    PauseArbiter.shared.installObservers()
    SharedPlusEntitlement.shared.start()
    // Whether iFly is on the App Store yet, for the Plus wording. Fetched in the background; never blocks launch.
    SharedAppAvailability.start()

    LaunchSurvivalReporter.markPhase(.services)
    let started = ServiceManager.shared.application(application, didFinishLaunchingWithOptions: launchOptions)
    LaunchSurvivalReporter.markPhase(.servicesComplete)
    // DolphinCoreService has initialized the core by now; nothing at launch may take SIGPIPE back.
    BrokenPipeSignal.ensureIgnored(after: "launch services")
    TemporaryServerGame.removeAbandoned()
    // Reconnects remote-library game downloads that ran while iCube was suspended or ended.
    BackgroundGameDownloader.shared.activate()
    // Files mod downloads that finished while the app was gone, before the Mod Browser looks for them.
    ModDownloadManager.background.activate()
    RemoteGameDownloads.shared.start()
    #if os(iOS)
    // Seed local bundled skins after the user folder exists, without delaying launch or changing picks.
    Task { @MainActor in
      do {
        try await BundledControllerSkins.installIfNeededInBackground()
      } catch {
        fileLog.error("Bundled controller skin could not be installed: \(error.localizedDescription)")
      }
    }
    #endif
    // No game is running at launch, so a Live Activity still on screen belongs to a run that was
    // killed before it could end it.
    #if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
    GameActivityManager.end()
    #endif
    #if targetEnvironment(macCatalyst)
    // After the services: the menu-bar item reads the library-sharing state they set up.
    MacDesktopController.shared.start()
    MacGameMenu.start()
    #endif
    return started
  }

  #if targetEnvironment(macCatalyst)
  override func buildMenu(with builder: UIMenuBuilder) {
    super.buildMenu(with: builder)
    guard builder.system == .main else { return }
    // One library window. Allowing more than one scene is only what lets the app outlive it.
    builder.remove(menu: .newScene)
    let desktop = MacDesktopController.shared
    let importGame = UIKeyCommand(title: L("Import Game…"), action: #selector(importGameFromMenu(_:)),
                                  input: "o", modifierFlags: .command)
    builder.insertChild(UIMenu(title: "", options: .displayInline, children: [importGame, desktop.openRecentMenu()]),
                        atStartOfMenu: .file)
    let settings = UIKeyCommand(title: L("Settings…"), action: #selector(showSettingsFromMenu(_:)),
                                input: ",", modifierFlags: .command)
    builder.remove(menu: .preferences)
    builder.insertSibling(UIMenu(title: "", options: .displayInline, children: [settings, desktop.closeBehaviorMenu()]),
                          afterMenu: .about)
    // Brings the library window back, as the menu-bar item's Open iCube does.
    let showLibrary = UIAction(title: L("iCube Library")) { _ in
      MainActor.assumeIsolated { MacDesktopController.shared.openMainWindow() }
    }
    builder.insertChild(UIMenu(title: "", options: .displayInline, children: [showLibrary]), atStartOfMenu: .window)
    // ⌘F opens the library's search field. The system Find menu targets text views only, so it gives way.
    let search = UIKeyCommand(title: L("Search"), action: #selector(focusLibrarySearchFromMenu(_:)),
                              input: "f", modifierFlags: .command)
    builder.remove(menu: .find)
    builder.insertChild(UIMenu(title: "", options: .displayInline, children: [search]), atEndOfMenu: .edit)
    MacGameMenu.build(with: builder)
    // The default Help item only says that no help is available; link to the same places as About.
    let link = { (title: String, url: URL) -> UIAction in
      UIAction(title: title) { _ in
        MainActor.assumeIsolated { UIApplication.shared.open(url, options: [:], completionHandler: nil) }
      }
    }
    builder.replaceChildren(ofMenu: .help) { _ in
      [
        link(L("iCube Website"), AboutLinks.icube),
        link(L("iCube on GitHub"), AboutLinks.source),
        link(L("Report an Issue…"), AboutLinks.source.appendingPathComponent("issues")),
      ]
    }
  }

  @objc private func importGameFromMenu(_ sender: Any?) {
    MacDesktopController.shared.showLibrary(thenPost: "DOLShowImportGame")
  }

  @objc private func showSettingsFromMenu(_ sender: Any?) {
    if TVEmulationBridge.isRunning() {
      MacGameMenu.post(.settings)
    } else {
      MacDesktopController.shared.showLibrary(thenPost: "DOLShowSettings")
    }
  }

  @objc private func focusLibrarySearchFromMenu(_ sender: Any?) {
    MacDesktopController.shared.showLibrary(thenPost: "ICubeLibraryFocusSearch")
  }

  /// The library's Import and Search are not reachable from inside a game.
  override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
    if action == #selector(showSettingsFromMenu(_:)) {
      return !TVEmulationBridge.isRunning() || (!MacGameMenu.settingsBlockedByGame && !MacGameMenu.settingsBlockedByPause)
    }
    if action == #selector(importGameFromMenu(_:))
      || action == #selector(focusLibrarySearchFromMenu(_:)) {
      return !TVEmulationBridge.isRunning()
    }
    if let playing = MacGameMenu.canPerform(action) { return playing }
    return super.canPerformAction(action, withSender: sender)
  }

  /// `super` applies the enabled state; the Game menu's Pause item then follows the game.
  override func validate(_ command: UICommand) {
    super.validate(command)
    MacGameMenu.validate(command)
  }
  #endif

  func applicationWillTerminate(_ application: UIApplication) {
    ServiceManager.shared.applicationWillTerminate()
  }

  func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
    ServiceManager.shared.applicationDidReceiveMemoryWarning()
  }

  func application(_ app: UIApplication, open url: URL, options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
    ServiceManager.shared.open(url: url, options: options)
  }

  // Silent CloudKit pushes for iCloud sync (CloudSyncPushService). CloudKit keeps its own device token.
  func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {}

  func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
    CloudSyncPushService.shared.didFailToRegister(error)
  }

  func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                   fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
    CloudSyncPushService.shared.receive(userInfo, completion: completionHandler)
  }

  func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
    // For tvOS, override any storyboard-based scene configuration and provide a programmatic scene.
    // This prevents crashes due to missing storyboards and enables a SwiftUI-based root.
    if AppConsts.useSwiftUI {
      let role = connectingSceneSession.role
      let config = UISceneConfiguration(name: "Default Configuration", sessionRole: role)
      if role == .windowExternalDisplayNonInteractive {
        config.delegateClass = ExternalDisplaySceneDelegate.self
      } else {
        config.delegateClass = MainDisplaySceneDelegate.self
      }
      config.storyboard = nil
      return config
    } else {
      return UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
    }
  }

  func application(_ application: UIApplication, didDiscardSceneSessions sceneSessions: Set<UISceneSession>) {
    //
  }

  /// A remote-library game download, or a mod download, finished while iCube was suspended or not running.
  func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                   completionHandler: @escaping () -> Void) {
    if !BackgroundGameDownloader.shared.handleEvents(forSession: identifier, completion: completionHandler),
       !ModDownloadManager.background.handleEvents(forSession: identifier, completion: completionHandler) {
      completionHandler()
    }
  }
}
