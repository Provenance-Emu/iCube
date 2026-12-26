// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest
@testable import iCube

/// A boot-time load can return success and leave the core frozen. Emulated time decides.
final class BootLoadLivenessTests: XCTestCase {
  private let start: UInt64 = 5_000_000_000

  func testEnoughEmulatedTimeMeansAlive() {
    var liveness = BootLoadLiveness(baseline: start)
    XCTAssertEqual(liveness.sample(ticks: start + BootLoadLiveness.requiredTicks - 1, paused: false), .waiting)
    XCTAssertEqual(liveness.sample(ticks: start + BootLoadLiveness.requiredTicks, paused: false), .alive)
  }

  func testNoProgressForTheWholeWindowMeansStuck() {
    var liveness = BootLoadLiveness(baseline: start)
    for _ in 1 ..< BootLoadLiveness.stuckSamples {
      XCTAssertEqual(liveness.sample(ticks: start, paused: false), .waiting)
    }
    XCTAssertEqual(liveness.sample(ticks: start, paused: false), .stuck)
  }

  /// A pause menu or the app in the background stops emulated time without anything being wrong.
  func testPausedSamplesNeverCountTowardsStuck() {
    var liveness = BootLoadLiveness(baseline: start)
    for _ in 0 ..< (BootLoadLiveness.stuckSamples * 3) {
      XCTAssertEqual(liveness.sample(ticks: start, paused: true), .waiting)
    }
    XCTAssertEqual(liveness.sample(ticks: start + BootLoadLiveness.requiredTicks, paused: true), .alive)
  }

  /// A read that is lower than the baseline (the counter is read off the CPU thread) is no progress.
  func testALowerReadIsNotProgress() {
    var liveness = BootLoadLiveness(baseline: start)
    XCTAssertEqual(liveness.sample(ticks: start - 1, paused: false), .waiting)
  }
}

/// The marker must outlive a quit while the load is unfinished or the game is frozen.
final class BootWatchdogStopTests: XCTestCase {
  override func tearDown() {
    BootWatchdog.clear()
    super.tearDown()
  }

  func testAQuitDuringTheLoadKeepsTheMarker() {
    BootWatchdog.armBeforeBoot()
    BootWatchdog.clearOnStop()
    XCTAssertTrue(BootWatchdog.previousBootNeverCompleted)
  }

  func testAQuitAfterTheLoadReturnedClearsTheMarker() {
    BootWatchdog.armBeforeBoot()
    BootWatchdog.note(.finished)
    BootWatchdog.clearOnStop()
    XCTAssertFalse(BootWatchdog.previousBootNeverCompleted)
  }

  func testAQuitFromAFrozenGameKeepsTheMarker() {
    BootWatchdog.armBeforeBoot()
    BootWatchdog.note(.finished)
    BootWatchdog.note(.stuck)
    BootWatchdog.clearOnStop()
    XCTAssertTrue(BootWatchdog.previousBootNeverCompleted)
  }

  func testAliveAndNotLoadedClearTheMarker() {
    BootWatchdog.armBeforeBoot()
    BootWatchdog.note(.alive)
    XCTAssertFalse(BootWatchdog.previousBootNeverCompleted)
    BootWatchdog.armBeforeBoot()
    BootWatchdog.note(.notLoaded)
    XCTAssertFalse(BootWatchdog.previousBootNeverCompleted)
  }
}
