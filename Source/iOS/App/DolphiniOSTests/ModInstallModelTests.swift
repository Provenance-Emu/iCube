// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube

final class ModInstallModelTests: XCTestCase {
  private func file(name: String, url: String? = "https://gamebanana.com/dl/1") throws -> GameBananaFile {
    let link = url.map { #", "_sDownloadUrl": "\#($0)""# } ?? ""
    let json = #"{"_idRow": 1, "_sFile": "\#(name)", "_nFilesize": 10\#(link)}"#
    return try JSONDecoder().decode(GameBananaFile.self, from: Data(json.utf8))
  }

  func testRarArchivesAreAllowed() throws {
    XCTAssertNil(ModInstallModel.blockedReason(for: try file(name: "pack.RAR")))
  }

  func testFilesWithoutALinkAreBlocked() throws {
    XCTAssertNotNil(ModInstallModel.blockedReason(for: try file(name: "pack.zip", url: nil)))
  }

  func testZipAndBareFilesAreAllowed() throws {
    XCTAssertNil(ModInstallModel.blockedReason(for: try file(name: "pack.zip")))
    XCTAssertNil(ModInstallModel.blockedReason(for: try file(name: "patch.xdelta")))
    XCTAssertNil(ModInstallModel.blockedReason(for: try file(name: "pack.7z")))
  }

  @MainActor
  func testCleaningUpReopenedFilePreservesPatchAlreadyHandedOff() throws {
    let file = try file(name: "patch.xdelta")
    let handler = LiveModInstallHandler(presentPatches: { _, _ in })
    let ledger = ModInstallLedger(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("ModModel-\(UUID().uuidString).json"))
    let original = ModInstallModel(file: file, ownedGame: nil, handler: handler, ledger: ledger)
    let reopened = ModInstallModel(file: file, ownedGame: nil, handler: handler, ledger: ledger)
    let fm = FileManager.default
    defer {
      try? fm.removeItem(at: original.workDirectory)
      try? fm.removeItem(at: reopened.workDirectory)
    }
    try fm.createDirectory(at: original.workDirectory, withIntermediateDirectories: true)
    try fm.createDirectory(at: reopened.workDirectory, withIntermediateDirectories: true)
    let patch = original.workDirectory.appendingPathComponent(file.fileName)
    let bytes = Data([0xD6, 0xC3, 0xC4, 0x00])
    try bytes.write(to: patch)
    original.presentDiscPatch([patch], suggestedGameID: nil)
    original.cleanUp()

    reopened.cleanUp()

    XCTAssertFalse(fm.fileExists(atPath: reopened.workDirectory.path))
    XCTAssertEqual(try Data(contentsOf: patch), bytes)
  }

  func testRegionWarningOnlyForTheSameTitleInAnotherRegion() {
    XCTAssertNotNil(ModInstallModel.regionWarning(packID: "GALE01", ownedID: "GALP01"))
    XCTAssertNil(ModInstallModel.regionWarning(packID: "GALE01", ownedID: "GALE01"))
    XCTAssertNil(ModInstallModel.regionWarning(packID: "GALE01", ownedID: nil))
    XCTAssertNil(ModInstallModel.regionWarning(packID: "RMC", ownedID: "RMCP01"))
    XCTAssertNil(ModInstallModel.regionWarning(packID: "readme", ownedID: "RMCP01"))
  }

  // MARK: - Coming back to a file

  private func ledger() -> ModInstallLedger {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ModModel-\(UUID().uuidString).json")
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return ModInstallLedger(fileURL: url)
  }

  private func record(for file: GameBananaFile, stage: ModInstallRecord.Stage, folder: String?, installed: [String] = []) -> ModInstallRecord {
    ModInstallRecord(fileID: file.id, fileName: file.fileName, fileSize: file.size, downloadURL: file.downloadURL, md5: file.md5,
                     modName: "Co-op", bananaGameID: 7120, workFolder: folder, stage: stage, installed: installed, updatedAt: Date())
  }

  @MainActor
  func testAnUnpackedDownloadIsReadyAgainAfterARelaunch() async throws {
    let file = try file(name: "coop.zip")
    let folder = "1-\(UUID().uuidString)"
    let directory = ModDownloadManager.downloadsDirectory.appendingPathComponent(folder, isDirectory: true)
    let fm = FileManager.default
    try fm.createDirectory(at: directory.appendingPathComponent("extracted"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: directory) }
    try Data([0xD6, 0xC3, 0xC4, 0x00]).write(to: directory.appendingPathComponent("extracted/Console.xdelta"))
    let ledger = ledger()
    ledger.save(record(for: file, stage: .downloaded, folder: folder))

    let model = ModInstallModel(file: file, ownedGame: nil, handler: LiveModInstallHandler(presentPatches: { _, _ in }), ledger: ledger)
    XCTAssertEqual(model.status, .none)
    await model.restoreIfNeeded()

    guard case .ready(let classification) = model.phase, case .discPatch(let patches, _) = classification.kinds[0] else {
      return XCTFail("\(model.phase)")
    }
    XCTAssertEqual(patches.map(\.lastPathComponent), ["Console.xdelta"])
    XCTAssertEqual(model.status, .downloaded)
    XCTAssertTrue(model.isWorthKeeping)
    // Leaving the screen keeps a download nothing was installed from.
    model.cleanUp()
    XCTAssertTrue(fm.fileExists(atPath: directory.path))

    model.discardDownload()
    XCTAssertFalse(fm.fileExists(atPath: directory.path))
    XCTAssertNil(ledger.record(forFileID: file.id))
    XCTAssertEqual(model.phase, .idle)
  }

  /// An unpacked download in a fresh folder, with a ledger record that points at it.
  private func unpacked(_ file: GameBananaFile, files: [String], stage: ModInstallRecord.Stage, installed: [String] = [],
                        installedKinds: [String]? = nil, in ledger: ModInstallLedger) throws -> URL {
    let folder = "1-\(UUID().uuidString)"
    let directory = ModDownloadManager.downloadsDirectory.appendingPathComponent(folder, isDirectory: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    for name in files {
      let url = directory.appendingPathComponent("extracted/\(name)")
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data([0xD6, 0xC3, 0xC4, 0x00]).write(to: url)
    }
    var saved = record(for: file, stage: stage, folder: folder, installed: installed)
    saved.installedKinds = installedKinds
    ledger.save(saved)
    return directory
  }

  @MainActor
  private func model(_ file: GameBananaFile, ownedGame: ModLibraryGame? = nil, ledger: ModInstallLedger) -> ModInstallModel {
    ModInstallModel(file: file, ownedGame: ownedGame, handler: LiveModInstallHandler(presentPatches: { _, _ in }),
                    downloader: ModDownloadManager(), ledger: ledger)
  }

  @MainActor
  func testWhatWasInstalledFromAKeptDownloadIsNotOfferedAgainAfterARelaunch() async throws {
    let file = try file(name: "toads.zip")
    let ledger = ledger()
    _ = try unpacked(file, files: ["Kinopio.arc"], stage: .installed, installed: ["Installed 1 game file."],
                     installedKinds: ["gameFiles"], in: ledger)
    let model = model(file, ledger: ledger)
    await model.restoreIfNeeded()

    guard case .ready(let classification) = model.phase else { return XCTFail("\(model.phase)") }
    XCTAssertEqual(model.installedKinds, [0])
    XCTAssertEqual(model.installableKinds(in: classification), [])
  }

  @MainActor
  func testADownloadWithAPatchNotYetAppliedIsKeptWhenTheScreenCloses() async throws {
    let file = try file(name: "mixed.zip")
    let ledger = ledger()
    let directory = try unpacked(file, files: ["Kinopio.arc", "Console.xdelta"], stage: .installed,
                                 installed: ["Installed 1 game file."], installedKinds: ["gameFiles"], in: ledger)
    let model = model(file, ledger: ledger)
    await model.restoreIfNeeded()
    guard case .ready(let classification) = model.phase else { return XCTFail("\(model.phase)") }
    XCTAssertEqual(model.installableKinds(in: classification), [], "only the patch is left")

    model.cleanUp()

    XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("extracted/Console.xdelta").path))
    XCTAssertNotNil(ledger.record(forFileID: file.id)?.workFolder)
  }

