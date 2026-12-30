// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

final class OptionsButtonBindingTests: XCTestCase {
  func test_bareAndQualifiedOptions_areBound() {
    XCTAssertTrue(OptionsButtonBinding.binds(["`Button A`", "`Options`"]))
    XCTAssertTrue(OptionsButtonBinding.binds(["`MFi/0/Xbox Wireless Controller:Options`"]))
    XCTAssertTrue(OptionsButtonBinding.binds(["`R Stick` | `Options`"]))
  }

  func testTouchpadClickBindingDoesNotMatchTheAxesOrShare() {
    XCTAssertTrue(OptionsButtonBinding.binds(["Touchpad"], inputName: "Touchpad"))
    XCTAssertTrue(OptionsButtonBinding.binds(["`Button A` | !Touchpad"], inputName: "Touchpad"))
    XCTAssertFalse(OptionsButtonBinding.binds(["Touchpad_X", "MyTouchpad", "$Touchpad", "'Touchpad'"], inputName: "Touchpad"))
    XCTAssertTrue(OptionsButtonBinding.binds(["`Touchpad`"], inputName: "Touchpad"))
    XCTAssertTrue(OptionsButtonBinding.binds(["`MFi/0/DualShock 4:Touchpad`"], inputName: "Touchpad"))
    XCTAssertFalse(OptionsButtonBinding.binds(["`Touchpad X+`", "`Options`"], inputName: "Touchpad"))
  }

  func test_otherInputs_areNotBound() {
    XCTAssertFalse(OptionsButtonBinding.binds([]))
    XCTAssertFalse(OptionsButtonBinding.binds(["`Menu`", "`R Stick`", RemapExpression.unboundDisplay, ""]))
    XCTAssertTrue(OptionsButtonBinding.binds(["Options"]))
    XCTAssertFalse(OptionsButtonBinding.binds(["MoreOptions", "`More Options`"]))
  }
}
