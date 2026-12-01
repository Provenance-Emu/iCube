// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import Foundation

/// The player's changes to which pad button a NES or SNES skin's buttons press (SkinKit#89). Only the differences
/// from the Virtual Console defaults are kept, per family and per target pad, as a JSON string in UserDefaults
/// (`skin_vc_remap`); `SkinInputMap` merges them over its tables. The d-pad and the app actions are not remappable.
struct SkinVirtualConsoleRemap: Equatable {
  static let defaultsKey = "skin_vc_remap"

  /// The skin buttons a player can remap, in the order the settings screen lists them.
  static let buttons = [SkinInputName.a, SkinInputName.b, SkinInputName.x, SkinInputName.y,
                        SkinInputName.l, SkinInputName.r, SkinInputName.start, SkinInputName.select]

  /// `family.rawValue` -> `padKind.rawValue` -> skin button -> target name (see `SkinInputMap.remapTargets`).
  private var entries: [String: [String: [String: String]]] = [:]

  init() {}

  var isEmpty: Bool { entries.isEmpty }

  /// The stored remap, or an empty one when nothing (or something unreadable) is stored.
  static func load(from defaults: UserDefaults = .standard) -> SkinVirtualConsoleRemap {
    SkinVirtualConsoleRemap(json: defaults.string(forKey: defaultsKey))
  }

  /// Decodes the stored string; nil, empty or unreadable JSON is an empty remap.
  init(json: String?) {
    if let data = json?.data(using: .utf8),
       let entries = try? JSONDecoder().decode([String: [String: [String: String]]].self, from: data) {
      self.entries = entries
    }
  }

  static var current: SkinVirtualConsoleRemap { load() }

  /// The stored form: sorted-key JSON, or an empty string when nothing differs from the defaults.
  var json: String {
    guard !entries.isEmpty else { return "" }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return (try? encoder.encode(entries)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
  }

  func save(to defaults: UserDefaults = .standard) {
    let stored = json
    if stored.isEmpty {
      defaults.removeObject(forKey: Self.defaultsKey)
    } else {
      defaults.set(stored, forKey: Self.defaultsKey)
    }
  }

  /// "Reset to Virtual Console defaults": forgets every remap, for every family and pad.
  static func reset(in defaults: UserDefaults = .standard) {
    defaults.removeObject(forKey: defaultsKey)
  }

  /// The button -> target changes for one family on one pad. Other families and other pads are untouched.
  func overrides(family: SkinFamily, padKind: TouchOverlayPadKind) -> [String: String] {
    entries[family.rawValue]?[padKind.rawValue] ?? [:]
  }

  /// The target a button presses: the player's choice, else the Virtual Console default; nil when the family has no such button.
  func target(for button: String, family: SkinFamily, padKind: TouchOverlayPadKind) -> String? {
    guard let fallback = SkinInputMap.defaultTarget(for: button, family: family, padKind: padKind) else { return nil }
    guard let override = overrides(family: family, padKind: padKind)[button],
          SkinInputMap.remapTargets(padKind: padKind).contains(where: { $0.name == override }) else { return fallback }
    return override
  }

  /// Presses `target` for `button`. Choosing the default drops the entry, so a reset state stores nothing.
  mutating func set(_ target: String, for button: String, family: SkinFamily, padKind: TouchOverlayPadKind) {
    let isDefault = target == SkinInputMap.defaultTarget(for: button, family: family, padKind: padKind)
    var forPad = entries[family.rawValue]?[padKind.rawValue] ?? [:]
    forPad[button] = isDefault ? nil : target
    var forFamily = entries[family.rawValue] ?? [:]
    forFamily[padKind.rawValue] = forPad.isEmpty ? nil : forPad
    entries[family.rawValue] = forFamily.isEmpty ? nil : forFamily
  }

  /// Forgets the changes for one family on one pad.
  mutating func reset(family: SkinFamily, padKind: TouchOverlayPadKind) {
    var forFamily = entries[family.rawValue] ?? [:]
    forFamily[padKind.rawValue] = nil
    entries[family.rawValue] = forFamily.isEmpty ? nil : forFamily
  }
}
#endif
