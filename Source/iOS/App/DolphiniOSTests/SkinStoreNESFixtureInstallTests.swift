// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import SkinCatalogKit
import SkinKitManager
import XCTest
import Zip
@testable import iCube

/// A catalog NES skin through iCube's real installer (`SkinStoreInstaller.iCube`), with only the network stubbed
/// (SkinKit#87). `SampleNES.deltaskin` is the skins repo's generated `sample-nes` fixture, the same one SkinKit's
/// `SampleNESFixtureTests` decodes; the install step, record and library are the app's own.
@MainActor
final class SkinStoreNESFixtureInstallTests: XCTestCase {
  /// Copies the zipped fixture to the destination instead of fetching it.
  private struct ArchiveDownloader: SkinStoreDownloading {
    let source: URL

    func download(from _: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
      progress(1)
      try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
      try FileManager.default.copyItem(at: source, to: destination)
    }
  }

  private static let nesIdentifier = "com.provenance-emu.sample.nes"
  private static let gameCubeIdentifier = "com.joemattiello.icube.testcube"

  private var scratch: URL!
  private var root: URL { scratch.appendingPathComponent("Skins", isDirectory: true) }

  override func setUpWithError() throws {
    scratch = FileManager.default.temporaryDirectory.appendingPathComponent("SkinStoreNESFixtureInstallTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: scratch)
  }

  /// Zips a fixture folder into a `.deltaskin` archive, the form the catalog serves.
  private func archive(_ name: String) throws -> URL {
    let folder = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "deltaskin", subdirectory: "Skins"))
    let archive = scratch.appendingPathComponent("\(name)-archive.deltaskin")
    try Zip.zipFiles(paths: FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil),
                     zipFilePath: archive, password: nil, progress: nil)
    return archive
  }

  private func entry(id: String, name: String, system: String) throws -> SkinCatalogEntry {
    try SkinCatalogEntry(id: id, name: name, systems: [system], downloadURL: XCTUnwrap(URL(string: "https://example.com/\(id).deltaskin")))
  }

  private func install(_ skin: SkinCatalogEntry, fixture: String, library: SkinLibrary,
                       record: SkinStoreInstalledRecord) async throws -> SkinStoreInstaller {
    let installer = SkinStoreInstaller.iCube(library: library, record: record, downloader: ArchiveDownloader(source: try archive(fixture)))
    await installer.install(skin)
    return installer
  }

  func testCatalogNESSkinInstallsAndDecodesAsNES() async throws {
    let record = SkinStoreInstalledRecord.iCube(rootURL: root)
    let library = SkinLibrary(rootURL: root)
    let nes = try entry(id: "catalog-sample-nes", name: "Sample NES", system: "nes")

    let installer = try await install(nes, fixture: "SampleNES", library: library, record: record)

    XCTAssertEqual(installer.state(for: nes), .installed)
    XCTAssertEqual(record.load(), ["catalog-sample-nes": Self.nesIdentifier], "recorded under the catalog id, with the skin's own identifier")

    // A fresh library over the same folder is what the next launch sees.
    let skin = try XCTUnwrap(SkinLibrary(rootURL: root).skins.first)
    XCTAssertEqual(skin.id, Self.nesIdentifier, "the NES shelf installs as-is, with no -gamecube retarget")
    XCTAssertEqual(skin.gameType, .nes)
    XCTAssertEqual(SkinFamily(gameType: skin.gameType), .nes)
    XCTAssertEqual(skin.gameType.padKinds, [.gameCube, .wiiClassic, .wiiRemoteSideways])
  }

  func testInstalledNESSkinIsOfferedOnItsPadsAndSelectableInTheNESFamily() async throws {
    let library = SkinLibrary(rootURL: root)
    let nes = try entry(id: "catalog-sample-nes", name: "Sample NES", system: "nes")
    _ = try await install(nes, fixture: "SampleNES", library: library, record: .iCube(rootURL: root))
    let skin = try XCTUnwrap(library.skins.first)

    // The picker lists a family's skins per pad kind with this same filter.
    for padKind in TouchOverlayPadKind.allCases {
      let offered = library.skins.contains { SkinFamily(gameType: $0.gameType) == .nes && $0.gameType.padKinds.contains(padKind) }
      XCTAssertEqual(offered, [.gameCube, .wiiClassic, .wiiRemoteSideways].contains(padKind), "\(padKind)")
    }

    for padKind in [TouchOverlayPadKind.gameCube, .wiiClassic, .wiiRemoteSideways] {
      library.select(skin, for: padKind, orientation: .landscape, family: .nes)
      XCTAssertEqual(library.selectedSkin(for: padKind, orientation: .landscape, family: .nes)?.id, skin.id, "\(padKind)")
      XCTAssertNil(library.selectedSkin(for: padKind, orientation: .landscape), "never in the GameCube/Wii default slot")
      XCTAssertNil(library.selectedSkin(for: padKind, orientation: .landscape, family: .snes), "\(padKind)")
    }
    library.select(skin, for: .wiiRemote, orientation: .landscape, family: .nes)
    XCTAssertNil(library.selectedSkin(for: .wiiRemote, orientation: .landscape, family: .nes), "an upright Wii Remote is not a VC NES pad")
    library.select(skin, for: .gameCube, orientation: .landscape)
    XCTAssertNil(library.selectedSkin(for: .gameCube, orientation: .landscape), "an NES skin is refused in the default slot")
  }

  func testGameCubeSkinIsUnaffectedByAnInstalledNESSkin() async throws {
    let library = SkinLibrary(rootURL: root)
    let record = SkinStoreInstalledRecord.iCube(rootURL: root)
    let nes = try entry(id: "catalog-sample-nes", name: "Sample NES", system: "nes")
    let gameCube = try entry(id: "catalog-testcube", name: "Test Cube", system: "gamecube")

    _ = try await install(nes, fixture: "SampleNES", library: library, record: record)
    let installer = try await install(gameCube, fixture: "TestCube", library: library, record: record)

    XCTAssertEqual(installer.state(for: gameCube), .installed)
    XCTAssertEqual(record.load(), ["catalog-sample-nes": Self.nesIdentifier, "catalog-testcube": Self.gameCubeIdentifier])
    let reloaded = SkinLibrary(rootURL: root)
    let cube = try XCTUnwrap(reloaded.skins.first { $0.id == Self.gameCubeIdentifier })
    XCTAssertEqual(cube.gameType, .gameCube)
    XCTAssertEqual(cube.gameType.padKinds, [.gameCube])
    XCTAssertNil(SkinFamily(gameType: cube.gameType), "a GameCube skin has no Virtual Console family")
    XCTAssertEqual(try XCTUnwrap(reloaded.skins.first { $0.id == Self.nesIdentifier }).gameType, .nes)

    reloaded.select(cube, for: .gameCube, orientation: .portrait)
    XCTAssertEqual(reloaded.selectedSkin(for: .gameCube, orientation: .portrait)?.id, Self.gameCubeIdentifier)
    XCTAssertNil(reloaded.selectedSkin(for: .gameCube, orientation: .portrait, family: .nes), "the NES slot stays empty")
  }
}
#endif
