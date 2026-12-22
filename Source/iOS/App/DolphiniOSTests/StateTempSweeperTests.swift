// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest
@testable import iCube

final class StateTempSweeperTests: XCTestCase {
  private var root: URL!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

  private let leftovers = [
    "GALE01.s01123456.tmp", "GALE01.s01123456.tmp.previous", "GALE01.auto7.tmp", "GALE01.auto7.tmp.previous",
    "GALE01.auto.0F8FAD5B-D9CB-469F-A165-70867728950E.tmp",
    "GALE01.quick-0F8FAD5B-D9CB-469F-A165-70867728950E.s01123456.tmp",
  ]

  private let kept = [
    "GALE01.s01", "GALE01.s99", "GALE01.auto", "lastState.sav", "GALE01.s01.json", "GALE01.auto.png",
    "GALE01.s01.dtm", "lastState.sav.dtm", "notes.tmp", "GALE01.s01.tmp", "GALE01.auto.tmp",
    "GALE01.s01123456.tmp.bak", "GALE01.auto.not-a-uuid.tmp",
  ]

  private func create(_ names: [String], in directory: URL? = nil) throws {
    for name in names {
      try Data("x".utf8).write(to: (directory ?? root).appendingPathComponent(name))
    }
  }

  private func remaining() throws -> Set<String> {
    Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
  }

  func testSweepsOnlyTheWritersTemporaries() throws {
    try create(leftovers + kept)
    let removed = StateTempSweeper.sweep(directory: root, before: Date().addingTimeInterval(60))
    XCTAssertEqual(Set(removed), Set(leftovers))
    XCTAssertEqual(try remaining(), Set(kept))
  }

  func testFilesTouchedSinceTheCutoffSurvive() throws {
    try create(leftovers)
    XCTAssertEqual(StateTempSweeper.sweep(directory: root, before: Date().addingTimeInterval(-60)), [])
    XCTAssertEqual(try remaining(), Set(leftovers))
  }

  /// A save in progress links the old state to `.previous`, which keeps the old modification time.
  func testAFreshHardLinkToAnOldStateSurvives() throws {
    let state = root.appendingPathComponent("GALE01.s01")
    try create(["GALE01.s01"])
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: state.path)
    let cutoff = Date().addingTimeInterval(-1)
    try FileManager.default.linkItem(at: state, to: root.appendingPathComponent("GALE01.s01123456.tmp.previous"))
    XCTAssertEqual(StateTempSweeper.sweep(directory: root, before: cutoff), [])
  }

  func testDirectoriesAndSubfoldersAreLeftAlone() throws {
    let folder = root.appendingPathComponent("GALE01.s01123456.tmp")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try create(["GALE01.s02123456.tmp"], in: folder)
    XCTAssertEqual(StateTempSweeper.sweep(directory: root, before: Date().addingTimeInterval(60)), [])
    XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("GALE01.s02123456.tmp").path))
  }
}
