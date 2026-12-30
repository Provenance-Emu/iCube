// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube

final class PairedLibraryRouteTests: XCTestCase {
  func testOnlyOneSavedConnectionOpensInAnEmptyLibrary() {
    for id in ["ecs:a", "romm:b"] {
      XCTAssertEqual(PairedLibraryRoute.destination(localIsEmpty: true, current: nil, connected: [id]), id)
      XCTAssertNil(PairedLibraryRoute.destination(localIsEmpty: false, current: nil, connected: [id]))
      XCTAssertNil(PairedLibraryRoute.destination(localIsEmpty: true, current: "other", connected: [id]))
    }
    let both: Set<String> = ["ecs:a", "romm:b"]
    XCTAssertNil(PairedLibraryRoute.destination(localIsEmpty: true, current: nil, connected: both))
  }

  func testSystemSectionsKeepEachGameOnceAndPreserveOrder() {
    let sections = PairedLibraryRoute.sections(["wii1", "gc2", "gc1", "wii2", "other"]) {
      String($0.prefix(while: { $0.isLetter }))
    }
    XCTAssertEqual(sections.map(\.id), ["gc", "other", "wii"])
    XCTAssertEqual(sections.map(\.games), [["gc2", "gc1"], ["other"], ["wii1", "wii2"]])
  }
}
