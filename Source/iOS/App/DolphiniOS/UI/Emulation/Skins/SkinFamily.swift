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

  private static func storageKey(for game: TVGameItem) -> String {
    let ext = URL(fileURLWithPath: game.filePath).pathExtension.lowercased()
    guard !game.gameID.isEmpty, game.gameID != "<unknown>", !["dol", "elf"].contains(ext),
          !ModdedBoot.isModdedPath(game.filePath) else { return game.filePath }
    return "game:" + game.gameID
  }

  static func override(for game: TVGameItem, defaults: UserDefaults = .standard) -> Choice {
    let id = storageKey(for: game)
    var values = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    if id != game.filePath, let previous = values.removeValue(forKey: game.filePath) {
      if values[id] == nil { values[id] = previous }
      defaults.set(values, forKey: key)
    }
    return values[id].flatMap(Choice.init(rawValue:)) ?? .auto
  }

  static func set(_ choice: Choice, for game: TVGameItem, defaults: UserDefaults = .standard) {
    guard choice != override(for: game, defaults: defaults) else { return }
    var values = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    values[storageKey(for: game)] = choice == .auto ? nil : choice.rawValue
    defaults.set(values, forKey: key)
    NotificationCenter.default.post(name: SkinLibrary.didChangeNotification, object: nil)
  }

  static func activeFamily(for game: TVGameItem, enabled: Bool, defaults: UserDefaults = .standard) -> SkinFamily? {
    guard enabled else { return nil }
    switch override(for: game, defaults: defaults) {
    case .auto: return VirtualConsoleFamily.detect(for: game)
    case .none: return nil
    case .nes: return .nes
    case .snes: return .snes
    }
  }
}
#endif
