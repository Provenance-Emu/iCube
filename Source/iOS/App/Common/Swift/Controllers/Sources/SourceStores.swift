// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The user's source pick per Wii Remote and role, one set for every Wii title. A missing entry is
/// Automatic. Stored as JSON under `wii_sources_v1`.
///
/// The first read migrates the older single Pointer Source pick (`wii_pointer_source_override`,
/// Wii Remote 1 only) and removes it.
struct SourceChoiceStore {
  static let defaultsKey = "wii_sources_v1"
  static let legacyPointerOverrideKey = "wii_pointer_source_override"

  var defaults: UserDefaults = .standard

  /// Slot (as text, JSON keys are strings) to role name to choice.
  private typealias Stored = [String: [String: SourceChoice]]

  func choices() -> [Int: [InputRole: SourceChoice]] {
    migrateLegacyOverrideIfNeeded()
    var out: [Int: [InputRole: SourceChoice]] = [:]
    for (slotText, roles) in read() {
      guard let slot = Int(slotText) else { continue }
      for (roleText, choice) in roles {
        guard let role = InputRole(rawValue: roleText) else { continue }
        out[slot, default: [:]][role] = choice
      }
    }
    return out
  }

  func choice(slot: Int, role: InputRole) -> SourceChoice {
    choices()[slot]?[role] ?? .automatic
  }

  /// `.automatic` removes the entry.
  func set(_ choice: SourceChoice, slot: Int, role: InputRole) {
    migrateLegacyOverrideIfNeeded()
    var stored = read()
    var roles = stored[String(slot)] ?? [:]
    roles[role.rawValue] = choice == .automatic ? nil : choice
    stored[String(slot)] = roles.isEmpty ? nil : roles
    write(stored)
  }

  // MARK: Migration

  /// What an old Pointer Source pick becomes for Wii Remote 1's pointer. The old picks named a kind,
  /// not a device; the ones about the pad or the phone on Wii Remote 1 become "this slot's own
  /// device". The kinds the old row never offered (the iOS device gyro, the touch modes, none) were
  /// never honoured and become Automatic.
  static func migrated(legacyKind: String) -> SourceChoice? {
    switch legacyKind {
    case "padGyro": return .source(id: SourceDevice.ownDeviceID, style: .gyro)
    case "padTouchpad": return .source(id: SourceDevice.ownDeviceID, style: .touchDrag)
    case "phoneGyro": return .source(id: SourceDevice.ownDeviceID, style: nil)
    case "remoteGyro": return .source(id: SourceDevice.siriRemoteID, style: .gyro)
    default: return nil
    }
  }

  private func migrateLegacyOverrideIfNeeded() {
    guard let legacy = defaults.string(forKey: Self.legacyPointerOverrideKey) else { return }
    defaults.removeObject(forKey: Self.legacyPointerOverrideKey)
    // A pick made in the new store wins over a leftover old one.
    guard defaults.data(forKey: Self.defaultsKey) == nil, let choice = Self.migrated(legacyKind: legacy) else { return }
    write(["1": [InputRole.pointer.rawValue: choice]])
  }

  // MARK: Storage

  private func read() -> Stored {
    guard let data = defaults.data(forKey: Self.defaultsKey) else { return [:] }
    return (try? JSONDecoder().decode(Stored.self, from: data)) ?? [:]
  }

  private func write(_ stored: Stored) {
    guard !stored.isEmpty, let data = try? JSONEncoder().encode(stored) else {
      defaults.removeObject(forKey: Self.defaultsKey)
      return
    }
    defaults.set(data, forKey: Self.defaultsKey)
  }
}

/// What is remembered about each phone, by its `pid` (`DSUAdvert.pid`): whether it attaches to a
/// player or is one, and whether its on-screen buttons act for the player it is attached to.
struct PhoneRoleStore {
  static let defaultsKey = "wii_phone_roles_v1"

  var defaults: UserDefaults = .standard

