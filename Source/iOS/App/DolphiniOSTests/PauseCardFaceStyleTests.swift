// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS) && DEBUG
import SwiftUI
import XCTest

@testable import iCube

/// The pause tile's SkinKit styles are opt-in: with no preference, with Classic, and with a value this build does
/// not know, `PauseCardFace` must draw the native face. This bundle runs on iOS only, so the render checks cover the
/// touch face; the tvOS face sits in the same branch of `PauseCardFace.body`.
@MainActor
final class PauseCardFaceStyleTests: XCTestCase {
  private static let canvas = CGSize(width: 180, height: 180)
  private static let unknownStyle = "not-a-style"
  private var suiteName = ""
  private var defaults = UserDefaults.standard

  override func setUpWithError() throws {
    suiteName = "PauseCardFaceStyleTests-\(UUID().uuidString)"
    defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: suiteName)
  }

  func test_missingOrUnknownPreference_isClassic() {
    for stored in [nil, "", Self.unknownStyle, "Classic"] {
      XCTAssertEqual(PauseTileStyle.from(stored: stored), .classic, stored ?? "nil")
    }
    for style in PauseTileStyle.allCases {
      XCTAssertEqual(PauseTileStyle.from(stored: style.rawValue), style)
    }
    XCTAssertEqual(PauseTileStyle.allCases.filter { $0.theme == nil }, [.classic])
  }

  func test_classicFallback_drawsTheNativeFace() throws {
    for (name, item, isLead) in Self.tiles {
      let unset = try render(item, isLead: isLead, stored: nil)
      let classic = try render(item, isLead: isLead, stored: PauseTileStyle.classic.rawValue)
      let unknown = try render(item, isLead: isLead, stored: Self.unknownStyle)
      XCTAssertTrue(classic == unset, "\(name): Classic differs from no preference")
      XCTAssertTrue(unknown == unset, "\(name): an unknown preference differs from no preference")
      for style in PauseTileStyle.allCases where style.theme != nil {
        let themed = try render(item, isLead: isLead, stored: style.rawValue)
        XCTAssertFalse(themed == unset, "\(name): \(style.rawValue) drew the native face")
      }
    }
  }

  private static let tiles: [(String, MenuItem, Bool)] = [
    ("lead", MenuItem(id: "resume", title: "Resume", icon: "play.fill", role: .action({})), true),
    ("cell", MenuItem(id: "state", title: "Save State", icon: "square.and.arrow.down", role: .action({}), badge: "Slot 3"), false),
  ]

  /// Rasterises one tile with `ImageRenderer`, which draws the same tree to the same bytes every time
  /// (see `ICubeCardFocusTests`), reading the style from this test's own defaults.
  private func render(_ item: MenuItem, isLead: Bool, stored: String?) throws -> [UInt8] {
    if let stored {
      defaults.set(stored, forKey: PauseTileStyle.key)
    } else {
      defaults.removeObject(forKey: PauseTileStyle.key)
    }
    let renderer = ImageRenderer(content: PauseCardFace(item: item, prominent: isLead, isLead: isLead)
      .frame(width: Self.canvas.width, height: Self.canvas.height)
      .background(Color.black)
      .environment(\.colorScheme, .dark)
      .defaultAppStorage(defaults))
    renderer.scale = 2
    let image = try XCTUnwrap(renderer.cgImage)
    let data = try XCTUnwrap(image.dataProvider?.data as Data?)
    return [UInt8](data)
  }
}
#endif
