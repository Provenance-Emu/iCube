// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

final class MotionGestureTests: XCTestCase {
  /// The accelerometer halves `MFiController.mm` adds for a pad with motion.
  private static let mfiInputs = ["Button A", "Accel Left", "Accel Right", "Accel Forward", "Accel Back", "Accel Up", "Accel Down"]

  private func row(_ owner: RemapGroupOwner, _ group: Int, _ index: Int, expression: String = "") -> RemapControlRow {
    RemapControlRow(owner: owner, groupId: group, index: index, name: "x", expression: expression)
  }

  private var mfi: MotionGesture.Accelerometer {
    get throws { try XCTUnwrap(MotionGesture.Accelerometer(inputs: Self.mfiInputs)) }
  }

  // MARK: Which rows

  func test_shakeTiltAndSwingRows_ofTheRemoteAndTheNunchuk_haveAGesture() {
    for index in 0 ..< 3 {
      XCTAssertEqual(MotionGesture.gesture(for: row(.wiimote, 2, index)), .shake)
      XCTAssertEqual(MotionGesture.gesture(for: row(.nunchuk, 4, index)), .shake)
    }
    let tilt: [MotionGesture.Direction] = [.forward, .backward, .left, .right]
    for (index, direction) in tilt.enumerated() {
      XCTAssertEqual(MotionGesture.gesture(for: row(.wiimote, 4, index)), .tilt(direction))
      XCTAssertEqual(MotionGesture.gesture(for: row(.nunchuk, 2, index)), .tilt(direction))
    }
    let swing: [MotionGesture.Direction] = [.up, .down, .left, .right, .forward, .backward]
    for (index, direction) in swing.enumerated() {
      XCTAssertEqual(MotionGesture.gesture(for: row(.wiimote, 5, index)), .swing(direction))
      XCTAssertEqual(MotionGesture.gesture(for: row(.nunchuk, 3, index)), .swing(direction))
    }
  }

  /// The pointer, buttons, sticks and the Tilt Modifier (a button) stay capture rows.
  func test_otherRows_haveNone() {
    XCTAssertNil(MotionGesture.gesture(for: row(.wiimote, 3, 0)), "Pointer Up")
    XCTAssertNil(MotionGesture.gesture(for: row(.wiimote, 0, 0)), "A")
    XCTAssertNil(MotionGesture.gesture(for: row(.wiimote, 4, 4)), "Tilt Modifier")
    XCTAssertNil(MotionGesture.gesture(for: row(.nunchuk, 2, 4)), "Nunchuk Tilt Modifier")
    XCTAssertNil(MotionGesture.gesture(for: row(.nunchuk, 1, 0)), "Nunchuk Stick Up")
    XCTAssertNil(MotionGesture.gesture(for: row(.gcPad, 2, 0)), "a GameCube pad has no motion rows")
    XCTAssertNil(MotionGesture.gesture(for: row(.classic, 3, 0)))
  }

  // MARK: The accelerometer

  func test_accelerometer_needsAllSixHalves() {
    XCTAssertNotNil(MotionGesture.Accelerometer(inputs: Self.mfiInputs))
    XCTAssertNil(MotionGesture.Accelerometer(inputs: ["Button A", "L Stick X+"]), "an Xbox pad")
    XCTAssertNil(MotionGesture.Accelerometer(inputs: Self.mfiInputs.filter { $0 != "Accel Up" }))
    XCTAssertNil(MotionGesture.Accelerometer(inputs: []), "no device")
  }

  /// The DSU client spells the sixth half "Accel Backward".
  func test_accelerometer_readsEitherSpellingOfBackward() throws {
    let dsu = try XCTUnwrap(MotionGesture.Accelerometer(
      inputs: ["Accel Left", "Accel Right", "Accel Forward", "Accel Backward", "Accel Up", "Accel Down"]))
    XCTAssertEqual(dsu.input(.backward), "`Accel Backward`")
    XCTAssertEqual(try mfi.input(.backward), "`Accel Back`")
  }

  // MARK: The expressions written

  func test_shake_isAnyHalfPastTheThreshold() throws {
    XCTAssertEqual(
      MotionGesture.shake.expression(try mfi),
      "(`Accel Left` > 17) | (`Accel Right` > 17) | (`Accel Forward` > 17) | (`Accel Back` > 17) | (`Accel Up` > 17) | (`Accel Down` > 17)")
  }