  private struct Entry: Codable, Equatable {
    var role: PhoneRole?
    /// nil: the default, on.
    var mirrorButtons: Bool?
  }

  func roles() -> [String: PhoneRole] {
    read().compactMapValues(\.role)
  }

  func role(pid: String) -> PhoneRole? { read()[pid]?.role }

  /// nil forgets the choice: the phone is placed automatically the next time it appears.
  func setRole(_ role: PhoneRole?, pid: String) {
    update(pid) { $0.role = role }
  }

  /// Mirror buttons (project 2's switch): on by default.
  func mirrorsButtons(pid: String) -> Bool { read()[pid]?.mirrorButtons ?? true }

  func setMirrorsButtons(_ enabled: Bool, pid: String) {
    update(pid) { $0.mirrorButtons = enabled ? nil : false }
  }

  private func update(_ pid: String, _ change: (inout Entry) -> Void) {
    var stored = read()
    var entry = stored[pid] ?? Entry()
    change(&entry)
    stored[pid] = entry == Entry() ? nil : entry
    guard !stored.isEmpty, let data = try? JSONEncoder().encode(stored) else {
      defaults.removeObject(forKey: Self.defaultsKey)
      return
    }
    defaults.set(data, forKey: Self.defaultsKey)
  }

  private func read() -> [String: Entry] {
    guard let data = defaults.data(forKey: Self.defaultsKey) else { return [:] }
    return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
  }
}

/// A phone the TV knows by `pid`, as a core device.
struct PhoneDevice: Equatable {
  let pid: String
  /// `DSUClient/<n>/<description>`.
  let qualifier: String
  let name: String
}

/// Which phones are attached to which player right now. Pure.
enum PhoneAttachments {
  /// A remembered attachment holds only while it can work: the phone is connected and holds no Wii
  /// Remote itself, and the target Wii Remote is held by another connected device. Otherwise the
  /// phone is placed afresh (`AssignmentEngine.decide`), so a phone whose player's pad is switched
  /// off can still play by itself.
  static func isValid(
    wiimote: Int, phone qualifier: String, slotDevices: [Int: String], connected: Set<String>, usesDesktopInput: Bool = false
  ) -> Bool {
    guard connected.contains(qualifier), !slotDevices.values.contains(qualifier),
          let target = slotDevices[wiimote], !target.isEmpty, usesDesktopInput || !target.hasPrefix("iOS/") else { return false }
    return connected.contains(target)
  }

  /// Phone qualifier to the 1-based Wii Remote it is attached to. One phone per player: when two
  /// remember the same one, the lowest `pid` has it and the other is placed afresh.
  static func effective(
    phones: [PhoneDevice], roles: [String: PhoneRole], slotDevices: [Int: String], connected: Set<String>,
    usesDesktopInput: Bool = false
  ) -> [String: Int] {
    var out: [String: Int] = [:]
    var taken = Set<Int>()
    for phone in phones.sorted(by: { $0.pid < $1.pid }) {
      guard case .attached(let wiimote) = roles[phone.pid], !taken.contains(wiimote),
            isValid(wiimote: wiimote, phone: phone.qualifier, slotDevices: slotDevices, connected: connected, usesDesktopInput: usesDesktopInput) else { continue }
      taken.insert(wiimote)
      out[phone.qualifier] = wiimote
    }
    return out
  }

  /// `pid` to the connected DSU device its row became. The core names a DSU device after its row's
  /// description (`DSUClient/<n>/<description>`); `owned` is `PhoneControllerService.ownedEntries`.
  static func devices(ownedDescriptions owned: [String: String], names: [String: String] = [:], connected: [String]) -> [PhoneDevice] {
    owned.sorted { $0.key < $1.key }.compactMap { pid, description in
      guard let qualifier = connected.first(where: {
        $0.hasPrefix(SourceDevice.dsuClientPrefix) && SourceDevice.name(fromQualifier: $0) == description
      }) else { return nil }
      return PhoneDevice(pid: pid, qualifier: qualifier, name: names[pid] ?? description)
    }
  }
}
