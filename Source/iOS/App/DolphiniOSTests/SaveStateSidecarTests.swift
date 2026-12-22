// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest
@testable import iCube

/// A sidecar is written after the core has committed the state file. Failing to write it must not
/// turn that committed save into a reported failure.
final class SaveStateSidecarTests: XCTestCase {
  private var root: URL!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

  private func committedState() throws -> SaveStateCompletedSnapshot {
    let url = root.appendingPathComponent("GALE01.s01")
    try Data("new state".utf8).write(to: url)
    return SaveStateCompletedSnapshot(filePath: url.path, gameID: "GALE01", playTimeSeconds: 7,
                                      savedAt: Date(timeIntervalSince1970: 100), sessionIdentifier: 3)
  }

  func testFailedSidecarStillReportsTheCommittedSaveWithAWarning() throws {
    let state = try committedState()
    let recorded = SaveStateService.recordSidecar(SaveStateMetadata(title: "New", gameID: "GALE01"),
                                                  for: state, write: { _, _ in false })
    XCTAssertEqual(recorded.filePath, state.filePath)
    XCTAssertEqual(recorded.sidecarFailed, true)
  }

  /// The old sidecar describes the replaced bytes, so it must not stay next to the new ones.
  func testFailedSidecarRemovesTheOldOne() throws {
    let state = try committedState()
    let url = URL(fileURLWithPath: state.filePath)
    XCTAssertTrue(SaveStateMetadataStore.write(SaveStateMetadata(title: "Old", gameID: "GALE01"), forStateFile: url))
    _ = SaveStateService.recordSidecar(SaveStateMetadata(title: "New", gameID: "GALE01"),
                                       for: state, write: { _, _ in false })
    XCTAssertNil(SaveStateMetadataStore.read(forStateFile: url))
  }

  func testWrittenSidecarCarriesNoWarning() throws {
    let state = try committedState()
    let recorded = SaveStateService.recordSidecar(SaveStateMetadata(title: "New", gameID: "GALE01"), for: state)
    XCTAssertEqual(recorded.sidecarFailed, false)
  }

  @MainActor
  func testSidecarWarningIsASuccessfulSaveWithItsOwnMessage() {
    let url = root.appendingPathComponent("GALE01.s01")
    let outcome = QuickSaveActions.savedOutcome(url, sidecarFailed: true)
    XCTAssertEqual(outcome, .savedWithoutDetails(url))
    XCTAssertTrue(outcome.isSuccess)
    XCTAssertNotEqual(outcome.message, QuickSaveActions.Outcome.saved(url).message)
    XCTAssertEqual(QuickSaveActions.savedOutcome(url, sidecarFailed: false), .saved(url))
  }

  /// Save & Quit leaves the game, so its warning is the only sign the saved state has no details.
  @MainActor
  func testSaveAndQuitReportsAMissingSidecarOnlyOnceTheGameStops() {
    var reports: [String] = []
    SaveStateService.reportQuitSave(.stopped, sidecarFailed: false) { reports.append($0) }
    SaveStateService.reportQuitSave(.failed(.savingState), sidecarFailed: true) { reports.append($0) }
    XCTAssertEqual(reports, [])
    SaveStateService.reportQuitSave(.stopped, sidecarFailed: true) { reports.append($0) }
    XCTAssertEqual(reports, [L("Saved, but couldn't write its details")])
  }
}
