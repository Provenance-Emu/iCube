// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube

final class OpenedFileRouterTests: XCTestCase {
  private func file(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/opened-file-router/\(name)") }

  func testOnlySingleInPlacePicksOfferMove() {
    let game = file("Game.rvz")
    XCTAssertTrue(ImportableFileTypes.shouldOfferMove(for: [game], pickerCopies: false))
    XCTAssertFalse(ImportableFileTypes.shouldOfferMove(for: [game], pickerCopies: true))
    XCTAssertFalse(ImportableFileTypes.shouldOfferMove(for: [file("Pack.zip")], pickerCopies: false))
    XCTAssertFalse(ImportableFileTypes.shouldOfferMove(for: [game, file("Game.iso")], pickerCopies: false))
    XCTAssertFalse(ImportableFileTypes.shouldOfferMove(for: [], pickerCopies: false))
  }

  func testGameImagesAndArchivesAreImported() {
    let urls = [file("Game.iso"), file("Game.rvz"), file("Game.wbfs"), file("Pack.zip")]
    XCTAssertEqual(OpenedFileRouter.importableFiles(in: urls), urls)
  }

  func testOnlyReadableGameCopiesCanProceedWithoutASecurityScope() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".iso")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let game = folder.appendingPathComponent("Game.RVZ")
    let other = folder.appendingPathComponent("notes.txt")
    try Data([1]).write(to: game)
    try Data([2]).write(to: other)
    XCTAssertTrue(ImportableFileTypesBridge.isReadableGameCopy(game))
    XCTAssertFalse(ImportableFileTypesBridge.isReadableGameCopy(other))
    XCTAssertFalse(ImportableFileTypesBridge.isReadableGameCopy(folder))
    XCTAssertFalse(ImportableFileTypesBridge.isReadableGameCopy(folder.appendingPathComponent("missing.iso")))
    XCTAssertFalse(ImportableFileTypesBridge.isReadableGameCopy(try XCTUnwrap(URL(string: "https://example.org/game.iso"))))
  }

  func testLinksAreLeftForTheURLRouter() throws {
    let links = [try XCTUnwrap(URL(string: "dolphinios://play?id=GALE01")),
                 try XCTUnwrap(URL(string: "https://icube-emu.com/play?id=GALE01")),
                 // A web address that merely ends in a game extension is still a link.
                 try XCTUnwrap(URL(string: "https://example.com/Game.iso"))]
    XCTAssertEqual(OpenedFileRouter.importableFiles(in: links), [])
  }

  func testUnknownFilesAreLeftAlone() {
    XCTAssertEqual(OpenedFileRouter.importableFiles(in: [file("notes.txt"), file("photo.png")]), [])
  }

  func testOrderIsKeptWhenFilesAndLinksAreMixed() throws {
    let link = try XCTUnwrap(URL(string: "dolphinios://play?id=GALE01"))
    let mixed = [file("B.iso"), link, file("readme.txt"), file("A.gcm")]
    XCTAssertEqual(OpenedFileRouter.importableFiles(in: mixed), [file("B.iso"), file("A.gcm")])
  }
}
