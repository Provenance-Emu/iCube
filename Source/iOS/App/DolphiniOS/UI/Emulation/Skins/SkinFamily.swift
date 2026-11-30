// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import Foundation

enum SkinFamily: String, CaseIterable {
  case nes, snes

  init?(gameType: SkinGameType) {
    switch gameType {
    case .nes: self = .nes
    case .snes: self = .snes
    default: return nil
    }
  }

  var title: String {
    switch self {
    case .nes: return L("NES")
    case .snes: return L("SNES")
    }
  }
}

enum VirtualConsoleFamily {
  static let enabledKey = "skin_virtual_console_enabled"

  static func detect(for item: TVGameItem) -> SkinFamily? {
    guard item.platform == DiscIOPlatform.wiiWAD.rawValue ||
            URL(fileURLWithPath: item.filePath).pathExtension.lowercased() == "wad" else { return nil }
    switch item.gameID.first {
    case "F": return .nes
    case "J": return .snes
    default: return nil
    }
  }
}

@MainActor
enum SkinFamilyOverrideStore {
  enum Choice: String, CaseIterable {
    case auto, none, nes, snes

    var title: String {
      switch self {
      case .auto: return L("Auto")
      case .none: return L("GameCube or Wii")
      case .nes: return SkinFamily.nes.title
      case .snes: return SkinFamily.snes.title
      }
    }
  }

  private static let key = "skin_family_overrides"

  static func override(for filePath: String, defaults: UserDefaults = .standard) -> Choice {
    let value = defaults.dictionary(forKey: key)?[filePath] as? String
    return value.flatMap(Choice.init(rawValue:)) ?? .auto
  }

  static func set(_ choice: Choice, forFilePath path: String, defaults: UserDefaults = .standard) {
    guard choice != override(for: path, defaults: defaults) else { return }
    var values = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    values[path] = choice == .auto ? nil : choice.rawValue
    defaults.set(values, forKey: key)
    NotificationCenter.default.post(name: SkinLibrary.didChangeNotification, object: nil)
  }

  static func activeFamily(for game: TVGameItem, enabled: Bool, defaults: UserDefaults = .standard) -> SkinFamily? {
    guard enabled else { return nil }
    switch override(for: game.filePath, defaults: defaults) {
    case .auto: return VirtualConsoleFamily.detect(for: game)
    case .none: return nil
    case .nes: return .nes
    case .snes: return .snes
    }
  }
}
#endif
