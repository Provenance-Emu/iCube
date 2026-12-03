#if os(iOS) && DEBUG
import CoreGraphics
import SkinKit2Core
import XCTest
@testable import iCube

/// SkinKit semantic inputs on the bundled pads: Reset on GameCube and Wii titles, and the Triforce
/// Coin, Service and Test switches (`std.arcadeService`) on the GameCube pad.
@MainActor
final class SkinSemanticInputTests: XCTestCase {
  private let arcadeInputs: Set<String> = ["arcade.coin1", "arcade.service", "arcade.test"]

  func testATriforceTitleOffersTheArcadeSwitchesAndAConsoleTitleOffersReset() {
    XCTAssertEqual(SkinSemanticInput.capabilities(isTriforce: true),
                   ["input.arcade.coin1", "input.arcade.service", "input.arcade.test"])
    XCTAssertEqual(SkinSemanticInput.capabilities(isTriforce: false), ["input.console.reset"])
  }

  func testTheArcadeSwitchesAreTheTouchscreenTriforceButtons() {
    XCTAssertEqual(SkinSemanticInput.action(for: "arcade.coin1", padKind: .gameCube), .button(id: 25))
    XCTAssertEqual(SkinSemanticInput.action(for: "arcade.service", padKind: .gameCube), .button(id: 24))
    XCTAssertEqual(SkinSemanticInput.action(for: "arcade.test", padKind: .gameCube), .button(id: 23))
    XCTAssertEqual(TouchOverlayButtonID.gcTriforceCoin, TCButtonType.gcTriforceCoin.rawValue)
    XCTAssertEqual(TouchOverlayButtonID.gcTriforceService, TCButtonType.gcTriforceService.rawValue)
    XCTAssertEqual(TouchOverlayButtonID.gcTriforceTest, TCButtonType.gcTriforceTest.rawValue)
    for kind in TouchOverlayPadKind.allCases {
      XCTAssertEqual(SkinSemanticInput.action(for: "console.reset", padKind: kind), .reset, "\(kind)")
      if kind != .gameCube {
        XCTAssertNil(SkinSemanticInput.action(for: "arcade.coin1", padKind: kind), "\(kind)")
      }
    }
    XCTAssertNil(SkinSemanticInput.action(for: "a", padKind: .gameCube))
    XCTAssertNil(SkinSemanticInput.action(for: "arcade.coin2", padKind: .gameCube))
  }

  func testArcadeSwitchesAreHeldAndResetFiresOnPressOnly() {
    var buttons: [(Int, Bool)] = []
    var resets = 0
    let input = DefaultSkin2Input(padKind: .gameCube, deviceId: 0,
                                  writeButton: { buttons.append(($0, $1)) }, writeAxis: { _, _ in },
                                  playHaptic: { _ in }, resetSystem: { resets += 1 })
    input.press("arcade.coin1")
    input.release("arcade.coin1")
    input.press("arcade.test")
    input.release("arcade.test")
    XCTAssertEqual(buttons.map(\.0), [25, 25, 23, 23])
    XCTAssertEqual(buttons.map(\.1), [true, false, true, false])

    buttons.removeAll()
    input.press("console.reset")
    input.release("console.reset")
    XCTAssertEqual(resets, 1)
    XCTAssertTrue(buttons.isEmpty)

    // Ordinary pad inputs still reach their TCButtonType ids.
    input.press("a")
    XCTAssertEqual(buttons.map(\.0), [TouchOverlayButtonID.gcA])
  }

  func testPadFlags() {
    XCTAssertEqual(TouchOverlayView.padFlags(microphone: false, triforce: false), [])
    XCTAssertEqual(TouchOverlayView.padFlags(microphone: true, triforce: true), ["microphone", "triforce"])
  }

  /// The GameCube pad's arcade panel: every button provided (at least 44 pt) on each preview device in
  /// both orientations while a Triforce title runs, and no panel at all otherwise.
  func testTheGameCubePadDrawsTheArcadePanelOnlyForTriforce() throws {
    let document = try DefaultSkin2Pad.document(for: .gameCube)
    for device in TouchOverlayPreviewDevice.all {
      for orientation in TouchOverlayOrientation.allCases {
        let size = device.size(orientation)
        let context = "\(device.name) \(orientation)"
        func resolve(triforce: Bool, microphone: Bool = false) -> Skin2Resolution {
          let environment = DefaultSkin2Pad.environment(
            canvas: size, safeArea: device.insets(orientation),
            flags: TouchOverlayView.padFlags(microphone: microphone, triforce: triforce), isPad: device.isPad,
            capabilities: SkinSemanticInput.capabilities(isTriforce: triforce))
          let prepared = DefaultSkin2Pad.documentForCanvas(document, for: .gameCube, environment: environment)
          return Skin2Resolver.resolve(prepared, in: environment)
        }

        let arcade = resolve(triforce: true, microphone: true)
        XCTAssertTrue(arcadeInputs.isSubset(of: arcade.provided.inputs), context)
        let panel = try XCTUnwrap(DefaultSkin2Pad.groups(in: arcade).first { $0.group == .gcArcadeService }, context)
        let bounds = CGRect(origin: .zero, size: size)
        let box = panel.placement.box(in: bounds)
        if orientation == .portrait {
          let safe = device.insets(orientation)
          let pictureBottom = safe.top + (size.width - safe.left - safe.right) * 3 / 4
          XCTAssertGreaterThanOrEqual(box.minY, pictureBottom, context)
        }
        XCTAssertTrue(bounds.contains(box), "\(context): \(box)")
        // Clear of every other control group, the Microphone included.
        for other in DefaultSkin2Pad.groups(in: arcade) where other.group != .gcArcadeService {
          let otherBox = other.placement.box(in: bounds)
          XCTAssertFalse(box.intersects(otherBox), "\(context): overlaps \(other.group) \(otherBox)")
        }

        let console = resolve(triforce: false)
        XCTAssertTrue(console.provided.inputs.isDisjoint(with: arcadeInputs), context)
        XCTAssertNil(console.node(id: "gcArcadeService"), context)
        XCTAssertFalse(DefaultSkin2Pad.groups(in: console).contains { $0.group == .gcArcadeService }, context)
      }
    }
  }
}
#endif
