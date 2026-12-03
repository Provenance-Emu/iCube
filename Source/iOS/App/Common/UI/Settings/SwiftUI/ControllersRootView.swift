// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import PVHelp
import PVWebServer
import QuartzCore
import SwiftUI
import UIKit
#if os(iOS)
import AudioToolbox
import SafariServices
#endif
#if os(iOS)
#endif

// MARK: - Controllers (Settings → Controllers)

/// Settings → Controllers is the Controllers hub, the same screen the pause menu and the top bar
/// open (controller hub spec, Phase 2). The hub's Setup section and the player screens cover
/// the rest of the controller options; "Motion Source (DSU)" (`DSUSettingsView`) is its own row.
/// Opening it writes nothing: unused ports are under "Show All Ports".
struct ControllersRootView: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.settingsPaneBack) private var paneBack

  var body: some View {
    // In the sidebar pane, Back returns to the sidebar rather than closing Settings.
    ControllerHubView(system: .forSettings, onBack: SettingsLeafScreen.backAction(paneBack: paneBack, dismiss: { dismiss() }))
  }
}

#if os(iOS)
/// The on-screen controls editor: `TouchOverlayView` already in an edit mode, on the canvas the game
/// plays the controls on. The overlay is laid out inside the safe area with the real insets, exactly
/// as the game's `TouchPadsContainer` hosts it, so `TouchOverlayCanvas` gives the whole screen in both
/// and a layout lands on the same spot in play; only the backdrop ignores the safe area. The editor
/// used to be pushed under a navigation bar and a segmented picker, and positions stored as fractions
/// of that smaller rectangle moved (and sizes grew) when the game resumed.
///
/// Presented full screen: by the game screen over the running game (Edit Layout… in a game, a
/// long-press on the overlay), and by the Controllers hub outside one.
/// `TouchOverlayView.init(initialEditMode:)` suppresses every group's input while editing, so the
/// placeholder `deviceId: 0` is never written; `irMode: .gyro` because `TouchOverlayIRPadView`'s
/// `mode`/`isEditingFlag` `didSet`s both call `forceReleaseAndCenter()` on mount, and `.gyro` makes
/// both no-ops.
struct TouchOverlayLayoutEditorView: View {
  private let mode: TouchOverlayEditMode
  /// Drawn over the running game, which then also decides the pad. Elsewhere a picker chooses it.
  private let overGame: Bool
  private let onDone: () -> Void
  private enum LayoutChoice: Hashable {
    case pad(TouchOverlayPadKind)
    case triforce

    var padKind: TouchOverlayPadKind {
      if case let .pad(kind) = self { return kind }
      return .gameCube
    }
  }

  @State private var layoutChoice: LayoutChoice

  /// - Parameter mode: `.layout` moves and resizes every group; `.irArea` (Edit IR Area…) only
  ///   reshapes the Wii Remote's IR pad, so it comes with `padKind: .wiiRemote`, the only pad kind
  ///   whose default layout has `wiiIRPad`.
  init(mode: TouchOverlayEditMode = .layout, padKind: TouchOverlayPadKind, overGame: Bool,
       onDone: @escaping () -> Void) {
    self.mode = mode
    self.overGame = overGame
    self.onDone = onDone
    _layoutChoice = State(initialValue: .pad(padKind))
  }

  var body: some View {
    ZStack {
      // Over the game, a light scrim keeps the picture visible behind the controls being placed.
      Color.black.opacity(overGame ? 0.3 : 0.85)
        .ignoresSafeArea()
      TouchOverlayView(padKind: layoutChoice.padKind, deviceId: 0, irMode: TCWiiTouchIRMode.gyro.rawValue,
                       initialEditMode: mode, previewTriforce: overGame ? nil : layoutChoice == .triforce, onDone: onDone,
                       toolbarAccessory: overGame || mode != .layout ? nil : AnyView(padPicker))
        .id(layoutChoice)
    }
    // The game hides the status bar; so does the editor, so both report the same top inset (it is
    // the status bar's height on a screen without a sensor housing) and lay defaults out alike.
    .statusBarHidden()
  }

  private var padPicker: some View {
    Picker(L("Layout"), selection: $layoutChoice) {
      Text(L("GameCube")).tag(LayoutChoice.pad(.gameCube))
      Text(L("Triforce")).tag(LayoutChoice.triforce)
      Text(L("Wii Remote")).tag(LayoutChoice.pad(.wiiRemote))
      Text(L("Wii Remote (Sideways)")).tag(LayoutChoice.pad(.wiiRemoteSideways))
      Text(L("Wii + Classic Controller")).tag(LayoutChoice.pad(.wiiClassic))
    }
    .pickerStyle(.menu)
  }

  /// The pad the last game showed, so the editor opens on it outside a game: `ControllerManager`
  /// keeps the last game's system, and the Wii Remote on the touchscreen gives the variant (Classic
  /// Controller over sideways, as `TouchPadsContainer` picks it).
  static func lastPadKind() -> TouchOverlayPadKind {
    guard ControllerManager.shared.isWiiSystem else { return .gameCube }
    let slot = (ControllerManager.shared.touchscreenSlot(system: .wii) ?? 0) + 1
    return .wii(classicActive: WiimoteSlotOptions.selectedExtension(forWiimote: slot) == 2,
                sideways: WiimoteSlotOptions.isSideways(forWiimote: slot))
  }
}
#endif
