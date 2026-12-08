// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube

final class DSUTouchAreaTests: XCTestCase {
  private let portrait = CGSize(width: 390, height: 844)
  private let landscape = CGSize(width: 844, height: 390)

  // MARK: Geometry

  func test_defaultSize_isWhatTheScreenShowedBeforeResizing() {
    XCTAssertEqual(DSUTouchAreaGeometry.defaultSize(in: portrait), CGSize(width: 390, height: 180))
    let wide = DSUTouchAreaGeometry.defaultSize(in: landscape)
    XCTAssertEqual(wide.height, 150)
    XCTAssertEqual(wide.width, 150 * 16.0 / 9.0, accuracy: 0.001)
  }

  func test_size_usesTheStoredFractions_andFallsBackToTheDefault() {
    XCTAssertEqual(DSUTouchAreaGeometry.size(stored: nil, in: portrait), DSUTouchAreaGeometry.defaultSize(in: portrait))
    let stored = DSUTouchAreaFraction(width: 0.5, height: 0.25)
    XCTAssertEqual(DSUTouchAreaGeometry.size(stored: stored, in: portrait), CGSize(width: 195, height: 211))
  }

  func test_draggingTheTrailingEdge_growsBothSides_becauseTheAreaIsCentred() {
    let start = CGSize(width: 200, height: 150)
    XCTAssertEqual(DSUTouchAreaGeometry.resized(start, dragging: .trailing, by: 30, in: landscape),
                   CGSize(width: 260, height: 150))
    XCTAssertEqual(DSUTouchAreaGeometry.resized(start, dragging: .trailing, by: -20, in: portrait),
                   CGSize(width: 160, height: 150))
  }

  func test_draggingTheBottomEdge_followsTheFingerInPortrait_andGrowsBothSidesInLandscape() {
    let start = CGSize(width: 300, height: 150)
    XCTAssertEqual(DSUTouchAreaGeometry.resized(start, dragging: .bottom, by: 40, in: portrait),
                   CGSize(width: 300, height: 190))
    XCTAssertEqual(DSUTouchAreaGeometry.resized(start, dragging: .bottom, by: 40, in: landscape),
                   CGSize(width: 300, height: 230))
  }

  func test_resizing_staysBetweenTheSmallestAndTheScreen() {
    let start = CGSize(width: 200, height: 150)
    XCTAssertEqual(DSUTouchAreaGeometry.resized(start, dragging: .trailing, by: -500, in: portrait).width,
                   DSUTouchAreaGeometry.minimumSize.width)
    XCTAssertEqual(DSUTouchAreaGeometry.resized(start, dragging: .trailing, by: 5000, in: portrait).width, 390)
    XCTAssertEqual(DSUTouchAreaGeometry.resized(start, dragging: .bottom, by: -500, in: portrait).height,
                   DSUTouchAreaGeometry.minimumSize.height)
    // Portrait keeps the space above the area.
    XCTAssertEqual(DSUTouchAreaGeometry.resized(start, dragging: .bottom, by: 5000, in: portrait).height,
                   844 - DSUTouchAreaGeometry.portraitTopInset)
    XCTAssertEqual(DSUTouchAreaGeometry.resized(start, dragging: .bottom, by: 5000, in: landscape).height, 390)
  }

  func test_fraction_roundTripsThroughSize() {
    let size = CGSize(width: 260, height: 300)
    let fraction = DSUTouchAreaGeometry.fraction(of: size, in: portrait)
    let back = DSUTouchAreaGeometry.size(stored: fraction, in: portrait)
    XCTAssertEqual(back.width, 260, accuracy: 0.001)
    XCTAssertEqual(back.height, 300, accuracy: 0.001)
  }

  // MARK: Stored sizes

  func test_sizes_areKeptPerLayoutAndOrientation() {
    var sizes = DSUTouchAreaSizes()
    XCTAssertEqual(sizes.storage, "")
    sizes.set(.init(width: 0.5, height: 0.3), layout: "wiiRemote", landscape: false)
    sizes.set(.init(width: 0.4, height: 0.6), layout: "wiiRemote", landscape: true)
    sizes.set(.init(width: 0.9, height: 0.2), layout: "appleVirtual", landscape: false)

    let loaded = DSUTouchAreaSizes(storage: sizes.storage)
    XCTAssertEqual(loaded.size(layout: "wiiRemote", landscape: false), .init(width: 0.5, height: 0.3))
    XCTAssertEqual(loaded.size(layout: "wiiRemote", landscape: true), .init(width: 0.4, height: 0.6))
    XCTAssertEqual(loaded.size(layout: "appleVirtual", landscape: false), .init(width: 0.9, height: 0.2))
    XCTAssertNil(loaded.size(layout: "appleVirtual", landscape: true))
    XCTAssertNil(loaded.size(layout: "gamecube", landscape: false))
  }

