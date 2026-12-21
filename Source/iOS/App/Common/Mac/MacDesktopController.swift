// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if targetEnvironment(macCatalyst)
import Combine
import MacDesktopRules
import UIKit

private let fileLog = ICubeLog.logger("MacDesktopController")

/// Mac only. Owns the menu-bar item and decides what happens when the last window closes, so a
/// desktop install can keep sharing its library on the local network with no window open. The first
/// close asks whether to keep running in the menu bar (with a checkbox to hide the Dock icon) and
/// remembers the answer. Also builds the app menu's close settings and File ▸ Open Recent.
/// The rules live in `DesktopPresence` and `CloseBehavior`; AppKit is reached through `ICMacAppKitBridge`.
@MainActor
final class MacDesktopController {
  static let shared = MacDesktopController()

  static let closeBehaviorMenuIdentifier = UIMenu.Identifier("com.joemattiello.icube.menu.closeBehavior")
  static let openRecentMenuIdentifier = UIMenu.Identifier("com.joemattiello.icube.menu.openRecent")

  private static let statusSymbolName = "gamecontroller.fill"
  private static let appName = "iCube"
  private let store = DesktopPresence.closeBehaviorStore()
  /// Loaded in `start()`.
  private(set) var settings = CloseBehaviorSettings.initial
  private var cancellables: Set<AnyCancellable> = []
  private var observers: [NSObjectProtocol] = []
  private var backgroundActivity: NSObjectProtocol?
  private var sharingLibrary = false
  private var hasMenuBarItem = false
  private var started = false
  private var terminating = false
  /// The first-close alert is up (or about to be), so further closes do not ask again.
  private var isPrompting = false

