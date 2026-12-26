// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import Foundation
import GameController
import GamepadKit

/// Preserve the desktop defaults. Q and E are triggers on GameCube and Minus/Plus on Wii.
struct DesktopKeyboardLayout {
  let base: KeyboardControllerMap
  let actions: [KeyboardControllerAction]
  let wii: Bool

  init(wii: Bool) {
    self.wii = wii
    var bindings: [KeyboardControllerAction: [GCKeyCode]] = [
      .dpadUp: [.upArrow], .dpadDown: [.downArrow], .dpadLeft: [.leftArrow], .dpadRight: [.rightArrow],
      .leftStickUp: [.keyW], .leftStickDown: [.keyS], .leftStickLeft: [.keyA], .leftStickRight: [.keyD],
      .buttonA: [.keyZ, .spacebar], .buttonB: [.keyX],
      .buttonX: wii ? [.one] : [.keyC], .buttonY: wii ? [.two] : [.keyV],
      .l2: wii ? [.keyC] : [.keyQ], .r2: wii ? [.keyV] : [.keyE],
      .r1: wii ? [.keyQ] : [.one], .start: wii ? [.returnOrEnter, .keyE] : [.returnOrEnter],
    ]
    if !wii {
      for action: KeyboardControllerAction in [.rightStickUp, .rightStickDown, .rightStickLeft, .rightStickRight] {
        bindings[action] = []
      }
    }
    actions = KeyboardControllerAction.allCases.filter { bindings[$0] != nil }
    base = KeyboardControllerMap(bindings: bindings, storageKey: wii ? "keyboardControllerBindings.wii" : "keyboardControllerBindings.gamecube")
  }

  func label(_ action: KeyboardControllerAction) -> String {
    switch action {
    case .buttonX: wii ? "1" : "X"
    case .buttonY: wii ? "2" : "Y"
    case .l2: wii ? "Nunchuk C" : "L"
    case .r2: wii ? "Nunchuk Z" : "R"
    case .r1: wii ? "−" : "Z"
    case .start: wii ? "+" : "Start"
    default: action.displayName
    }
  }

  func action(for key: GCKeyCode, defaults: UserDefaults = .standard) -> KeyboardControllerAction? {
    let map = base.stored(in: defaults)
    return actions.first { map.keys(for: $0).contains(key) }
  }
}
#endif