  func test_reset_clearsBothOrientationsOfOneLayout() {
    var sizes = DSUTouchAreaSizes()
    sizes.set(.init(width: 0.5, height: 0.3), layout: "wiiRemote", landscape: false)
    sizes.set(.init(width: 0.4, height: 0.6), layout: "wiiRemote", landscape: true)
    sizes.set(.init(width: 0.9, height: 0.2), layout: "appleVirtual", landscape: false)
    XCTAssertTrue(sizes.hasSize(layout: "wiiRemote"))

    sizes.reset(layout: "wiiRemote")
    XCTAssertFalse(sizes.hasSize(layout: "wiiRemote"))
    XCTAssertTrue(sizes.hasSize(layout: "appleVirtual"))

    sizes.reset(layout: "appleVirtual")
    XCTAssertEqual(sizes.storage, "")
  }

  func test_sizes_ignoreStorageTheyCannotRead() {
    XCTAssertEqual(DSUTouchAreaSizes(storage: "not json"), DSUTouchAreaSizes())
    let broken = DSUTouchAreaSizes(storage: #"{"wiiRemote.portrait":[0.5],"wiiRemote.landscape":[0,0.5]}"#)
    XCTAssertNil(broken.size(layout: "wiiRemote", landscape: false))
    XCTAssertNil(broken.size(layout: "wiiRemote", landscape: true))
  }

  // MARK: Pointer only surface

  private let surface = CGSize(width: 400, height: 800)

  func test_follow_putsThePointerUnderTheFinger() {
    var tracker = PointerSurfaceTracker()
    tracker.style = .follow
    XCTAssertEqual(tracker.began(at: CGPoint(x: 200, y: 400), in: surface), .center)
    XCTAssertEqual(tracker.moved(to: CGPoint(x: 300, y: 200), in: surface), .init(x: 0.5, y: -0.5))
    XCTAssertEqual(tracker.moved(to: CGPoint(x: 900, y: -50), in: surface), .init(x: 1, y: -1))
  }

  func test_drag_movesByTheFingersTravel_andStaysThereOnRelease() {
    var tracker = PointerSurfaceTracker()
    tracker.style = .drag
    XCTAssertNil(tracker.began(at: CGPoint(x: 50, y: 50), in: surface))
    XCTAssertEqual(tracker.moved(to: CGPoint(x: 150, y: 50), in: surface), .init(x: 0.5, y: 0))
    // The finger lifts past the last move: that final position is sent and kept.
    XCTAssertEqual(tracker.ended(at: CGPoint(x: 170, y: 50), in: surface), .init(x: 0.6, y: 0))
    XCTAssertEqual(tracker.resting, .init(x: 0.6, y: 0))

    // The next drag starts from where the last one left the pointer.
    XCTAssertNil(tracker.began(at: CGPoint(x: 300, y: 700), in: surface))
    XCTAssertEqual(tracker.moved(to: CGPoint(x: 300, y: 500), in: surface), .init(x: 0.6, y: -0.5))
    XCTAssertEqual(tracker.moved(to: CGPoint(x: 900, y: 500), in: surface), .init(x: 1, y: -0.5))
  }

  func test_gyro_leavesThePointerToTheDevicesMotion() {
    var tracker = PointerSurfaceTracker()
    tracker.style = .gyro
    XCTAssertNil(tracker.began(at: CGPoint(x: 10, y: 10), in: surface))
    XCTAssertNil(tracker.moved(to: CGPoint(x: 90, y: 90), in: surface))
    XCTAssertNil(tracker.ended(at: CGPoint(x: 90, y: 90), in: surface))
    XCTAssertEqual(tracker.resting, .center)
  }

  func test_recenter_putsADraggedPointerBackInTheMiddle() {
    var tracker = PointerSurfaceTracker()
    tracker.style = .drag
    _ = tracker.began(at: .zero, in: surface)
    tracker.ended(at: CGPoint(x: 100, y: 100), in: surface)
    XCTAssertNotEqual(tracker.resting, .center)
    tracker.recenter()
    XCTAssertEqual(tracker.resting, .center)
    XCTAssertNil(tracker.moved(to: CGPoint(x: 5, y: 5), in: surface), "no drag is in progress")
  }
}
