#if os(iOS)
import GameController
import GamepadKit
import UIKit
import XCTest
@testable import iCube

final class DesktopKeyboardLayoutTests: XCTestCase {
  @MainActor
  func testKeyboardShortcutsStayWithUIKit() {
    XCTAssertTrue(MacPlayInput.PlayView.isGameplayKey([]))
    XCTAssertTrue(MacPlayInput.PlayView.isGameplayKey(.shift))
    for modifier in [UIKeyModifierFlags.command, .alternate, .control] {
      XCTAssertFalse(MacPlayInput.PlayView.isGameplayKey([modifier, .shift]))
    }
  }

  func testExistingDesktopBindings() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    for wii in [false, true] {
      let layout = DesktopKeyboardLayout(wii: wii)
      let expected: [GCKeyCode: KeyboardControllerAction] = [
        .keyZ: .buttonA, .spacebar: .buttonA, .keyX: .buttonB, .returnOrEnter: .start,
        .keyC: wii ? .l2 : .buttonX, .keyV: wii ? .r2 : .buttonY,
        .keyQ: wii ? .r1 : .l2, .keyE: wii ? .start : .r2, .one: wii ? .buttonX : .r1,
        .upArrow: .dpadUp, .downArrow: .dpadDown, .leftArrow: .dpadLeft, .rightArrow: .dpadRight,
        .keyW: .leftStickUp, .keyS: .leftStickDown, .keyA: .leftStickLeft, .keyD: .leftStickRight,
      ]
      for (key, action) in expected {
        XCTAssertEqual(layout.action(for: key, defaults: defaults), action)
      }
      XCTAssertEqual(layout.action(for: .two, defaults: defaults), wii ? .buttonY : nil)
      XCTAssertEqual(layout.actions.contains(.rightStickUp), !wii)
    }
  }

  func testReassignPersistAndResetWithoutChangingWii() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let gc = DesktopKeyboardLayout(wii: false)
    var map = gc.base
    map.assign([.keyZ], to: .rightStickLeft)
    defaults.set(map.overrides(relativeTo: gc.base), forKey: gc.base.storageKey)
    XCTAssertEqual(DesktopKeyboardLayout(wii: false).action(for: .keyZ, defaults: defaults), .rightStickLeft)
    XCTAssertEqual(gc.action(for: .spacebar, defaults: defaults), .buttonA)
    XCTAssertEqual(DesktopKeyboardLayout(wii: true).action(for: .keyZ, defaults: defaults), .buttonA)
    defaults.removeObject(forKey: gc.base.storageKey)
    XCTAssertEqual(gc.action(for: .keyZ, defaults: defaults), .buttonA)
  }
}
#endif
