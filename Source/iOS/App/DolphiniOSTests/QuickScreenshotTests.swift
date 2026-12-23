// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

final class QuickScreenshotTests: XCTestCase {
  private let utc = TimeZone(identifier: "UTC")!
  /// 2026-10-01 12:30:45 UTC.
  private let date = Date(timeIntervalSince1970: 1_790_857_845)

  func testControllerCapturePrecedesClaimAndSurvivesNotification() throws {
    var events: [String] = []
    let request = PauseWindowRequest.captureBeforePause(session: 7, capture: { events.append("capture") },
                                                        claim: { events.append("claim") })
    XCTAssertEqual(events, ["capture", "claim"])
    let notification = Notification(name: Notification.Name("DOLShowPauseMenu"), object: request)
    let received = try XCTUnwrap(notification.object as? PauseWindowRequest)
    XCTAssertEqual(received.handedOff(to: 7), request)
    XCTAssertNil(received.handedOff(to: 8))
  }

  func testBezelKeepOrCancelReopensPauseWithOriginalFrame() {
    let request = PauseWindowRequest(session: 7, started: date)
    let destination = BezelStripReturn.pause(request)
    var reopened: [PauseWindowRequest?] = []
    destination.finish(session: 7) { reopened.append($0) }
    XCTAssertEqual(reopened, [request])
  }

  func testBezelReturnDropsStaleFrameAndSkipsPauseForGameplay() {
    let request = PauseWindowRequest(session: 7, started: date)
    var reopened: [PauseWindowRequest?] = []
    BezelStripReturn.pause(request).finish(session: 8) { reopened.append($0) }
    BezelStripReturn.pause(nil).finish(session: 7) { reopened.append($0) }
    BezelStripReturn.gameplay.finish(session: 7) { reopened.append($0) }
    XCTAssertEqual(reopened, [nil, nil])
  }

  func testQuickMenuHandoffKeepsTheLastLiveFrame() throws {
    let capture = PauseWindowRequest(session: 7, started: date)
    let frame = date.addingTimeInterval(0.1)
    let handoff = try XCTUnwrap(capture.handedOff(to: 7))
    XCTAssertEqual(handoff.started, date)
    XCTAssertTrue(handoff.accepts(modified: frame, runningSession: 7))
    XCTAssertFalse(handoff.accepts(modified: date.addingTimeInterval(-1), runningSession: 7))
    XCTAssertNil(capture.handedOff(to: 8))
  }

  func testPauseWindowRejectsPreviousPauseInSameSession() {
    let second = PauseWindowRequest(session: 7, started: date)
    XCTAssertFalse(second.accepts(modified: date.addingTimeInterval(-0.1), runningSession: 7))
    XCTAssertTrue(second.accepts(modified: date.addingTimeInterval(0.1), runningSession: 7))
  }

  func testPauseWindowRejectsRapidGameSwitch() {
    let first = PauseWindowRequest(session: 7, started: date)
    XCTAssertFalse(first.accepts(modified: date.addingTimeInterval(0.1), runningSession: 8))
  }

