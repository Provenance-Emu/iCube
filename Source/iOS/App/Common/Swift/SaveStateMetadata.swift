// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The disc and mod a state was taken from. They share a game id, so nothing else tells them apart.
public struct SaveStateBootIdentity: Codable, Hashable, Sendable {
  public var discRevision: Int
  /// nil for the unmodified game.
  public var mod: String?

  public init(discRevision: Int, mod: String? = nil) {
    self.discRevision = discRevision
    self.mod = mod
  }

  static func warning(recorded: Self?, current: Self) -> String? {
    guard let recorded else { return nil }
    if recorded.mod != current.mod { return L("This save state was made with different game mods.") }
    if recorded.discRevision != current.discRevision {
      return L("This save state was made with a different disc revision of the game.")
    }
    return nil
  }

  /// The running game's identity.
  static var running: Self {
    .init(discRevision: TVEmulationBridge.currentDiscRevision(), mod: ModdedBoot.currentModIdentity)
  }

  static func warning(forStateAt url: URL, current: Self) -> String? {
    warning(recorded: SaveStateMetadataStore.read(forStateFile: url)?.bootIdentity, current: current)
  }
}

/// Rich metadata for a save state, persisted as a JSON sidecar next to the
/// state file (e.g. `GALE01.s01.json`). Non-breaking by design: the state
/// binary is untouched and STATE_VERSION is not bumped.
/// See `docs/icube/save-management-adr.md`.
public struct SaveStateMetadata: Codable, Hashable {
  /// Bump when the sidecar shape changes; readers tolerate older versions.
  public static let currentSchemaVersion = 2

  public var schemaVersion: Int
  /// User-editable label. Defaults to a timestamped name on first save.
  public var title: String
  /// Dolphin game ID (e.g. `GALE01`), authoritative from the core.
  public var gameID: String
  /// Human-readable game title, when the frontend has it.
  public var gameTitle: String?
  /// When this state was written.
  public var savedAt: Date
  /// SCM revision of the build that wrote the state, for compatibility display.
  public var scmRevision: String?
  /// Optional in-game play-time context, when available.
  public var playTimeSeconds: Double?
  /// True for the dedicated "resume where I left off" auto-save (`{GameID}.auto`).
  public var isAuto: Bool
  /// Optional for backwards compatibility; absent values mean false.
  public var isQuickSave: Bool?
  /// Optional for backwards compatibility; only validated history entries rotate.
  public var isKept: Bool?
  /// Absent on states saved before it was recorded; those load without a warning.
  public var bootIdentity: SaveStateBootIdentity?

  public init(title: String,
              gameID: String,
              gameTitle: String? = nil,
              savedAt: Date = Date(),
              scmRevision: String? = nil,
              playTimeSeconds: Double? = nil,
              isAuto: Bool = false,
              schemaVersion: Int = SaveStateMetadata.currentSchemaVersion,
              isQuickSave: Bool? = nil,
              isKept: Bool? = nil,
              bootIdentity: SaveStateBootIdentity? = nil) {
    self.schemaVersion = schemaVersion
    self.title = title
    self.gameID = gameID
    self.gameTitle = gameTitle
    self.savedAt = savedAt
    self.scmRevision = scmRevision
    self.playTimeSeconds = playTimeSeconds
    self.isAuto = isAuto
    self.isQuickSave = isQuickSave
    self.isKept = isKept
    self.bootIdentity = bootIdentity
  }
}
