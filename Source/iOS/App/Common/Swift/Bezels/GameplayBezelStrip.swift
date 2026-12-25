// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import GameController
import SkinKitBezelsUI
import SwiftUI

/// The pause menu's TV switcher as iCube shows it: SkinKit's strip along the bottom of the emulation screen,
/// over the paused game, which stays visible so each TV can be seen on it.
///
/// The pause menu is a full-screen cover, so the strip cannot live inside it: the menu's Bezels item closes the cover
/// (the game stays paused on the screen's own claim) and the screen shows this in its place.
struct GameplayBezelStrip: View {
  @ObservedObject var session: GameplayBezelSession
  /// Keep or Cancel: back to the pause menu.
  let onClose: () -> Void
  /// "More…": the full list, in the strip's place.
  let onMore: () -> Void
  @AppStorage(ICubeBezels.screenEffectKey) private var screenEffect = ICubeBezels.ScreenEffect.automatic
  /// How close the player sits to a built-in TV (`ICubeBezels.seat`), for the strip's Seat button.
  @AppStorage(ICubeBezels.seatKey) private var seatRaw = TVBezelSeat.back.rawValue

  private var seat: Binding<TVBezelSeat> {
    Binding(get: { TVBezelSeat(rawValue: seatRaw) ?? .back }, set: { seatRaw = $0.rawValue })
  }

  #if os(iOS)
  @State private var scopeID = UUID()
  @State private var pad = BezelPadInput()

  private static let tick = Timer.publish(every: 1.0 / 60, on: .main, in: .common).autoconnect()

  #endif

  var body: some View {
    VStack(spacing: 0) {
      Spacer(minLength: 0)
      let effect: ICubeBezels.ScreenEffect = session.effectOverrides.contains(.screenEffects) ? .none : screenEffect
      let roomLight = session.supportsRoomLight(for: effect)
      Menu {
        BezelArtworkPreference(gameID: session.bezelGameID, onMatch: onClose)
      } label: {
        Label(L("The Bezel Project"), systemImage: "photo")
          .lineLimit(1)
          .frame(minHeight: 44)
      }
      .padding(.horizontal)
      .background(.regularMaterial, in: Capsule())
      #if os(tvOS)
      BezelSwitcherHost(session: session, commands: nil, showsControllerHints: false, supportsRoomLight: roomLight,
                        seat: seat, onClose: onClose,
                        onMore: onMore)
      #else
      BezelSwitcherHost(session: session,
                        commands: pad.commands.eraseToAnyPublisher(),
                        showsControllerHints: !ControllerManager.shared.controllers.isEmpty, supportsRoomLight: roomLight,
                        seat: seat,
                        onClose: onClose,
                        onMore: onMore)
      #endif
    }
    #if os(iOS)
    .controllerScope(scopeID)
    .onReceive(Self.tick) { _ in pad.poll(isActive: ControllerFocusCoordinator.isActiveScope(scopeID)) }
    #endif
  }
}

#if os(iOS)
/// Polls the pads for a bezel view and publishes what they ask for. A reference type held in `@State`: a tick
/// changes it without invalidating the view.
@MainActor
final class BezelPadInput {
  let commands = PassthroughSubject<BezelNavigationCommand, Never>()
  private var nav = BezelStripPadNav()
  /// The first poll only adopts what is held: the press that opened the view is not a command in it.
  private var hasSynced = false

  func poll(isActive: Bool) {
    let inputs: [BezelStripPadNav.Input] = ControllerManager.shared.controllers.compactMap { controller in
      guard let gamepad = controller.extendedGamepad else { return nil }
      return BezelStripPadNav.Input(
        left: gamepad.dpad.left.isPressed, right: gamepad.dpad.right.isPressed, stickX: gamepad.leftThumbstick.xAxis.value,
        a: gamepad.buttonA.isPressed, b: gamepad.buttonB.isPressed, x: gamepad.buttonX.isPressed, y: gamepad.buttonY.isPressed,
        leftShoulder: gamepad.leftShoulder.isPressed, rightShoulder: gamepad.rightShoulder.isPressed)
    }
    guard !inputs.isEmpty else { return }
    let input = BezelStripPadNav.Input.merged(inputs)
    let now = CACurrentMediaTime()
    guard isActive, hasSynced else {
      nav.resync(input, at: now)
      hasSynced = true
      return
    }
    nav.update(input, at: now).forEach(commands.send)
  }
}

