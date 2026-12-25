// Common/Swift/MenuKit/ICubeDesign+Color.swift
// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SkinKitWidgets
import SwiftUI
import UIKit

/// The colour roles of spec §2.5. Each is an adaptive `UIColor`, so it follows light and dark mode
/// and tests can resolve either appearance.
enum ICubeColorRole: CaseIterable {
  case accent, rowSurface, selectedFill, hairline, textPrimary, textSecondary, textTertiary, destructive
}

extension ICubeDesign {
  private static let ink = UIColor(red: 0x0A / 255, green: 0x0F / 255, blue: 0x26 / 255, alpha: 1)

  private static func adaptive(light: UIColor, dark: UIColor) -> UIColor {
    UIColor { $0.userInterfaceStyle == .dark ? dark : light }
  }

  private static func hex(_ value: UInt32) -> UIColor {
    UIColor(red: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255, alpha: 1)
  }

  static func uiColor(_ role: ICubeColorRole) -> UIColor {
    let style = PauseTileStyle.from(stored: UserDefaults.standard.string(forKey: PauseTileStyle.key))
    return roleColors[style]?[role] ?? uiColor(role, style: style)
  }

  // Build a role once for each style, including the two resolved palettes.
  // The system can ask a dynamic UIColor for its components on any thread.
  private static let roleColors = Dictionary(uniqueKeysWithValues: PauseTileStyle.allCases.map { style in
    (style, Dictionary(uniqueKeysWithValues: ICubeColorRole.allCases.map { role in
      (role, uiColor(role, style: style))
    }))
  })

  static func uiColor(_ role: ICubeColorRole, style: PauseTileStyle) -> UIColor {
    if let theme = style.theme {
      func resolved(_ scheme: ColorScheme) -> UIColor {
        let palette = theme.resolved(for: scheme)
        switch role {
        case .accent: return UIColor(palette.color(.accent))
        case .rowSurface: return UIColor(palette.color(.surface))
        case .selectedFill: return UIColor(palette.color(.accent)).withAlphaComponent(0.2)
        case .hairline: return UIColor(palette.color(.text)).withAlphaComponent(0.16)
        case .textPrimary: return UIColor(palette.color(.text))
        case .textSecondary: return UIColor(palette.color(.text)).withAlphaComponent(0.75)
        case .textTertiary: return UIColor(palette.color(.text)).withAlphaComponent(0.6)
        case .destructive: return UIColor(palette.color(.destructive))
        }
      }
      return adaptive(light: resolved(.light), dark: resolved(.dark))
    }
    return switch role {
    // The DolphinTint asset: #3F56A4 light, #8EC5F9 dark.
    case .accent: UIColor(resource: .dolphinTint)
    case .rowSurface: adaptive(light: ink.withAlphaComponent(0.05), dark: .white.withAlphaComponent(0.07))
    case .selectedFill: adaptive(light: hex(0x3F56A4).withAlphaComponent(0.2), dark: hex(0x8EC5F9).withAlphaComponent(0.2))
    case .hairline: adaptive(light: ink.withAlphaComponent(0.12), dark: .white.withAlphaComponent(0.10))
    case .textPrimary: adaptive(light: ink, dark: .white)
    case .textSecondary: adaptive(light: ink.withAlphaComponent(0.65), dark: .white.withAlphaComponent(0.70))
    // 50 % light, not the sheet's 45 %: 45 % misses 3:1 (spec Correction 1).
    case .textTertiary: adaptive(light: ink.withAlphaComponent(0.50), dark: .white.withAlphaComponent(0.45))
    case .destructive: .systemRed
    }
  }

  static func color(_ role: ICubeColorRole) -> Color { Color(uiColor: uiColor(role)) }

  /// The running game's platform colour: GameCube indigo, Wii sky blue. Pause tile badges, value chips and
  /// the hero title use it; focus rings stay on `focusGradient` and destructive items stay red.
  static func uiPlatformAccent(_ platform: LibraryPlatformCategory) -> UIColor {
    switch platform {
    case .gameCube: adaptive(light: hex(0x4B3FB0), dark: hex(0x9F92FF))
    case .wii, .wiiWare: adaptive(light: hex(0x0A72B5), dark: hex(0x5CC8F5))
    case .all: uiColor(.accent)
    }
  }

  static func platformAccent(_ platform: LibraryPlatformCategory) -> Color { Color(uiColor: uiPlatformAccent(platform)) }

  /// The room gradient, top-leading → bottom-trailing.
  static let roomStops: [UIColor] = [
    adaptive(light: hex(0xE6EDFA), dark: hex(0x141F38)),
    adaptive(light: hex(0xD6E3FA), dark: hex(0x0A0F26)),
    adaptive(light: hex(0xF5F7FF), dark: hex(0x000000)),
  ]

  /// Focus rings on rows, tiles and rail items (not the card, whose ring is frozen in `ICubeCardArtFocus`).
  static var focusGradient: LinearGradient {
    LinearGradient(colors: [Color(uiColor: .systemCyan), color(.accent), Color(uiColor: .systemPurple)],
                   startPoint: .topLeading, endPoint: .bottomTrailing)
  }

  /// The `title` role's top-down fill (spec §2.5).
  static var titleGradient: LinearGradient {
    LinearGradient(colors: [color(.textPrimary), color(.accent)], startPoint: .top, endPoint: .bottom)
  }
}