  private func makeTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("QuickScreenshotTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }

  func testFileNameMatchesTheCoresOwnScreenshotNaming() {
    XCTAssertEqual(QuickScreenshot.fileName(gameID: "GMSE01", date: date, timeZone: utc), "GMSE01_2026-10-01_12-30-45-000.png")
  }

  func testFileNameFollowsTheGivenTimeZone() {
    let tokyo = TimeZone(identifier: "Asia/Tokyo")!
    XCTAssertEqual(QuickScreenshot.fileName(gameID: "GMSE01", date: date, timeZone: tokyo), "GMSE01_2026-10-01_21-30-45-000.png")
  }

  func testDestinationLivesInThePerGameScreenShotsFolderAndCreatesIt() throws {
    let user = try makeTempDirectory()
    let url = try XCTUnwrap(QuickScreenshot.destination(gameID: "RSBE01", date: date, userDirectory: user))
    XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "RSBE01")
    XCTAssertEqual(url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent, QuickScreenshot.folderName)
    var isDirectory: ObjCBool = false
    XCTAssertTrue(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path, isDirectory: &isDirectory))
    XCTAssertTrue(isDirectory.boolValue)
  }

  func testDestinationFailsWhenTheFolderCannotBeCreated() throws {
    let user = try makeTempDirectory()
    let blocker = user.appendingPathComponent(QuickScreenshot.folderName)
    try Data().write(to: blocker)
    XCTAssertNil(QuickScreenshot.destination(gameID: "RSBE01", date: date, userDirectory: user))
  }

  func testFileNameCarriesMilliseconds() {
    let later = date.addingTimeInterval(0.25)
    XCTAssertEqual(QuickScreenshot.fileName(gameID: "GMSE01", date: later, timeZone: utc), "GMSE01_2026-10-01_12-30-45-250.png")
  }

  func testTwoShotsInTheSameSecondGetDifferentFiles() throws {
    let user = try makeTempDirectory()
    let first = try XCTUnwrap(QuickScreenshot.destination(gameID: "RSBE01", date: date, userDirectory: user))
    let second = try XCTUnwrap(QuickScreenshot.destination(gameID: "RSBE01", date: date.addingTimeInterval(0.4), userDirectory: user))
    XCTAssertNotEqual(first, second)
  }

  func testATakenNameGetsACounterInsteadOfReusingTheFile() throws {
    let user = try makeTempDirectory()
    let first = try XCTUnwrap(QuickScreenshot.destination(gameID: "RSBE01", date: date, userDirectory: user))
    try Data([1]).write(to: first)
    let second = try XCTUnwrap(QuickScreenshot.destination(gameID: "RSBE01", date: date, userDirectory: user))
    XCTAssertNotEqual(first, second)
    XCTAssertTrue(second.lastPathComponent.hasSuffix("-2.png"), second.lastPathComponent)
    try Data([1]).write(to: second)
    let third = try XCTUnwrap(QuickScreenshot.destination(gameID: "RSBE01", date: date, userDirectory: user))
    XCTAssertTrue(third.lastPathComponent.hasSuffix("-3.png"), third.lastPathComponent)
  }

  func test_previewFile_olderThanItsCaptureRequestIsALeftover() {
    let requested = Date()
    XCTAssertFalse(SaveStateService.isPreviewFile(modified: requested.addingTimeInterval(-600), fromCaptureRequestedAt: requested))
    XCTAssertFalse(SaveStateService.isPreviewFile(modified: requested, fromCaptureRequestedAt: nil))
    XCTAssertTrue(SaveStateService.isPreviewFile(modified: requested.addingTimeInterval(0.2), fromCaptureRequestedAt: requested))
    XCTAssertTrue(SaveStateService.isPreviewFile(modified: requested.addingTimeInterval(-SaveStateService.previewClockSlack / 2), fromCaptureRequestedAt: requested))
  }

  func test_previewRequestTime_staysAtASessionsFirstCapture() {
    let first = Date(timeIntervalSinceReferenceDate: 1000)
    let later = first.addingTimeInterval(120)
    XCTAssertEqual(SaveStateService.sessionFirstRequest(known: nil, knownSession: nil, session: 7, now: first), first)
    // The pause menu reappearing asks again while the core is paused: the earlier frame stays valid.
    XCTAssertEqual(SaveStateService.sessionFirstRequest(known: first, knownSession: 7, session: 7, now: later), first)
    XCTAssertTrue(SaveStateService.isPreviewFile(modified: first.addingTimeInterval(0.3), fromCaptureRequestedAt: first))
    // Another game: its first request replaces the old one, and the old game's file is a leftover.
    XCTAssertEqual(SaveStateService.sessionFirstRequest(known: first, knownSession: 7, session: 8, now: later), later)
    XCTAssertFalse(SaveStateService.isPreviewFile(modified: first.addingTimeInterval(0.3), fromCaptureRequestedAt: later))
  }

  func test_copyPausePreview_freshFileIsCopied() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let preview = dir.appendingPathComponent("preview.png")
    try Data([1, 2, 3]).write(to: preview)
    let dest = dir.appendingPathComponent("shot.png")
    XCTAssertEqual(QuickScreenshot.copyPausePreview(from: preview, to: dest, now: Date()), .saved)
    XCTAssertEqual(try Data(contentsOf: dest), Data([1, 2, 3]))
  }

  func test_copyPausePreview_staleFileIsRefused() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let preview = dir.appendingPathComponent("preview.png")
    try Data([1]).write(to: preview)
    let later = Date().addingTimeInterval(QuickScreenshot.pausePreviewFreshness + 1)
    XCTAssertEqual(QuickScreenshot.copyPausePreview(from: preview, to: dir.appendingPathComponent("x.png"), now: later), .pausedNoFrame)
  }
}