#endif

/// The full list of TVs, opened from the strip's "More…": the choice for every game, the player's own bezels,
/// import, and The Bezel Project for the running game's system.
struct GameplayBezelLibrarySheet: View {
  let game: ExternalDisplayGameContext?
  let onMatch: () -> Void
  let onDone: () -> Void

  var body: some View {
    NavigationStack {
      BezelLibrarySettings(game: game, onMatch: onMatch)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) { Button(L("Done"), action: onDone) }
        }
    }
  }
}

struct BezelLibrarySettings: View {
  var game: ExternalDisplayGameContext?
  var onMatch: () -> Void = {}

  @AppStorage(RoomLightPreset.fullSizeKey) private var fullSizeLight = false
  @BezelSetting(\.lightsRoom) private var roomLightPreference
  @BezelSetting(\.chosenBezel) private var chosenBezel
  @AppStorage(ICubeBezels.screenEffectKey) private var screenEffect = ICubeBezels.ScreenEffect.automatic
  /// How close the player sits to a built-in TV (`ICubeBezels.seat`).
  @AppStorage(ICubeBezels.seatKey) private var seat = TVBezelSeat.back.rawValue

  var body: some View {
    TVBezelPickerView(
      // Over a running game the TV picked is the TV that shows: the game's own TV goes, as it does for Keep
      // in the strip.
      selection: Binding(get: { chosenBezel }, set: { choice in
        BezelChoice.chooseForEveryGame(choice ?? ExternalDisplayBezelRules.automaticBezelID, playing: game?.gameID,
                                       systemID: game?.systemID, systemSuitsTV: true)
      }),
      offersSystemAutomatic: true,
      game: game)
      .safeAreaInset(edge: .bottom) {
        VStack {
          Picker(L("Bezel Screen Shader"), selection: $screenEffect) {
            ForEach(ICubeBezels.ScreenEffect.allCases, id: \.self) { effect in
              Text(effect.title).tag(effect)
            }
          }
          .padding(.horizontal)
          seatPicker
        }
        .background(.regularMaterial)
      }
  }

  /// Back, Middle or Front: a closer seat shows less of the room and a larger picture.
  private var seatPicker: some View {
    VStack {
      Toggle(L("Room Light"), isOn: Binding(
        get: { roomLightPreference ?? TVBezelRoomLight.isOn },
        set: { roomLightPreference = $0 }
      ))
      .accessibilityHint(L("Lights the room around a built-in TV with colors from the picture."))
      if roomLightPreference ?? TVBezelRoomLight.isOn {
        Toggle(L("Full-Resolution Room Light"), isOn: $fullSizeLight)
      }
      BezelArtworkPreference(gameID: game?.gameID, showsGlobalPreference: false, onMatch: onMatch)
      HStack(spacing: 12) {
        Text(L("Seat"))
        Picker(L("Seat"), selection: $seat) {
          Text(L("Back")).tag(TVBezelSeat.back.rawValue)
          Text(L("Middle")).tag(TVBezelSeat.middle.rawValue)
          Text(L("Front")).tag(TVBezelSeat.front.rawValue)
        }
        #if os(iOS)
        .pickerStyle(.segmented)
        #endif
      }
    }
    .padding(.horizontal)
    .padding(.vertical, 10)
  }
}

private struct BezelArtworkPreference: View {
  let gameID: String?
  var showsGlobalPreference = true
  let onMatch: () -> Void
  @BezelSetting(\.showsGameArtwork) private var enabled
  @BezelSetting(\.pinnedBezels) private var pins

  var body: some View {
    if showsGlobalPreference {
      Toggle(L("Auto-download matching game artwork"), isOn: $enabled)
      Text(L("Applies to all games without a pinned bezel. Looks for a match from The Bezel Project when a game opens."))
        .icubeText(.detail)
    }
    if let gameID, pins[gameID] != nil {
      Button(L("Remove this game's bezel override and auto-match")) {
        pins.removeValue(forKey: gameID)
        enabled = true
        onMatch()
      }
    }
  }
}
