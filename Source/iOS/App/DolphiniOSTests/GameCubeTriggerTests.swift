// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube
#if os(iOS)
import SkinKit2Core
#endif

final class GameCubeTriggerTests: XCTestCase {
  func testDeadZoneAndClickUseDolphinScale() {
    let config = GameCubeTriggers(threshold: 80, deadZone: 20)
    XCTAssertEqual(config.click, 0.84, accuracy: 0.00001)
    XCTAssertEqual(config.soft(50), 0.60, accuracy: 0.00001)
    for threshold in 1 ... 100 {
      let tuning = GameCubeTriggers(threshold: Double(threshold), deadZone: 25)
      XCTAssertLessThan(tuning.soft(95), tuning.click)
      XCTAssertGreaterThan(tuning.soft(10), 0.25)
    }
  }

  func testDetentEndsAtCalibratedClick() throws {
    let config = GameCubeTriggers(threshold: 80, deadZone: 20)
    XCTAssertNil(config.detent(resistance: 0))
    let effect = try XCTUnwrap(config.detent(resistance: 60))
    XCTAssertEqual(effect.end, 0.84, accuracy: 0.00001)
    XCTAssertEqual(effect.start, 0.68, accuracy: 0.00001)
    XCTAssertEqual(effect.strength, 0.6, accuracy: 0.00001)
    XCTAssertEqual(GameCubeTriggers(threshold: 1).detent(resistance: 70)?.start, 0)
  }

  func testSlideAndSplit() {
    let config = GameCubeTriggers()
    func value(_ mode: TriggerTouchMode, _ position: Double, _ drag: Double) -> Double {
      config.travel(mode: mode, softPercent: 55, zone: 60, position: position, inwardDrag: drag)
    }
    XCTAssertEqual(value(.normal, 0, 0), 1)
    XCTAssertEqual(value(.slide, 1, 0), 0.55)
    XCTAssertGreaterThan(value(.slide, 1, 0.3), 0.55)
    XCTAssertLessThan(value(.slide, 0, 0.59), config.click)
    XCTAssertEqual(value(.slide, 0, 0.6), 1)
    XCTAssertEqual(value(.slide, 1, -1), 0.55)
    XCTAssertEqual(value(.split, 0.59, 1), 0.55)
    XCTAssertEqual(value(.split, 0.60, 0), 1)
  }

  func testSlideReservesFullTravelForSharedShoulderClick() {
    let config = GameCubeTriggers(threshold: 90, deadZone: 25)
    func sample(_ drag: Double) -> Float {
      Float(config.travel(mode: .slide, softPercent: 55, zone: 50, position: 0, inwardDrag: drag))
    }
    XCTAssertGreaterThan(sample(0.4), 0.7)
    XCTAssertLessThan(sample(0.4), Float(config.click))
    XCTAssertEqual(sample(0.5), 1)
  }

  func testRepairOnlyFillsMissingClicks() {
    let rows = ["—", "`R Shoulder`", "`L Trigger`", "`R Trigger`"].enumerated().map {
      RemapControlRow(owner: .gcPad, groupId: 4, index: $0.offset, name: "", expression: $0.element)
    }
    let repairs = PlayerScreenModelBuilder.triggerRepairs(rows)
    XCTAssertEqual(repairs.count, 1)
    XCTAssertEqual(repairs.first?.0.index, 0)
    XCTAssertEqual(repairs.first?.1, "`L Trigger`")
  }

  #if os(iOS)
  func testTwoFingerClickReleasesToHalfThenCancels() {
    let first = NSObject()
    let second = NSObject()
    var contacts = TriggerContacts()
    func sample(_ phase: TouchOverlaySurface.Phase, _ owner: NSObject, x: CGFloat) -> Double {
      let touch = TouchOverlaySurface.Touch(id: ObjectIdentifier(owner), location: CGPoint(x: x, y: 10),
                                            force: 0, maximumPossibleForce: 0)
      return contacts.apply(phase, touches: [touch], size: CGSize(width: 100, height: 50),
                            mode: .split, calibration: GameCubeTriggers(), soft: 55, zone: 50)
    }
    XCTAssertEqual(sample(.began, first, x: 20), 0.55)
    XCTAssertEqual(sample(.began, second, x: 80), 1)
    XCTAssertEqual(sample(.ended, second, x: 80), 0.55)
    XCTAssertEqual(sample(.cancelled, first, x: 20), 0)
    XCTAssertEqual(sample(.moved, first, x: 80), 0)
  }

  @MainActor
  func testDefaultLayoutFindsBothTriggers() throws {
    let source = try DefaultSkin2Pad.document(for: .gameCube)
    for size in [CGSize(width: 390, height: 844), CGSize(width: 844, height: 390)] {
      let environment = DefaultSkin2Pad.environment(canvas: size, safeArea: .zero, flags: [])
      let doc = DefaultSkin2Pad.documentForCanvas(source, for: .gameCube, environment: environment)
      let targets = GameCubeTriggerTarget.targets(in: Skin2Resolver.resolve(doc, in: environment))
      XCTAssertEqual(targets.map(\.axis).sorted(), [20, 21])
      XCTAssertTrue(targets.allSatisfy { !$0.frame.isEmpty })
      let canvas = GameCubeTriggerTarget.canvasWithoutTriggers(doc)
      let remaining = Skin2Resolver.resolve(canvas, in: environment)
      XCTAssertTrue(GameCubeTriggerTarget.targets(in: remaining).isEmpty)
      let other = Skin2Resolver.resolve(doc, in: environment).controls.filter { $0.node.kind != .trigger }
      XCTAssertEqual(remaining.controls.map(\.pointer), other.map(\.pointer))
      XCTAssertEqual(remaining.controls.map(\.hitFrame), other.map(\.hitFrame))
    }
  }

  func testImportedSkinKeepsComboButtons() {
    let size = CGSize(width: 400, height: 800)
    let items = [["l"], ["r2"], ["r", "a"], ["z"], ["c-up"]].enumerated().map { i, names in
      SkinItem(inputs: .buttons(names), frame: CGRect(x: i * 80, y: 20, width: 70, height: 40),
               extendedEdges: .zero, asset: nil, thumbstick: nil)
    }
    let rep = SkinRepresentation(mappingSize: size, items: items, screens: [], background: nil,
                                 translucent: false, extendedEdges: .zero)
    let layout = SkinLayout.make(rep, canvas: size)
    XCTAssertEqual(SkinOverlayInput(layout: layout, padKind: .gameCube).triggerTargets.map(\.axis), [20, 21])
    XCTAssertTrue(SkinOverlayInput(layout: layout, padKind: .wiiClassic).triggerTargets.isEmpty)
  }
  #endif
}
