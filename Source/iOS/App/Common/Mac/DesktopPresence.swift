// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import MacDesktopRules

/// The rules for the Mac app's menu-bar item: what happens when the last window closes, what the
/// menus show and which games Open Recent lists. Free of UIKit and AppKit so the rules are tested
/// on every platform; only the Mac build (`MacDesktopController`) acts on them. The close rules
/// themselves are the shared `CloseBehavior` from the MacDesktopKit package.
enum DesktopPresence {
  /// The keep-running switch the Mac build shipped with. Reused as `CloseBehaviorStore`'s keep-running
  /// key, so a user who already set it keeps their value and is not asked on the first close.
  static let keepRunningDefaultsKey = "mac_keep_running_in_menu_bar"
  /// Prefix for the other close keys (Dock icon, prompt answered).
  static let defaultsKeyPrefix = "icube.mac"
  /// When Open Recent was last cleared. Games played before it are left out of the menu; the
  /// library's own last-played dates are not touched.
  static let openRecentClearedAtKey = "icube.mac.openRecentClearedAt"
  static let openRecentLimit = 10

  static func closeBehaviorStore(defaults: UserDefaults = .standard) -> CloseBehaviorStore {
    CloseBehaviorStore(defaults: defaults, keyPrefix: defaultsKeyPrefix, keepRunningKey: keepRunningDefaultsKey)
  }

  /// A running game has nowhere to draw without its window, so it ends with the app, as it did
  /// before the app could outlive its window. Without a menu-bar item there is no way back to a
  /// windowless app, so that quits too. Otherwise the first close asks, and later closes follow the
  /// answer.
  static func afterLastWindowCloses(settings: CloseBehaviorSettings, gameRunning: Bool, hasMenuBarItem: Bool) -> LastWindowClosedAction {
    CloseBehavior.afterLastWindowClosed(settings: settings, hasMenuBarItem: hasMenuBarItem, isBusy: gameRunning)
  }

  /// macOS slows a windowless app down (App Nap). That only matters while other devices can ask
  /// this one for games.
  static func needsBackgroundActivity(sharingLibrary: Bool) -> Bool {
    sharingLibrary
  }

  // MARK: - Menu-bar item

  enum MenuAction: Equatable {
    case openWindow
    case toggleSharing
    case toggleKeepRunning
    case toggleHideDockIcon
    case quit
  }

  enum MenuRow: Equatable {
    case separator
    /// Text only; cannot be chosen.
    case status(String)
    case action(MenuAction, title: String, checked: Bool, enabled: Bool)
  }

  static func menu(sharingLibrary: Bool, settings: CloseBehaviorSettings) -> [MenuRow] {
    let keepRunning = settings.keepRunningInMenuBar
    return [
      .action(.openWindow, title: L("Open iCube"), checked: false, enabled: true),
      .separator,
      .status(sharingLibrary ? L("Sharing your library on the local network") : L("Library sharing is off")),
      .action(.toggleSharing, title: L("Share Library on Local Network"), checked: sharingLibrary, enabled: true),
      .separator,
      .action(.toggleKeepRunning, title: L("Keep Running When the Window Is Closed"), checked: keepRunning, enabled: true),
      // The Dock choice only applies while the app stays in the menu bar.
      .action(.toggleHideDockIcon, title: L("Hide Dock Icon When Closed"), checked: keepRunning && settings.hideDockIcon,
              enabled: keepRunning),
      .separator,
      .action(.quit, title: L("Quit iCube"), checked: false, enabled: true),
    ]
  }

  // MARK: - Open Recent

  struct RecentGame: Equatable {
    let gameID: String
    let title: String
    let lastPlayed: Date
  }

  /// The library rows Open Recent may list: each game's base game, the one a launch by game ID opens,
  /// so a patched or preset variant that the library lists first does not lend the menu its title.
  static func launchableGames<E: ModdedLibraryEntry>(in entries: [E], isModded: ModdedLibrary.Classifier = ModdedLibrary.defaultClassifier)
    -> [(gameID: String, title: String)] {
    entries.filter { !isModded($0.filePath) }.map { (gameID: $0.gameID, title: $0.title) }
  }

  /// The games for File ▸ Open Recent, newest first: games still in the library that were played
  /// after the menu was last cleared. Variants sharing a game ID are listed once, under the first
  /// title the library gives.
  static func recentGames(library: [(gameID: String, title: String)], lastPlayed: [String: Date], clearedAt: Date?,
                          limit: Int = openRecentLimit) -> [RecentGame] {
    var titles: [String: String] = [:]
    for game in library where !game.gameID.isEmpty && titles[game.gameID] == nil {
      titles[game.gameID] = game.title
    }
    let games = lastPlayed.compactMap { gameID, date -> RecentGame? in
      guard let title = titles[gameID] else { return nil }
      if let clearedAt, date <= clearedAt { return nil }
      return RecentGame(gameID: gameID, title: title, lastPlayed: date)
    }
    let newestFirst = games.sorted { $0.lastPlayed != $1.lastPlayed ? $0.lastPlayed > $1.lastPlayed : $0.gameID < $1.gameID }
    return Array(newestFirst.prefix(max(0, limit)))
  }
}
