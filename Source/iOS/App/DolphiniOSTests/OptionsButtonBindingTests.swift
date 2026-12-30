// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

final class OptionsButtonBindingTests: XCTestCase {
  private let pad = "MFi/0/DualShock 4"
  private let other = "MFi/1/DualShock 4"

  private func binds(_ expressions: [String], inputName: String = OptionsButtonBinding.inputName) -> Bool {
    OptionsButtonBinding(device: pad, control: inputName).binds(expressions, defaultDevice: pad)
  }

  func test_bareAndQualifiedOptions_areBound() {
    XCTAssertTrue(binds(["`Button A`", "`Options`"]))
    XCTAssertTrue(binds(["`MFi/0/DualShock 4:Options`"]))
    XCTAssertTrue(binds(["`R Stick` | `Options`"]))
  }

  func testTouchpadClickBindingDoesNotMatchTheAxesOrShare() {
    XCTAssertTrue(binds(["Touchpad"], inputName: "Touchpad"))
    XCTAssertTrue(binds(["`Button A` | !Touchpad"], inputName: "Touchpad"))
    XCTAssertFalse(binds(["Touchpad_X", "MyTouchpad", "$Touchpad", "'Touchpad'"], inputName: "Touchpad"))
    XCTAssertTrue(binds(["`Touchpad`"], inputName: "Touchpad"))
    XCTAssertTrue(binds(["`MFi/0/DualShock 4:Touchpad`"], inputName: "Touchpad"))
    XCTAssertFalse(binds(["`Touchpad X+`", "`Options`"], inputName: "Touchpad"))
  }

  func test_otherInputs_areNotBound() {
    XCTAssertFalse(binds([]))
    XCTAssertFalse(binds(["`Menu`", "`R Stick`", RemapExpression.unboundDisplay, ""]))
    XCTAssertTrue(binds(["Options"]))
    XCTAssertFalse(binds(["MoreOptions", "`More Options`"]))
  }

  func testQualifiedControlsBelongToTheNamedPadEvenOnAnotherPort() {
    for input in ["Options", "Touchpad"] {
      let binding = OptionsButtonBinding(device: pad, control: input)
      let explicit = "`\(pad):\(input)`"
      XCTAssertTrue(binding.binds([explicit], defaultDevice: other))
      XCTAssertTrue(binding.binds([explicit], defaultDevice: ""))
      XCTAssertFalse(binding.binds(["`\(other):\(input)`"], defaultDevice: pad))
      XCTAssertFalse(binding.binds([input, "`\(input)`"], defaultDevice: other))
      XCTAssertTrue(binding.binds(["`\(other):\(input)` | \(input)"], defaultDevice: pad))
    }
  }

  func testQualifiedControlMatchesTheWholeDeviceAndButton() {
    let binding = OptionsButtonBinding(device: pad, control: "Touchpad")
    XCTAssertFalse(binding.binds(["`\(pad):Touchpad X+`", "`\(pad):Options`"], defaultDevice: pad))
    XCTAssertFalse(binding.binds(["`Other/\(pad):Touchpad`"], defaultDevice: pad))
    XCTAssertFalse(binding.binds(["`\(other):Touchpad` | $Touchpad | 'Touchpad'"], defaultDevice: pad))
  }

  func testCommentsAndLiteralsDoNotClaimPauseEvenOnAnotherPort() {
    for input in ["Touchpad", "Options"] {
      let binding = OptionsButtonBinding(device: pad, control: input)
      let explicit = "`\(pad):\(input)`"
      let inactive = ["/* \(input) */ `A`", "`A` /* \(explicit) */", "'\(explicit)'", "/* \(explicit)"]
      XCTAssertFalse(binding.binds(inactive, defaultDevice: pad))
      XCTAssertFalse(binding.binds(inactive, defaultDevice: other))
      XCTAssertTrue(binding.binds(["/* ' ` */ \(explicit)"], defaultDevice: other))
      XCTAssertTrue(binding.binds(["'\(explicit)' | /* ` */ \(input)"], defaultDevice: pad))
    }
  }
}