  /// A lean reads on the half opposite to it (the force holding the pad up), scaled so 90° is 1.
  func test_tilt_readsTheOppositeHalf_inG_neverNegative() throws {
    XCTAssertEqual(MotionGesture.tilt(.forward).expression(try mfi), "max(0, `Accel Back` / 9.8)")
    XCTAssertEqual(MotionGesture.tilt(.backward).expression(try mfi), "max(0, `Accel Forward` / 9.8)")
    XCTAssertEqual(MotionGesture.tilt(.left).expression(try mfi), "max(0, `Accel Right` / 9.8)")
    XCTAssertEqual(MotionGesture.tilt(.right).expression(try mfi), "max(0, `Accel Left` / 9.8)")
  }

  func test_swing_isItsOwnHalfPastTheThreshold() throws {
    XCTAssertEqual(MotionGesture.swing(.up).expression(try mfi), "`Accel Up` > 15")
    XCTAssertEqual(MotionGesture.swing(.backward).expression(try mfi), "`Accel Back` > 15")
  }

  /// The parser's literals are digits with at most one decimal point (ExpressionParser.cpp).
  func test_thresholds_areLiteralsTheParserReads() {
    for literal in [MotionGesture.gravityLiteral, String(MotionGesture.shakeThreshold), String(MotionGesture.swingThreshold)] {
      XCTAssertEqual(literal.range(of: #"^\d+(\.\d+)?$"#, options: .regularExpression), literal.startIndex ..< literal.endIndex, literal)
    }
    // A pad at rest reads one g on one half: neither gesture may fire from gravity alone.
    XCTAssertGreaterThan(Double(MotionGesture.swingThreshold), 9.81)
    XCTAssertGreaterThan(MotionGesture.shakeThreshold, MotionGesture.swingThreshold)
  }

  /// The live parser accepts every expression the picker can write.
  @MainActor
  func test_everyGestureExpression_parses() throws {
    let io = LivePlayerScreenIO()
    let directions: [MotionGesture.Direction] = [.up, .down, .left, .right, .forward, .backward]
    let gestures = [MotionGesture.shake] + directions.map(MotionGesture.swing)
      + [.forward, .backward, .left, .right].map(MotionGesture.tilt)
    for gesture in gestures {
      let expression = gesture.expression(try mfi)
      XCTAssertEqual(io.check(expression).status, .valid, expression)
    }
  }

  // MARK: The picker's choices

  func test_selected_followsTheRowsExpression() throws {
    let accelerometer = try mfi
    let shake = MotionGesture.shake.expression(accelerometer)
    func selected(_ expression: String, armed: Bool = false, accelerometer: MotionGesture.Accelerometer? = accelerometer) -> MotionRowChoice {
      MotionRowChoice.selected(
        row: row(.wiimote, 2, 0, expression: expression), gesture: .shake, accelerometer: accelerometer, isArmed: armed)
    }
    XCTAssertEqual(selected(RemapExpression.unboundDisplay), .unbound)
    XCTAssertEqual(selected(""), .unbound)
    XCTAssertEqual(selected(shake), .gesture)
    XCTAssertEqual(selected("`R Shoulder`"), .current)
    XCTAssertEqual(selected(shake, armed: true), .button, "an armed capture shows Press a button…")
    XCTAssertEqual(selected(shake, accelerometer: nil), .current, "a gesture left by a pad that is gone")
  }

  func test_options_dropTheGestureWithoutAnAccelerometer_andListCurrentOnlyWhenHeld() {
    XCTAssertEqual(MotionRowChoice.options(selected: .unbound, hasAccelerometer: true), [.gesture, .button, .unbound])
    XCTAssertEqual(MotionRowChoice.options(selected: .current, hasAccelerometer: true), [.gesture, .button, .current, .unbound])
    XCTAssertEqual(MotionRowChoice.options(selected: .unbound, hasAccelerometer: false), [.button, .unbound])
    XCTAssertEqual(MotionRowChoice.options(selected: .current, hasAccelerometer: false), [.button, .current, .unbound])
    XCTAssertEqual(
      MotionRowChoice.options(selected: .button, hasAccelerometer: true, held: .current), [.gesture, .button, .current, .unbound],
      "an armed capture keeps the binding it would replace on offer")
    XCTAssertEqual(MotionRowChoice.options(selected: .button, hasAccelerometer: true, held: .gesture), [.gesture, .button, .unbound])
  }
}