  @MainActor
  func testAnUnpackedDownloadTheLedgerStillCallsDownloadingIsKept() async throws {
    let file = try file(name: "coop.zip")
    let ledger = ledger()
    // The app was ended after unpacking and before the ledger heard of it: no archive, no transfer.
    let directory = try unpacked(file, files: ["Console.xdelta"], stage: .downloading, in: ledger)
    let model = model(file, ledger: ledger)
    await model.restoreIfNeeded()

    guard case .ready = model.phase else { return XCTFail("\(model.phase)") }
    XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
    XCTAssertEqual(ledger.record(forFileID: file.id)?.stage, .downloaded)
  }

  @MainActor
  func testAnEarlyDownloadTapWaitsForTheLedger() async throws {
    let file = try file(name: "coop.zip")
    let ledger = ledger()
    let directory = try unpacked(file, files: ["Console.xdelta"], stage: .downloaded, in: ledger)
    let model = model(file, ledger: ledger)

    model.start()
    XCTAssertEqual(model.phase, .idle, "nothing starts beside the kept download")
    while model.phase == .idle { await Task.yield() }

    guard case .ready = model.phase else { return XCTFail("\(model.phase)") }
    XCTAssertEqual(model.workDirectory, directory)
  }

  @MainActor
  func testTheGameFollowsTheScreenThatOpensTheFile() async throws {
    let file = try file(name: "codes.zip")
    let ntsc = ModLibraryGame(gameID: "SMNE01", title: "NSMBW (USA)", revision: 0)
    let pal = ModLibraryGame(gameID: "SMNP01", title: "NSMBW (Europe)", revision: 1)
    let center = ModInstallCenter(ledger: ledger(), downloader: ModDownloadManager())
    let handler = LiveModInstallHandler(presentPatches: { _, _ in })
    let first = center.model(for: file, modName: "Codes", entry: nil, ownedGame: ntsc, handler: handler, restores: false)

    let second = center.model(for: file, modName: "Codes", entry: nil, ownedGame: pal, handler: handler, restores: false)
    XCTAssertTrue(first === second)
    XCTAssertEqual(second.ownedGame, pal)
    // A screen with no game of its own leaves the one at hand.
    XCTAssertEqual(center.model(for: file, modName: "Codes", entry: nil, ownedGame: nil, handler: handler, restores: false).ownedGame, pal)
  }

