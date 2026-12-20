// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if targetEnvironment(macCatalyst)
import SwiftUI
import UIKit

/// The desktop's local player uses the same virtual device as the touch controls.
/// Keep the responder inside the picture, below toolbar and menu hit targets.
struct MacPlayInput: UIViewRepresentable {
  let wii: Bool
  let enabled: Bool

  func makeUIView(context: Context) -> PlayView { PlayView() }

  func updateUIView(_ view: PlayView, context: Context) {
    if !enabled || view.wii != wii { view.releaseAll() }
    view.wii = wii
    view.isUserInteractionEnabled = enabled
    if enabled, view.window != nil, !view.isFirstResponder { view.becomeFirstResponder() }
    if !enabled, view.isFirstResponder { view.resignFirstResponder() }
  }

  final class PlayView: UIView {
    var wii = false
    override var canBecomeFirstResponder: Bool { isUserInteractionEnabled }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      NotificationCenter.default.removeObserver(self)
      if window != nil {
        NotificationCenter.default.addObserver(self, selector: #selector(releaseAll), name: UIApplication.willResignActiveNotification, object: nil)
        becomeFirstResponder()
      } else {
        releaseAll()
      }
    }

    private enum Control: Hashable {
      case button(TCButtonType)
      case axis(TCButtonType, Int, Float)

      func send(_ down: Bool, device: Int) {
        switch self {
        case .button(let button):
          TCManagerInterface.setButtonStateFor(button.rawValue, controller: device, state: down)
        case .axis(let stick, let offset, let value):
          TCManagerInterface.setAxisValueFor(stick.rawValue + offset, controller: device, value: down ? value : 0, digital: true)
        }
      }
    }

    private func control(_ key: UIKeyboardHIDUsage) -> Control? {
      let stick: TCButtonType = wii ? .nunchukStick : .gcStickMain
      switch key {
      case .keyboardZ, .keyboardSpacebar: return .button(wii ? .wiiButtonA : .gcButtonA)
      case .keyboardX: return .button(wii ? .wiiButtonB : .gcButtonB)
      case .keyboardReturnOrEnter: return .button(wii ? .wiiButtonPlus : .gcButtonStart)
      case .keyboardC: return .button(wii ? .nunchukButtonC : .gcButtonX)
      case .keyboardV: return .button(wii ? .nunchukButtonZ : .gcButtonY)
      case .keyboardQ: return wii ? .button(.wiiButtonMinus) : .axis(.gcTriggerL, 0, 1)
      case .keyboardE: return wii ? .button(.wiiButtonPlus) : .axis(.gcTriggerR, 0, 1)
      case .keyboard1: return .button(wii ? .wiiButtonOne : .gcButtonZ)
      case .keyboard2 where wii: return .button(.wiiButtonTwo)
      case .keyboardUpArrow: return .button(wii ? .wiiPadUp : .gcButtonUp)
      case .keyboardDownArrow: return .button(wii ? .wiiPadDown : .gcButtonDown)
      case .keyboardLeftArrow: return .button(wii ? .wiiPadLeft : .gcButtonLeft)
      case .keyboardRightArrow: return .button(wii ? .wiiPadRight : .gcButtonRight)
      case .keyboardW: return .axis(stick, 1, -1)
      case .keyboardS: return .axis(stick, 2, 1)
      case .keyboardA: return .axis(stick, 3, -1)
      case .keyboardD: return .axis(stick, 4, 1)
      default: return nil
      }
    }

    // A key and a mouse button can hold the same control. Release only the last hold.
    private var held: [ObjectIdentifier: Control] = [:]
    private var device = 0

    private func press(_ source: AnyObject, _ control: Control) {
      guard TVEmulationBridge.isRunning(), !TVEmulationBridge.isPaused(), !PauseArbiter.shared.isHeld,
            ControllerManager.shared.touchscreenSlot(system: wii ? .wii : .gamecube) != nil else { return }
      let target = ControllerManager.shared.touchscreenControllerId(isWii: wii)
      if target != device { releaseAll() }
      device = target
      held[ObjectIdentifier(source)] = control
      control.send(true, device: device)
    }

    private func release(_ source: AnyObject) {
      if let control = held.removeValue(forKey: ObjectIdentifier(source)), !held.values.contains(control) {
        control.send(false, device: device)
      }
    }

    @objc func releaseAll() {
      for control in held.values { control.send(false, device: device) }
      held.removeAll()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
      for press in presses {
        guard let key = press.key, key.modifierFlags.intersection([.command, .control, .alternate]).isEmpty,
              let mapped = control(key.keyCode) else { continue }
        self.press(press, mapped)
      }
      super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
      presses.forEach(release)
      super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
      presses.forEach(release)
      super.pressesCancelled(presses, with: event)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
      let secondary = event?.buttonMask.contains(.secondary) == true
      let button: TCButtonType = wii ? (secondary ? .wiiButtonB : .wiiButtonA) : (secondary ? .gcButtonB : .gcButtonA)
      for touch in touches { press(touch, .button(button)) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { touches.forEach(release) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { touches.forEach(release) }
  }
}
#endif