  func start() {
    guard !started else { return }
    started = true
    // No registered default for the keep-running key: `CloseBehaviorStore` reads a stored value as
    // "already answered", and a registered one would look stored, so nobody would ever be asked.
    settings = store.load()
    hasMenuBarItem = ICMacAppKitBridge.installStatusItem(withSymbolName: Self.statusSymbolName, toolTip: Self.appName)

    sharingLibrary = ContinuityManager.shared.sharesLibrary
    ContinuityManager.shared.$sharesLibrary
      .sink { [weak self] shares in
        Task { @MainActor in self?.sharingChanged(to: shares) }
      }
      .store(in: &cancellables)

    let center = NotificationCenter.default
    // Only app windows count: an external display's scene coming or going is not a window opening
    // or closing, so it neither brings the Dock icon back nor runs the close rules.
    observers.append(center.addObserver(forName: UIScene.willConnectNotification, object: nil, queue: .main) { [weak self] note in
      let scene = note.object as? UIScene
      Task { @MainActor in
        guard let scene, scene.session.role == .windowApplication else { return }
        self?.sceneWillConnect()
      }
    })
    observers.append(center.addObserver(forName: UIScene.didDisconnectNotification, object: nil, queue: .main) { [weak self] note in
      let scene = note.object as? UIScene
      Task { @MainActor in
        guard let scene, scene.session.role == .windowApplication else { return }
        self?.sceneDidDisconnect(ObjectIdentifier(scene))
      }
    })
    observers.append(center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor in self?.terminating = true }
    })
    refresh()
  }

  // MARK: - Windows

  private func mainWindowScenes(excluding closed: ObjectIdentifier? = nil) -> [UIWindowScene] {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .filter { $0.session.role == .windowApplication && ObjectIdentifier($0) != closed }
  }

  var hasMainWindow: Bool { !mainWindowScenes().isEmpty }

  /// Brings the app forward and makes sure it has a window, reusing the closed window's session
  /// when the system kept one so its size and position come back.
  func openMainWindow() {
    // Back in the Dock first: an accessory app cannot become the active app with a window.
    ICMacAppKitBridge.setShowsDockIcon(true)
    ICMacAppKitBridge.activateApp()
    let application = UIApplication.shared
    let session = mainWindowScenes().first?.session
      ?? application.openSessions.first { $0.role == .windowApplication }
    let request = session.map { UISceneSessionActivationRequest(session: $0) }
      ?? UISceneSessionActivationRequest(role: .windowApplication)
    application.activateSceneSession(for: request) { error in
      fileLog.error("iCube: could not open the main window: \(error.localizedDescription)")
      // Reopening the app makes UIKit create a window when it has none.
      DispatchQueue.main.async { ICMacAppKitBridge.reopenApp() }
    }
  }

  /// Posts a library notification (Import Game, Settings), opening the window first when there is none.
  func showLibrary(thenPost name: String) {
    if hasMainWindow {
      ICMacAppKitBridge.activateApp()
      NotificationCenter.default.post(name: NSNotification.Name(name), object: nil)
    } else {
      // The new window's library posts it once its observers are registered.
      LibraryObserverQueue.enqueue(NSNotification.Name(name))
      openMainWindow()
    }
  }

  /// Any window brings the Dock icon back.
  private func sceneWillConnect() {
    ICMacAppKitBridge.setShowsDockIcon(true)
    refresh()
  }

  private func sceneDidDisconnect(_ closed: ObjectIdentifier?) {
    guard !terminating, !isPrompting, mainWindowScenes(excluding: closed).isEmpty else { return }
    let action = DesktopPresence.afterLastWindowCloses(
      settings: settings, gameRunning: TVEmulationBridge.isRunning(), hasMenuBarItem: hasMenuBarItem)
    switch action {
    case .stayInMenuBar:
      applyDockPolicy(hasWindow: false)
      refresh()
    case .quit:
      quit()
    case .ask:
      // The alert runs a modal loop, so not from inside the scene's teardown.
      isPrompting = true
      DispatchQueue.main.async { [weak self] in
        MainActor.assumeIsolated { self?.runFirstClosePrompt() }
      }
    }
  }

  private func runFirstClosePrompt() {
    defer { isPrompting = false }
    // A window may have come back (a Dock click) before the alert could show.
    guard !terminating, !hasMainWindow else { return }
    var hideDockIcon = ObjCBool(settings.hideDockIcon)
    let result = ICMacAppKitBridge.runFirstClosePrompt(
      withMessage: L("Keep iCube running in the menu bar?"),
      informativeText: L("iCube can stay in the menu bar after you close its window, so it can keep sharing your library and opens again quickly. You can change this later from the menu bar item or the iCube menu."),
      keepButtonTitle: L("Keep in Menu Bar"),
      quitButtonTitle: L("Quit iCube"),
      hideDockIconTitle: L("Hide the Dock icon while no window is open"),
      hideDockIconDefault: settings.hideDockIcon,
      hideDockIcon: &hideDockIcon)
    switch result {
    case .keepInMenuBar:
      settings = CloseBehavior.settings(settings, answering: .keepInMenuBar(hideDockIcon: hideDockIcon.boolValue))
      store.save(settings)
      applyDockPolicy()
      refresh()
    case .quit:
      settings = CloseBehavior.settings(settings, answering: .quit)
      store.save(settings)
      if hasMainWindow {
        refresh()
      } else {
        quit()
      }
    case .unavailable:
      // No alert could be shown. Stay in the menu bar with the Dock icon and ask next time.
      ICMacAppKitBridge.setShowsDockIcon(true)
      refresh()
    @unknown default:
      ICMacAppKitBridge.setShowsDockIcon(true)
      refresh()
    }
  }

  /// The Dock icon hides only while no window is open and the user chose to keep running with it hidden.
  private func applyDockPolicy(hasWindow: Bool? = nil) {
    let policy = CloseBehavior.dockIconPolicy(hasWindow: hasWindow ?? hasMainWindow, settings: settings)
    ICMacAppKitBridge.setShowsDockIcon(policy == .shown)
  }

  private func quit() {
    terminating = true
    ICMacAppKitBridge.terminateApp()
  }

  // MARK: - Close settings

  func setKeepRunningInMenuBar(_ keepRunning: Bool) {
    settings.keepRunningInMenuBar = keepRunning
    settings.hasAnsweredPrompt = true
    save()
    // Turned off with no window open: nothing is left to show, so quit as a close would have.
    if !keepRunning, !hasMainWindow {
      quit()
    }
  }

  func setHideDockIcon(_ hide: Bool) {
    settings.hideDockIcon = hide
    settings.hasAnsweredPrompt = true
    save()
  }

  /// Shows the first-close alert again on the next close. The current choices stay as its starting point.
  func askOnNextClose() {
    store.resetPrompt()
    settings = store.load()
    refresh()
  }

  private func save() {
    store.save(settings)
    applyDockPolicy()
    refresh()
  }

  /// The app menu's "When the Last Window Closes" submenu. Its checkmarks are read each time it opens.
  func closeBehaviorMenu() -> UIMenu {
    let items = UIDeferredMenuElement.uncached { [weak self] completion in
      MainActor.assumeIsolated {
        guard let self else { return completion([]) }
        let settings = self.settings
        let keep = UIAction(title: L("Keep Running in Menu Bar"), state: settings.keepRunningInMenuBar ? .on : .off) { [weak self] _ in
          MainActor.assumeIsolated {
            guard let self else { return }
            self.setKeepRunningInMenuBar(!self.settings.keepRunningInMenuBar)
          }
        }
        let hide = UIAction(title: L("Hide Dock Icon When Closed"),
                            attributes: settings.keepRunningInMenuBar ? [] : .disabled,
                            state: settings.keepRunningInMenuBar && settings.hideDockIcon ? .on : .off) { [weak self] _ in
          MainActor.assumeIsolated {
            guard let self else { return }
            self.setHideDockIcon(!self.settings.hideDockIcon)
          }
        }
        let ask = UIAction(title: L("Ask Again Next Time"),
                           attributes: settings.hasAnsweredPrompt ? [] : .disabled) { [weak self] _ in
          MainActor.assumeIsolated { self?.askOnNextClose() }
        }
        completion([keep, hide, ask])
      }
    }
    return UIMenu(title: L("When the Last Window Closes"), identifier: Self.closeBehaviorMenuIdentifier, children: [items])
  }

  // MARK: - Open Recent

  /// Recently played games still in the library, newest first. From the library's last-played
  /// dates (`LastPlayedStore`, stamped at every game boot), less any played before Clear Menu.
  func recentGames() -> [DesktopPresence.RecentGame] {
    let library = DesktopPresence.launchableGames(in: TVLibraryBridge.currentGames().filter { !$0.isDemoItem })
    let clearedAt = UserDefaults.standard.object(forKey: DesktopPresence.openRecentClearedAtKey) as? Date
    return DesktopPresence.recentGames(library: library, lastPlayed: LastPlayedStore.all(), clearedAt: clearedAt)
  }

  /// Empties Open Recent only; the library's Recently Played shelf keeps its dates.
  func clearRecentGames() {
    UserDefaults.standard.set(Date(), forKey: DesktopPresence.openRecentClearedAtKey)
  }

  /// Boots a game through the same path as Top Shelf and quick actions, opening the window first
  /// when there is none.
  func launchRecentGame(gameID: String) {
    if hasMainWindow {
      ICMacAppKitBridge.activateApp()
      GameLaunchRequest.launch(gameID: gameID)
      return
    }
    GameLaunchRequest.launchWhenLibraryAppears(gameID: gameID)
    openMainWindow()
  }

  /// File ▸ Open Recent. Read each time it opens. Like Import Game, it is unavailable while a game
  /// runs: the library that boots the game is not on screen then.
  func openRecentMenu() -> UIMenu {
    let items = UIDeferredMenuElement.uncached { [weak self] completion in
      MainActor.assumeIsolated {
        guard let self else { return completion([]) }
        let games = self.recentGames()
        guard !games.isEmpty else {
          return completion([UIAction(title: L("No Recent Items"), attributes: .disabled) { _ in }])
        }
        let attributes: UIMenuElement.Attributes = TVEmulationBridge.isRunning() ? .disabled : []
        let entries = games.map { game in
          UIAction(title: game.title, attributes: attributes) { [weak self] _ in
            MainActor.assumeIsolated { self?.launchRecentGame(gameID: game.gameID) }
          }
        }
        let clear = UIAction(title: L("Clear Menu")) { [weak self] _ in
          MainActor.assumeIsolated { self?.clearRecentGames() }
        }
        completion([
          UIMenu(title: "", options: .displayInline, children: entries),
          UIMenu(title: "", options: .displayInline, children: [clear]),
        ])
      }
    }
    return UIMenu(title: L("Open Recent"), identifier: Self.openRecentMenuIdentifier, children: [items])
  }

  // MARK: - Menu-bar item

  private func sharingChanged(to shares: Bool) {
    sharingLibrary = shares
    refresh()
  }

  private func iconRows() -> [ICMacMenuEntry] {
    // The identifier is what is stored and what names the image; the title is only shown.
    let styles: [(id: String, title: String)] = [
      ("Original", L("Icon Style · Original")),
      ("Filled", L("Icon Style · Filled")),
      ("Outline", L("Icon Style · Outline")),
      ("Color", L("Icon Style · Color")),
    ]
    let key = "mac.menuIconStyle"
    let stored = UserDefaults.standard.string(forKey: key)
    let selected = styles.first { $0.id == stored }?.id ?? "Original"
    if let icon = UIImage(named: "MenuiCube" + selected)?.pngData() {
      ICMacAppKitBridge.updateStatusIcon(icon, templateImage: selected != "Color")
    }
    return styles.map { style in
      ICMacMenuEntry(title: style.title, checked: style.id == selected) { [weak self] in
        MainActor.assumeIsolated {
          UserDefaults.standard.set(style.id, forKey: key)
          self?.refresh()
        }
      }
    }
  }

  private func refresh() {
    updateBackgroundActivity()
    guard hasMenuBarItem else { return }
    let rows = DesktopPresence.menu(sharingLibrary: sharingLibrary, settings: settings)
    var entries: [ICMacMenuEntry] = rows.map { row in
      switch row {
      case .separator:
        return ICMacMenuEntry.separator()
      case .status(let text):
        return ICMacMenuEntry(title: text, checked: false, handler: nil)
      case .action(let action, let title, let checked, let enabled):
        // A row without a handler is shown disabled.
        guard enabled else { return ICMacMenuEntry(title: title, checked: checked, handler: nil) }
        return ICMacMenuEntry(title: title, checked: checked) { [weak self] in self?.perform(action) }
      }
    }
    entries.insert(contentsOf: [.separator()] + iconRows(), at: min(1, entries.count))
    ICMacAppKitBridge.setStatusMenuEntries(entries)
  }

  private func perform(_ action: DesktopPresence.MenuAction) {
    switch action {
    case .openWindow:
      openMainWindow()
    case .toggleSharing:
      let shares = !sharingLibrary
      Task { await ContinuityManager.shared.setSharesLibrary(shares) }
    case .toggleKeepRunning:
      setKeepRunningInMenuBar(!settings.keepRunningInMenuBar)
    case .toggleHideDockIcon:
      setHideDockIcon(!settings.hideDockIcon)
    case .quit:
      quit()
    }
  }

  /// Holds macOS off App Nap while other devices can ask this Mac for games. The Mac may still sleep.
  private func updateBackgroundActivity() {
    let needed = DesktopPresence.needsBackgroundActivity(sharingLibrary: sharingLibrary)
    if needed, backgroundActivity == nil {
      backgroundActivity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep,
        reason: "Sharing the game library on the local network")
    } else if !needed, let activity = backgroundActivity {
      ProcessInfo.processInfo.endActivity(activity)
      backgroundActivity = nil
    }
  }
}
#endif
