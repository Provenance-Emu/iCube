// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if targetEnvironment(macCatalyst)
import UIKit

/// Mac only. The menu bar's Game menu (Game Menu, Pause or Resume, Reset System) and the File menu's in-game
/// items (Quick Save, Quick Load, Take Screenshot, Exit Game), laid out like Provenance's.
///
/// The items are responder-chain actions that `AppDelegate`, the chain's last link, answers. They are enabled
/// only while a game runs and no pause menu, quick menu or TV strip is up, so with no game they show greyed out
/// and their shortcuts fall through. The game screen is SwiftUI, so an item posts a `Command` and
/// `EmulationScreen` runs it with the same code as its top bar, pause menu and controller Menu button.
enum MacGameMenu {
  enum Command: String {
    /// The pause menu, as the controller's Menu button opens it.
    case showGameMenu
    case settings
    case togglePause
    /// Opens the pause menu on its Reset System confirmation.
    case reset
    case quickSave
    case quickLoad
    case screenshot
    /// Opens the pause menu on its exit confirmation (or exits, when Confirm on Stop is off).
    case exitGame
  }

  static let commandNotification = Notification.Name("ICubeMacGameMenuCommand")
  private static let commandKey = "command"

  static let gameMenuIdentifier = UIMenu.Identifier("com.joemattiello.icube.menu.game")
  static let fileGameMenuIdentifier = UIMenu.Identifier("com.joemattiello.icube.menu.fileGame")

  static func post(_ command: Command) {
    NotificationCenter.default.post(name: commandNotification, object: nil, userInfo: [commandKey: command.rawValue])
  }

  static func command(in note: Notification) -> Command? {
    (note.userInfo?[commandKey] as? String).flatMap(Command.init(rawValue:))
  }

  @MainActor static var settingsBlockedByGame = false
  @MainActor static var settingsBlockedByPause = false
  /// Mirrors `EmulationScreen.postOverlayVisibility()`: true while the game sits under one of its own menus.
  @MainActor private static var overlayShown = false
  @MainActor private static var observers: [NSObjectProtocol] = []

  @MainActor static func start() {
    guard observers.isEmpty else { return }
    let center = NotificationCenter.default
    for (name, shown) in [("DOLPauseOverlayShown", true), ("DOLPauseOverlayHidden", false)] {
      observers.append(center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { overlayShown = shown }
      })
    }
    observers.append(center.addObserver(forName: .DOLEmulationDidEnd, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated {
        overlayShown = false
        settingsBlockedByGame = false
        settingsBlockedByPause = false
      }
    })
  }

  /// A running game with nothing of its own over it.
  @MainActor static var isPlaying: Bool {
    TVEmulationBridge.isRunning() && !overlayShown
  }

  /// The Game menu, after View (or File when there is no View menu), and the in-game File items.
  @MainActor static func build(with builder: UIMenuBuilder) {
    let saves = UIMenu(title: "", identifier: fileGameMenuIdentifier, options: .displayInline, children: [
      UIKeyCommand(title: L("Quick Save"), action: #selector(AppDelegate.macGameQuickSave(_:)), input: "s", modifierFlags: .command),
      UIKeyCommand(title: L("Quick Load"), action: #selector(AppDelegate.macGameQuickLoad(_:)), input: "l", modifierFlags: .command),
      UIKeyCommand(title: L("Take Screenshot"), action: #selector(AppDelegate.macGameScreenshot(_:)), input: "s", modifierFlags: [.command, .shift]),
      // ⌥⌘W, not ⇧⌘Q: macOS keeps ⇧⌘Q for Log Out.
      UIKeyCommand(title: L("Exit Game"), action: #selector(AppDelegate.macGameExit(_:)), input: "w", modifierFlags: [.command, .alternate]),
    ])
    builder.insertChild(saves, atEndOfMenu: .file)

    let game = UIMenu(title: L("Game"), identifier: gameMenuIdentifier, children: [
      // Not ⌘M, which is Minimize.
      UIKeyCommand(title: L("Game Menu"), action: #selector(AppDelegate.macGameShowMenu(_:)), input: "m", modifierFlags: [.command, .shift]),
      // Retitled Pause or Resume by `validate(_:)`.
      UIKeyCommand(title: L("Pause"), action: #selector(AppDelegate.macGameTogglePause(_:)), input: "p", modifierFlags: .command),
      UIKeyCommand(title: L("Reset System"), action: #selector(AppDelegate.macGameReset(_:)), input: "r", modifierFlags: .command),
    ])
    if builder.menu(for: .view) != nil {
      builder.insertSibling(game, afterMenu: .view)
    } else {
      builder.insertSibling(game, afterMenu: .file)
    }
  }

  @MainActor private static let actions: Set<Selector> = [
    #selector(AppDelegate.macGameShowMenu(_:)), #selector(AppDelegate.macGameTogglePause(_:)),
    #selector(AppDelegate.macGameReset(_:)), #selector(AppDelegate.macGameQuickSave(_:)),
    #selector(AppDelegate.macGameQuickLoad(_:)), #selector(AppDelegate.macGameScreenshot(_:)),
    #selector(AppDelegate.macGameExit(_:)),
  ]

  /// Nil for actions that are not the Game menu's.
  @MainActor static func canPerform(_ action: Selector) -> Bool? {
    actions.contains(action) ? isPlaying : nil
  }

  @MainActor static func validate(_ command: UICommand) {
    if command.action == #selector(AppDelegate.macGameTogglePause(_:)) {
      command.title = TVEmulationBridge.isRunning() && TVEmulationBridge.isPaused() ? L("Resume") : L("Pause")
    }
  }
}

extension AppDelegate {
  @objc func macGameShowMenu(_ sender: Any?) { MacGameMenu.post(.showGameMenu) }
  @objc func macGameTogglePause(_ sender: Any?) { MacGameMenu.post(.togglePause) }
  @objc func macGameReset(_ sender: Any?) { MacGameMenu.post(.reset) }
  @objc func macGameQuickSave(_ sender: Any?) { MacGameMenu.post(.quickSave) }
  @objc func macGameQuickLoad(_ sender: Any?) { MacGameMenu.post(.quickLoad) }
  @objc func macGameScreenshot(_ sender: Any?) { MacGameMenu.post(.screenshot) }
  @objc func macGameExit(_ sender: Any?) { MacGameMenu.post(.exitGame) }
}
#endif
