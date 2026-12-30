// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import GameController
import GamepadKit
import SwiftUI
import UIKit

/// The local keyboard player uses the same virtual device as the touch controls.
/// Keep the responder inside the picture, below toolbar and menu hit targets.
struct MacPlayInput: UIViewRepresentable {
  /// EmuEventVC owns first responder, including after a menu is dismissed.
  /// Its key events and the picture's clicks share one set of held controls.
  @MainActor @Observable final class Route {
    @ObservationIgnored weak var picture: PlayView?
    @ObservationIgnored weak var events: Events?
  }

  final class Events: EmuEventVC {
    var route: Route? {
      didSet { route?.events = self }
    }

    #if !targetEnvironment(macCatalyst)
    // A page sheet can take keyboard focus without another viewDidAppear.
    // Wait for UIKit to finish dismissing it before returning keys to gameplay.
    func restoreGameplayFocus() {
      DispatchQueue.main.async { [weak self] in
        guard let self, self.route?.picture?.gameplayEnabled == true else { return }
        if let coordinator = self.transitionCoordinator,
           coordinator.animate(alongsideTransition: nil, completion: { [weak self] _ in
             self?.focusIfPlaying()
           }) { return }
        self.focusIfPlaying()
      }
    }

    private func focusIfPlaying() {
      guard route?.picture?.gameplayEnabled == true, viewIfLoaded?.window?.isKeyWindow == true,
            presentedViewController == nil, !isFirstResponder else { return }
      becomeFirstResponder()
    }
    #endif

    private var acceptsGameplayKeys: Bool {
      #if targetEnvironment(macCatalyst)
      true
      #else
      // Text controls receive their own keystrokes even when UIKit bubbles
      // unhandled presses to this controller.
      isFirstResponder && presentedViewController == nil
      #endif
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
      // A text field or a settings sheet owns its own responder chain.
      guard acceptsGameplayKeys else {
        super.pressesBegan(presses, with: event)
        return
      }
      let remaining = route?.picture?.keysDown(presses) ?? presses
      if !remaining.isEmpty { super.pressesBegan(remaining, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
      let remaining = route?.picture?.keysUp(presses) ?? presses
      if !remaining.isEmpty { super.pressesEnded(remaining, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
      let remaining = route?.picture?.keysUp(presses) ?? presses
      if !remaining.isEmpty { super.pressesCancelled(remaining, with: event) }
    }
  }

  let route: Route
  let wii: Bool
  let enabled: Bool

  func makeUIView(context: Context) -> PlayView { PlayView() }

  func updateUIView(_ view: PlayView, context: Context) {
    route.picture = view
    if !enabled || view.wii != wii { view.releaseAll() }
    view.wii = wii
    #if !targetEnvironment(macCatalyst)
    if enabled && !view.gameplayEnabled { route.events?.restoreGameplayFocus() }
    #endif
    view.gameplayEnabled = enabled
    view.isUserInteractionEnabled = enabled && PointerMode.usesMouse
  }

  final class PlayView: UIView {
    var wii = false
    var gameplayEnabled = false

    override func didMoveToWindow() {
      super.didMoveToWindow()
      NotificationCenter.default.removeObserver(self)
      if let window {
        NotificationCenter.default.addObserver(self, selector: #selector(releaseAll),
                                               name: UIWindow.didResignKeyNotification, object: window)
        for name in [UIApplication.willResignActiveNotification, .GCKeyboardDidDisconnect,
                     ControllerManager.assignmentsChanged, UITextField.textDidBeginEditingNotification,
                     UITextView.textDidBeginEditingNotification] {
          NotificationCenter.default.addObserver(self, selector: #selector(releaseAll), name: name, object: nil)
        }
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
      guard let action = DesktopKeyboardLayout(wii: wii).action(for: GCKeyCode(rawValue: key.rawValue)) else { return nil }
      switch action {
      case .buttonA: return .button(wii ? .wiiButtonA : .gcButtonA)
      case .buttonB: return .button(wii ? .wiiButtonB : .gcButtonB)
      case .start: return .button(wii ? .wiiButtonPlus : .gcButtonStart)
      case .buttonX: return .button(wii ? .wiiButtonOne : .gcButtonX)
      case .buttonY: return .button(wii ? .wiiButtonTwo : .gcButtonY)
      case .l2: return wii ? .button(.nunchukButtonC) : .axis(.gcTriggerL, 0, 1)
      case .r2: return wii ? .button(.nunchukButtonZ) : .axis(.gcTriggerR, 0, 1)
      case .r1: return .button(wii ? .wiiButtonMinus : .gcButtonZ)
      case .dpadUp: return .button(wii ? .wiiPadUp : .gcButtonUp)
      case .dpadDown: return .button(wii ? .wiiPadDown : .gcButtonDown)
      case .dpadLeft: return .button(wii ? .wiiPadLeft : .gcButtonLeft)
      case .dpadRight: return .button(wii ? .wiiPadRight : .gcButtonRight)
      case .leftStickUp: return .axis(stick, 1, -1)
      case .leftStickDown: return .axis(stick, 2, 1)
      case .leftStickLeft: return .axis(stick, 3, -1)
      case .leftStickRight: return .axis(stick, 4, 1)
      case .rightStickUp: return .axis(.gcStickC, 1, -1)
      case .rightStickDown: return .axis(.gcStickC, 2, 1)
      case .rightStickLeft: return .axis(.gcStickC, 3, -1)
      case .rightStickRight: return .axis(.gcStickC, 4, 1)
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

    static func isGameplayKey(_ modifiers: UIKeyModifierFlags) -> Bool {
      modifiers.isDisjoint(with: [.command, .control, .alternate])
    }

    // UIKit immediately cancels a press that falls through the responder chain.
    // Return only unhandled keys so mapped buttons stay down until key-up.
    func keysDown(_ presses: Set<UIPress>) -> Set<UIPress> {
      guard gameplayEnabled, window != nil else { return presses }
      var remaining = presses
      for press in presses {
        guard let key = press.key, Self.isGameplayKey(key.modifierFlags),
              let mapped = control(key.keyCode) else { continue }
        self.press(press, mapped)
        if held[ObjectIdentifier(press)] != nil { remaining.remove(press) }
      }
      return remaining
    }

    func keysUp(_ presses: Set<UIPress>) -> Set<UIPress> {
      var remaining = presses
      for press in presses where held[ObjectIdentifier(press)] != nil {
        release(press)
        remaining.remove(press)
      }
      return remaining
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
      guard event?.buttonMask.contains(.secondary) != true else { return }
      for touch in touches { press(touch, .button(wii ? .wiiButtonA : .gcButtonA)) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { touches.forEach(release) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { touches.forEach(release) }
  }
}
#endif
