// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest
@testable import iCube

/// A small GameCube `.dol`: one text section and one data section, which is the file's last.
enum TestDol {
  private static let headerSize = 0x100
  private static let textSize = 0x40
  private static let textAddress: UInt32 = 0x8000_3100
  private static let dataAddress: UInt32 = 0x8000_4000
  /// The size a loader rounds every section up to.
  static let sectionAlignment = 32

  /// `dataSize` is what the header says the data section holds; `missing` bytes are cut from the
  /// end of the file after that.
  static func make(dataSize: Int = sectionAlignment * 2, missing: Int = 0) -> Data {
    var header = Data(count: headerSize)
    func put(_ value: UInt32, at offset: Int) {
      Swift.withUnsafeBytes(of: value.bigEndian) { header.replaceSubrange(offset ..< offset + 4, with: $0) }
    }
    put(UInt32(headerSize), at: 0x00)
    put(UInt32(headerSize + textSize), at: 0x1C)
    put(textAddress, at: 0x48)
    put(dataAddress, at: 0x64)
    put(UInt32(textSize), at: 0x90)
    put(UInt32(dataSize), at: 0xAC)
    put(textAddress, at: 0xE0)
    let body = Data((0 ..< textSize + dataSize).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
    return (header + body).dropLast(missing)
  }

  /// As homebrew tools write it: the last section ends at its exact size, not a rounded one.
  static var unpadded: Data { make(dataSize: sectionAlignment + 5) }
  /// Ends more than a section's rounding before the size its header gives.
  static var cutShort: Data { make(dataSize: sectionAlignment + 5, missing: sectionAlignment / 2) }
}

/// The header of a GameCube `.elf` with no segments or sections: enough for the loader to read.
enum TestElf {
  static let executable: UInt16 = 2
  static let relocatable: UInt16 = 1
  private static let headerSize = 52
  private static let powerPC: UInt16 = 20

  static func make(type: UInt16) -> Data {
    var header = Data(count: headerSize)
    // Magic, 32-bit, big-endian, version 1.
    header.replaceSubrange(0 ..< 7, with: [0x7F, 0x45, 0x4C, 0x46, 1, 2, 1])
    func put(_ value: UInt16, at offset: Int) {
      Swift.withUnsafeBytes(of: value.bigEndian) { header.replaceSubrange(offset ..< offset + 2, with: $0) }
    }
    put(type, at: 16)
    put(powerPC, at: 18)
    put(UInt16(headerSize), at: 40)
    return header
  }
}

/// Only the emulator core's own check of the program is real; the library is left alone.
private struct LoaderCheckingRegistrar: HomebrewLibraryRegistering {
  func canBoot(_ program: URL) async -> Bool { await LiveHomebrewLibraryRegistrar().canBoot(program) }
  func metadata(of program: URL) async -> (title: String?, cover: Data?) { (nil, nil) }
  func register(_ program: URL, title: String, cover: Data?) async throws {}
  @MainActor func publish(_ program: URL) {}
}

/// The file handling between "Download" and a booted homebrew program, against the real emulator
/// core: its `.dol` loader, and the FAT image it packs for the program's SD card and unpacks
/// again. `HomebrewInstallModelTests` and `HomebrewSDCardTests` cover the same steps with a
/// stand-in for the core.
@MainActor
final class HomebrewLiveCoreTests: XCTestCase {
  private var scratch: HomebrewScratch!
  private var root: URL!
  private var work: URL!
  private var inserted: [String] = []
  private var removals = 0
  private var models: [HomebrewInstallModel] = []

  private static let cardImageBytes = 64 * 1024 * 1024
  private static let tooBigForAProgram: UInt64 = 128 * 1024 * 1024 + 1

  override func setUp() async throws {
    scratch = try HomebrewScratch()
    root = scratch.root.appendingPathComponent("Software/Homebrew", isDirectory: true)
    work = scratch.root.appendingPathComponent("work", isDirectory: true)
    inserted = []
    removals = 0
    models = []
  }

  override func tearDown() async throws {
    for model in models { try? FileManager.default.removeItem(at: model.workDirectory) }
    scratch = nil
  }

  /// The core packs and unpacks; slot B and the settings of the app running the tests are left
  /// alone.
  private func makeCard() -> HomebrewSDCard {
    let live = HomebrewSDCard.Core.live
    return HomebrewSDCard(core: .init(
      pack: live.pack,
      unpack: live.unpack,
      insert: { [unowned self] image, programPath in inserted.append(image.lastPathComponent + " " + programPath) },
      remove: { [unowned self] in removals += 1 }), workDirectory: work)
  }

  private func write(_ path: String, _ contents: Data, in folder: URL) throws {
    let url = folder.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try contents.write(to: url)
  }

  private static func bytes(_ count: Int) -> Data {
    Data((0 ..< count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 11) })
  }

