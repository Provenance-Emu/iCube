// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube

final class BootStallPolicyTests: XCTestCase {
  func test_noFrameBeforeThreshold_isNotStalled() {
    XCTAssertFalse(BootStallPolicy.isStalled(elapsed: BootStallPolicy.threshold - 1, framesPresented: 0))
  }

  func test_noFrameAtThreshold_isStalled() {
    XCTAssertTrue(BootStallPolicy.isStalled(elapsed: BootStallPolicy.threshold, framesPresented: 0))
  }

  func test_anyFrame_isNeverStalled() {
    XCTAssertFalse(BootStallPolicy.isStalled(elapsed: BootStallPolicy.threshold * 10, framesPresented: 1))
  }
}
