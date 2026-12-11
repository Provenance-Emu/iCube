// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube

final class OptionsHoldHintTests: XCTestCase {
  private let tap: TimeInterval = 0.1
  private var hold: TimeInterval { PauseGestureTracker.quickMenuHoldDuration }

  func test_firstGameOwnedTapShowsTheHintOncePerLaunch() {
    var hint = OptionsHoldHint()
    XCTAssertEqual(hint.release(held: tap, learned: false), .show)
    XCTAssertEqual(hint.release(held: tap, learned: false), .none)
  }

  func test_aHoldOnItsOwnLearnsNothing() {
    // The hold may still be refused (controller-connect grace) or run on to the exit hold.
    var hint = OptionsHoldHint()
    XCTAssertEqual(hint.release(held: hold, learned: false), .none)
    XCTAssertEqual(hint.release(held: tap, learned: false), .show)
  }

  func test_aHoldThatOpensTheMenuMeansThePlayerKnows() {
    let hint = OptionsHoldHint()
    XCTAssertEqual(hint.menuOpened(learned: false), .learned)
    XCTAssertEqual(hint.menuOpened(learned: true), .none)
  }

  func test_noHintOnceLearned() {
    var hint = OptionsHoldHint()
    XCTAssertEqual(hint.release(held: tap, learned: true), .none)
  }

  func test_aHoldAfterTheHintNeitherRepeatsNorLearnsIt() {
    var hint = OptionsHoldHint()
    XCTAssertEqual(hint.release(held: tap, learned: false), .show)
    XCTAssertEqual(hint.release(held: hold, learned: false), .none)
    XCTAssertEqual(hint.menuOpened(learned: false), .learned)
  }
}
