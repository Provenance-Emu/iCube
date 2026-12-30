// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube

final class TVPauseInputTests: XCTestCase {
  @MainActor
  func testShareThenOptionsPausesOnceAndConsumesBothReleases() {
    let pad = TVPauseChord()
    XCTAssertEqual(pad.update(.options, pressed: true, inOverlay: false), .forward)
    XCTAssertEqual(pad.update(.menu, pressed: true, inOverlay: false), .pause)
    XCTAssertEqual(pad.update(.menu, pressed: false, inOverlay: true), .consume)
    XCTAssertEqual(pad.update(.options, pressed: false, inOverlay: false), .consume)
    XCTAssertEqual(pad.update(.menu, pressed: true, inOverlay: false), .forward)
    XCTAssertEqual(pad.update(.options, pressed: true, inOverlay: false), .pause)
  }

  @MainActor
  func testChordsCannotSpanControllersAndSingleButtonsKeepTheirMappings() {
    let first = TVPauseChord()
    let second = TVPauseChord()
    XCTAssertEqual(first.update(.menu, pressed: true, inOverlay: false), .forward)
    XCTAssertEqual(second.update(.options, pressed: true, inOverlay: false), .forward)
    XCTAssertEqual(first.update(.menu, pressed: false, inOverlay: false), .forward)
    XCTAssertEqual(second.update(.options, pressed: false, inOverlay: false), .forward)
  }

  @MainActor
  func testChordBeginningInsideMenuCannotReopenIt() {
    let pad = TVPauseChord()
    XCTAssertEqual(pad.update(.menu, pressed: true, inOverlay: true), .forward)
    XCTAssertEqual(pad.update(.options, pressed: true, inOverlay: false), .consume)
    XCTAssertEqual(pad.update(.options, pressed: false, inOverlay: false), .consume)
    XCTAssertEqual(pad.update(.menu, pressed: false, inOverlay: false), .consume)
  }

  @MainActor
  func testAnotherPadsChordDoesNotCancelAnOptionsHold() {
    let first = TVPauseChord()
    let second = TVPauseChord()
    XCTAssertEqual(first.update(.options, pressed: true, inOverlay: false, gameOwned: true, now: 5), .forward)
    XCTAssertEqual(second.update(.menu, pressed: true, inOverlay: false), .forward)
    XCTAssertEqual(second.update(.options, pressed: true, inOverlay: false), .pause)
    XCTAssertNil(second.takeOptionsPress())
    XCTAssertEqual(first.update(.options, pressed: false, inOverlay: false), .forward)
    XCTAssertEqual(first.takeOptionsPress(), .init(start: 5, gameOwned: true))
    XCTAssertNil(first.takeOptionsPress())
  }

  @MainActor
  func testStartingAnOptionsChordClearsOnlyItsOwnHold() {
    let pad = TVPauseChord()
    _ = pad.update(.options, pressed: true, inOverlay: false)
    XCTAssertEqual(pad.update(.menu, pressed: true, inOverlay: false), .pause)
    XCTAssertNil(pad.takeOptionsPress())
  }

  func testRemoteFallbackOnlyClaimsGameplay() {
    for command in [TVRemotePauseInput.Command.back, .playPause] {
      XCTAssertTrue(TVRemotePauseInput.shouldRequest(command, overlay: false, menuInFlight: false, padStartDown: false))
      XCTAssertFalse(TVRemotePauseInput.shouldRequest(command, overlay: true, menuInFlight: false, padStartDown: false))
    }
    XCTAssertFalse(TVRemotePauseInput.shouldRequest(.back, overlay: false, menuInFlight: true, padStartDown: false))
    XCTAssertFalse(TVRemotePauseInput.shouldRequest(.back, overlay: false, menuInFlight: false, padStartDown: true))
    XCTAssertTrue(TVRemotePauseInput.shouldRequest(.playPause, overlay: false, menuInFlight: false, padStartDown: true))
  }
}