  /// Every regular file under `folder` by its path from there, and every folder.
  private func tree(_ folder: URL) -> (files: [String: Data], folders: Set<String>) {
    guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else {
      return ([:], [])
    }
    var files: [String: Data] = [:]
    var folders: Set<String> = []
    for case let url as URL in walker {
      let path = url.pathComponents.suffix(walker.level).joined(separator: "/")
      if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
        files[path] = try? Data(contentsOf: url)
      } else {
        folders.insert(path)
      }
    }
    return (files, folders)
  }

  /// An installed title as a package leaves it: the program, its data, and a setting it keeps.
  private func installTitle(_ slug: String = "quest") throws -> (folder: URL, program: URL) {
    let folder = root.appendingPathComponent(slug, isDirectory: true)
    try write("apps/\(slug)/\(slug).dol", TestDol.unpadded, in: folder)
    try write("apps/\(slug)/data/levels.bin", Self.bytes(70000), in: folder)
    try write("apps/\(slug)/settings.cfg", Data("volume=1".utf8), in: folder)
    return (folder, folder.appendingPathComponent("apps/\(slug)/\(slug).dol"))
  }

  private func settle(_ model: HomebrewInstallModel, file: StaticString = #filePath, line: UInt = #line) async {
    for _ in 0 ..< 2000 {
      switch model.phase {
      case .idle, .installed, .failed: if !model.isBusy { return }
      case .downloading, .verifying, .installing: break
      }
      try? await Task.sleep(nanoseconds: 5_000_000)
    }
    XCTFail("install did not settle: \(model.phase)", file: file, line: line)
  }

  /// Runs the install of a package holding `program` as `apps/quest/default.dol`.
  private func install(program: Data) async -> HomebrewInstallModel {
    let archive = TestZip.make([("apps/quest/default.dol", program), ("apps/quest/data/levels.bin", Self.bytes(5000))])
    let downloader = FakeHomebrewDownloader()
    downloader.archive = archive
    let title = HomebrewTestData.title(
      "quest", name: "Block Quest",
      latest: HomebrewTestData.version("10", size: Int64(archive.count), fileName: "quest_10_dist.zip"))
    let model = HomebrewInstallModel(title: title, root: root, downloader: downloader, registrar: LoaderCheckingRegistrar(),
                                     cover: { _ in nil }, availableBytes: { 1 << 40 })
    models.append(model)
    model.requestStart()
    await settle(model)
    return model
  }

  // MARK: - The program

  func testCoreLoadsAProgramWhoseLastSectionIsNotPadded() async throws {
    let registrar = LiveHomebrewLibraryRegistrar()
    let padded = try scratch.file("padded.dol")
    try TestDol.make().write(to: padded)
    let unpadded = try scratch.file("unpadded.dol")
    try TestDol.unpadded.write(to: unpadded)

    let elf = try scratch.file("program.elf")
    try TestElf.make(type: TestElf.executable).write(to: elf)

    let paddedBoots = await registrar.canBoot(padded)
    let unpaddedBoots = await registrar.canBoot(unpadded)
    let elfBoots = await registrar.canBoot(elf)
    XCTAssertTrue(paddedBoots)
    XCTAssertTrue(unpaddedBoots)
    XCTAssertTrue(elfBoots)
  }

  func testCoreRefusesAFileThatIsOnlyNamedLikeAProgram() async throws {
    let registrar = LiveHomebrewLibraryRegistrar()
    let cut = try scratch.file("cut.dol")
    try TestDol.cutShort.write(to: cut)
    let text = try scratch.file("text.dol", "not a program")
    let wrongFormat = try scratch.file("dol-inside.elf")
    try TestDol.make().write(to: wrongFormat)

    let relocatable = try scratch.file("relocatable.elf")
    try TestElf.make(type: TestElf.relocatable).write(to: relocatable)
    // Sparse: bigger than any console's memory without the bytes on disk.
    let huge = try scratch.file("huge.dol")
    try TestDol.make().write(to: huge)
    let handle = try FileHandle(forWritingTo: huge)
    try handle.truncate(atOffset: Self.tooBigForAProgram)
    try handle.close()

    let relocatableBoots = await registrar.canBoot(relocatable)
    let hugeBoots = await registrar.canBoot(huge)
    XCTAssertFalse(relocatableBoots)
    XCTAssertFalse(hugeBoots)
    let cutBoots = await registrar.canBoot(cut)
    let textBoots = await registrar.canBoot(text)
    let wrongFormatBoots = await registrar.canBoot(wrongFormat)
    let missingBoots = await registrar.canBoot(scratch.root.appendingPathComponent("missing.dol"))
    XCTAssertFalse(cutBoots)
    XCTAssertFalse(textBoots)
    XCTAssertFalse(wrongFormatBoots)
    XCTAssertFalse(missingBoots)
  }

  // MARK: - The card image

  func testCorePacksAFolderIntoACardAndUnpacksItUnchanged() throws {
    let folder = scratch.root.appendingPathComponent("card", isDirectory: true)
    try write("apps/quest/quest.dol", TestDol.unpadded, in: folder)
    try write("apps/quest/data/Level 01 - The Long Way Round.bin", Self.bytes(70000), in: folder)
    try write("apps/quest/Pokémon notes.txt", Data("é".utf8), in: folder)
    try write("apps/quest/empty.cfg", Data(), in: folder)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("saves"), withIntermediateDirectories: true)

    let image = scratch.root.appendingPathComponent("card.img")
    XCTAssertTrue(HomebrewSDCard.Core.live.pack(folder, image))
    XCTAssertEqual(try image.resourceValues(forKeys: [.fileSizeKey]).fileSize, Self.cardImageBytes)

    let unpacked = scratch.root.appendingPathComponent("unpacked", isDirectory: true)
    XCTAssertTrue(HomebrewSDCard.Core.live.unpack(image, unpacked))
    let before = tree(folder)
    let after = tree(unpacked)
    XCTAssertEqual(after.files, before.files)
    XCTAssertEqual(after.folders, before.folders)
    XCTAssertEqual(before.files.count, 4)
  }

  func testWhatAProgramWritesToItsCardComesBackToItsFolder() throws {
    let title = try installTitle()
    let before = tree(title.folder)
    let card = makeCard()
    card.prepare(programPath: title.program.path, homebrewRoot: root)
    XCTAssertTrue(card.hasCard)
    card.insert(isWii: false)
    XCTAssertEqual(inserted, ["quest.img /apps/quest/quest.dol"])

    // The program's run: it saves a game at the card's root and changes its own settings file.
    let image = work.appendingPathComponent("quest.img")
    let written = scratch.root.appendingPathComponent("written", isDirectory: true)
    XCTAssertTrue(HomebrewSDCard.Core.live.unpack(image, written))
    try write("saves/slot1.sav", Data("progress".utf8), in: written)
    try write("apps/quest/settings.cfg", Data("volume=3".utf8), in: written)
    XCTAssertTrue(HomebrewSDCard.Core.live.pack(written, image))
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: image.path)

    card.finish()

    // Those two files and nothing else: what the card shows a second time does not come back.
    var expected = before.files
    expected["saves/slot1.sav"] = Data("progress".utf8)
    expected["apps/quest/settings.cfg"] = Data("volume=3".utf8)
    let after = tree(title.folder)
    XCTAssertEqual(after.files, expected)
    XCTAssertEqual(after.folders, before.folders.union(["saves"]))
    XCTAssertEqual(removals, 1)
    XCTAssertFalse(card.hasCard)
    XCTAssertFalse(FileManager.default.fileExists(atPath: image.path))
  }

  // MARK: - From the download to the card

  func testDownloadedPackageInstallsAndItsProgramGetsACard() async throws {
    let model = await install(program: TestDol.unpadded)
    XCTAssertEqual(model.phase, .installed)
    XCTAssertEqual(model.state, .installed)
    let program = try XCTUnwrap(model.programURL)
    XCTAssertEqual(program.path, root.appendingPathComponent("quest/apps/quest/quest.dol").path)
    XCTAssertEqual(try Data(contentsOf: program), TestDol.unpadded)

    // Play: the boot packs the title's folder and tells the program where it was started from.
    let card = makeCard()
    card.prepare(programPath: program.path, homebrewRoot: root)
    card.insert(isWii: false)
    XCTAssertEqual(inserted, ["quest.img /apps/quest/quest.dol"])
    let onCard = scratch.root.appendingPathComponent("on-card", isDirectory: true)
    XCTAssertTrue(HomebrewSDCard.Core.live.unpack(work.appendingPathComponent("quest.img"), onCard))
    let files = tree(onCard).files
    XCTAssertEqual(files["apps/quest/quest.dol"], TestDol.unpadded)
    XCTAssertEqual(Set(files.keys), ["apps/quest/quest.dol", "apps/quest/data/levels.bin", "data/levels.bin", "quest/data/levels.bin"])

    // A run that writes nothing leaves the folder as it was installed.
    let installed = tree(root.appendingPathComponent("quest", isDirectory: true))
    card.finish()
    let afterRun = tree(root.appendingPathComponent("quest", isDirectory: true))
    XCTAssertEqual(afterRun.files, installed.files)
    XCTAssertEqual(afterRun.folders, installed.folders)
    XCTAssertEqual(removals, 1)
  }

  func testPackageWhoseProgramTheCoreCannotLoadIsNotInstalled() async {
    let model = await install(program: TestDol.cutShort)
    XCTAssertEqual(model.phase, .failed(HomebrewInstallError.cannotBoot.localizedDescription))
    XCTAssertEqual(model.state, .notInstalled)
    XCTAssertNil(model.programURL)
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("quest").path))
  }
}
