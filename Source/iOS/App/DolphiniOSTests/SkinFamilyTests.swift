// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS) && DEBUG
import XCTest
@testable import iCube

@MainActor
final class SkinFamilyTests: XCTestCase {
  func testOnlyWADsWithRecognizedIDsDetectAsVirtualConsole() {
    let wad = DiscIOPlatform.wiiWAD.rawValue
    let disc = DiscIOPlatform.gameCubeDisc.rawValue
    XCTAssertEqual(VirtualConsoleFamily.detect(for: game("FABE", platform: wad)), .nes)
    XCTAssertEqual(VirtualConsoleFamily.detect(for: game("JABE", platform: wad)), .snes)
    XCTAssertNil(VirtualConsoleFamily.detect(for: game("WABE", platform: wad)))
    XCTAssertNil(VirtualConsoleFamily.detect(for: game("GABE01", platform: disc)))
    XCTAssertNil(VirtualConsoleFamily.detect(for: game("FABE01", platform: disc)))
    XCTAssertNil(VirtualConsoleFamily.detect(for: game("", platform: disc, path: "/empty.wad")))
    XCTAssertEqual(VirtualConsoleFamily.detect(for: game("JABE", platform: disc, path: "/snes.WAD")), .snes)
  }

  func testOverridesArePerGameAndOnlyApplyWhenEnabled() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let wad = DiscIOPlatform.wiiWAD.rawValue
    let nes = game("FABE", platform: wad, path: "/nes.wad")
    let wiiWare = game("WABE", platform: wad, path: "/wiiware.wad")
    XCTAssertEqual(SkinFamilyOverrideStore.activeFamily(for: nes, enabled: true, defaults: defaults), .nes)
    SkinFamilyOverrideStore.set(.nes, for: wiiWare, defaults: defaults)
    XCTAssertEqual(SkinFamilyOverrideStore.activeFamily(for: wiiWare, enabled: true, defaults: defaults), .nes)
    let moved = game("WABE", platform: wad, path: "/moved.wad")
    XCTAssertEqual(SkinFamilyOverrideStore.activeFamily(for: moved, enabled: true, defaults: defaults), .nes)
    XCTAssertNil(SkinFamilyOverrideStore.activeFamily(for: wiiWare, enabled: false, defaults: defaults))
    SkinFamilyOverrideStore.set(.none, for: nes, defaults: defaults)
    XCTAssertNil(SkinFamilyOverrideStore.activeFamily(for: nes, enabled: true, defaults: defaults))
    XCTAssertEqual(SkinFamilyOverrideStore.activeFamily(for: wiiWare, enabled: true, defaults: defaults), .nes)
    SkinFamilyOverrideStore.set(.auto, for: nes, defaults: defaults)
    XCTAssertEqual(SkinFamilyOverrideStore.activeFamily(for: nes, enabled: true, defaults: defaults), .nes)
  }

  private func game(_ id: String, platform: Int, path: String = "/test.bin") -> TVGameItem {
    let item = TVGameItem(demoTitle: "Skin Test", gameID: id, platform: platform,
                          maker: "Test", countryName: "USA", fileSize: 3, accentHue: 0.1)
    item.setValue(path, forKey: "filePath")
    return item
  }
}
#endif
