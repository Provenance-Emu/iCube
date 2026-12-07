// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

final class GameCubeBIOSTests: XCTestCase {
  private var root: URL!
  private var software: URL { root.appendingPathComponent("Software", isDirectory: true) }
  private var user: URL { root.appendingPathComponent("User", isDirectory: true) }

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: software, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: root)
  }

  func test_knownHashes_mapToTheirKind() {
    for crc: UInt32 in [0x6DAC_1F2A, 0xD5E6_FEEA, 0xD235_E3F9, 0x8657_3808] {
      XCTAssertEqual(GameCubeBIOS.kind(forCRC32: crc), .ntsc)
    }
    XCTAssertEqual(GameCubeBIOS.kind(forCRC32: 0x4F31_9F43), .pal)
    XCTAssertEqual(GameCubeBIOS.kind(forCRC32: 0xAD1B_7F16), .pal)
    XCTAssertEqual(GameCubeBIOS.kind(forCRC32: 0x667D_0B64), .mpal)
    XCTAssertNil(GameCubeBIOS.kind(forCRC32: 0))
  }

  func test_regions_perKind() {
    XCTAssertEqual(GameCubeBIOS.Kind.ntsc.regions, [.usa, .japan])
    XCTAssertEqual(GameCubeBIOS.Kind.pal.regions, [.europe])
    XCTAssertEqual(GameCubeBIOS.Kind.mpal.regions, [.usa])
  }

  func test_crc32_matchesTheStandardCheckValue() {
    XCTAssertEqual(GameCubeBIOS.crc32(of: Data("123456789".utf8)), 0xCBF4_3926)
  }

  func test_aFileOfTheWrongSize_isNotRead_andNotADump() throws {
    let url = software.appendingPathComponent("game.bin")
    try Data(count: 1024).write(to: url)
    XCTAssertNil(GameCubeBIOS.kind(ofFileAt: url))
  }

  func test_a2MiBFileWithAnUnknownHash_staysInTheFolder() throws {
    let url = software.appendingPathComponent("save.bin")
    try Data(count: GameCubeBIOS.dumpSize).write(to: url)
    XCTAssertEqual(GameCubeBIOS.adoptDumps(in: software, userDirectory: user), [])
    XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    XCTAssertEqual(GameCubeBIOS.installedRegions(userDirectory: user), [])
  }

  func test_installedRegions_listsTheFoldersThatHoldADump() throws {
    let target = GameCubeBIOS.destination(for: .europe, userDirectory: user)
    XCTAssertEqual(target.path, user.path + "/GC/EUR/IPL.bin")
    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(count: 8).write(to: target)
    XCTAssertEqual(GameCubeBIOS.installedRegions(userDirectory: user), [.europe])
  }
}
