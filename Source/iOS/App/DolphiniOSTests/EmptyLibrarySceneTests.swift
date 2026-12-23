// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import XCTest

@testable import iCube

@MainActor
final class EmptyLibrarySceneTests: XCTestCase {
  func test_emptyStateIsNotBuiltOnTheNavigationBuildersStack() {
    var evaluations = 0
    let scene = EmptyLibraryScene {
      evaluations += 1
      return Text("Library Empty")
    }

    XCTAssertEqual(evaluations, 0)
    _ = scene.body
    XCTAssertEqual(evaluations, 1)
  }
}
