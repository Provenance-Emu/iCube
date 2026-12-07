// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What one paired device may do with this device's library.
enum ICubeLibraryGrant: String, CaseIterable, Sendable {
  /// Copy any shared game without asking.
  case everything
  /// Ask the owner before each copy.
  case askPerGame
  /// Browse nothing and copy nothing.
  case denied
}

/// Library sharing settings, read synchronously and live by the Continuity v2 listener: a change applies to a
/// device's very next request. Grants are keyed by the device's Continuity v2 peer id, so one decision covers
/// iCube, Provenance and iFly on that device.
enum ICubeLibraryGrants {
  /// A newly paired device is asked about per game until the owner chooses otherwise.
  static let defaultGrant = ICubeLibraryGrant.askPerGame
  private static let prefix = "icube.library.v2.grant."

  static var sharesLibrary: Bool {
    UserDefaults.standard.bool(forKey: ContinuityDefaultsKeys.sharesLibrary)
  }

  static func grant(forPeerID pid: String) -> ICubeLibraryGrant {
    explicitGrant(forPeerID: pid) ?? defaultGrant
  }

  static func explicitGrant(forPeerID pid: String) -> ICubeLibraryGrant? {
    UserDefaults.standard.string(forKey: prefix + pid).flatMap(ICubeLibraryGrant.init(rawValue:))
  }

  static func set(_ grant: ICubeLibraryGrant, forPeerID pid: String) {
    UserDefaults.standard.set(grant.rawValue, forKey: prefix + pid)
  }

  static func remove(forPeerID pid: String) {
    UserDefaults.standard.removeObject(forKey: prefix + pid)
  }

  /// Every remembered decision, for the review-and-revoke list.
  static func all() -> [String: ICubeLibraryGrant] {
    var grants: [String: ICubeLibraryGrant] = [:]
    for (key, value) in UserDefaults.standard.dictionaryRepresentation() where key.hasPrefix(prefix) {
      if let raw = value as? String, let grant = ICubeLibraryGrant(rawValue: raw) {
        grants[String(key.dropFirst(prefix.count))] = grant
      }
    }
    return grants
  }

  static func removeAll() {
    for pid in all().keys { remove(forPeerID: pid) }
  }
}