  func testTheWeeklySweepLeavesListedDownloads() throws {
    let fm = FileManager.default
    let downloads = fm.temporaryDirectory.appendingPathComponent("ModSweep-\(UUID().uuidString)", isDirectory: true)
    addTeardownBlock { try? fm.removeItem(at: downloads) }
    let kept = downloads.appendingPathComponent("1-kept", isDirectory: true)
    let stale = downloads.appendingPathComponent("2-stale", isDirectory: true)
    for folder in [kept, stale] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let aWeekOn = Date().addingTimeInterval(7 * 24 * 60 * 60 + 60)
    ModDownloadManager().sweepStaleDownloads(in: downloads, now: aWeekOn, keeping: [kept.lastPathComponent])
    XCTAssertTrue(fm.fileExists(atPath: kept.path))
    XCTAssertFalse(fm.fileExists(atPath: stale.path))
  }

  @MainActor
  func testWhatWasInstalledIsStillListedAfterTheDownloadIsGone() async throws {
    let file = try file(name: "textures.zip")
    let ledger = ledger()
    ledger.save(record(for: file, stage: .installed, folder: "1-gone-\(UUID().uuidString)", installed: ["Installed 28 textures for SMN."]))

    let model = ModInstallModel(file: file, ownedGame: nil, handler: LiveModInstallHandler(presentPatches: { _, _ in }), ledger: ledger)
    await model.restoreIfNeeded()

    XCTAssertEqual(model.phase, .idle)
    XCTAssertEqual(model.log, ["Installed 28 textures for SMN."])
    XCTAssertEqual(model.status, .installed)
    XCTAssertFalse(model.isWorthKeeping)
    XCTAssertNil(ledger.record(forFileID: file.id)?.workFolder, "the swept download is no longer pointed at")
    XCTAssertEqual(ledger.record(forFileID: file.id)?.stage, .installed)
  }

  @MainActor
  func testADownloadThatDidNotSurviveIsForgotten() async throws {
    let file = try file(name: "pack.zip")
    let ledger = ledger()
    ledger.save(record(for: file, stage: .downloading, folder: "1-lost-\(UUID().uuidString)"))
    // A foreground manager keeps no transfers across launches, so nothing is running for this file.
    let model = ModInstallModel(file: file, ownedGame: nil, handler: LiveModInstallHandler(presentPatches: { _, _ in }),
                                downloader: ModDownloadManager(), ledger: ledger)
    await model.restoreIfNeeded()
    XCTAssertEqual(model.phase, .idle)
    XCTAssertNil(ledger.record(forFileID: file.id))
  }
}
