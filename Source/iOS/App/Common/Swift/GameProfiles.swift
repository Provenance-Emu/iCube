import Foundation
import PVCloudSync

private let fileLog = ICubeLog.logger("GameProfiles")

struct GameProfile: Codable {
  var shaderPresetPath: String?
  var irMode: Int?
  var widescreenHack: Bool?
  var touchOpacity: Float?
  var wiimoteIRSensitivity: Int?
  var wiimoteTouchIRMode: Int?
  var shaderPreviewName: String?
  /// When true, this title is never offered to devices browsing this one's
  /// library over Nearby Sharing — absent from the served catalog, and a 404
  /// on the manifest, artwork and file routes even when asked for by name.
  ///
  /// Optional, and nil means "shared", so the field is backward-compatible
  /// with every `game_profiles.json` written before it existed: the decoder
  /// simply finds no key and leaves it nil. Do not give it a non-optional
  /// default — that would make old files fail to decode and silently wipe
  /// everybody's per-game settings.
  ///
  /// It rides in `GameProfile` rather than in its own store because this is
  /// already the per-game keyed-by-GameID record, and a second parallel store
  /// would be one more thing to keep in sync with profile deletion.
  var excludedFromNearbySharing: Bool?
  /// When this profile was last saved. Optional so every `game_profiles.json`
  /// written before it existed still decodes. iCloud sync merges this file per
  /// game and keeps the entry with the newer stamp; an unstamped entry counts
  /// as oldest. Set by `GameProfiles` on every write — never by hand.
  var updatedAt: Date?
  /// A stamped empty record carries an explicit reset through keyed LWW merge.
  /// Optional for compatibility with profiles written before reset convergence.
  var isReset: Bool?
}

final class GameProfiles {
  static let shared = GameProfiles()

  private let fileURLOverride: URL?
  private var profiles: [String: GameProfile] = [:] // GameID -> profile

  init(fileURL: URL? = nil) {
    fileURLOverride = fileURL
    load()
  }

  private func profilesFileURL() -> URL? {
    if let fileURLOverride { return fileURLOverride }
    let base = UserFolderUtil.getUserFolder()
    let dir = URL(fileURLWithPath: base).appendingPathComponent("Profiles", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("game_profiles.json")
  }

  private func load() {
    LibraryStateStore.withFileAccess { loadLatestLocked() }
  }

  /// Caller holds the shared document lock, also used by the scanner commit.
  /// Adopt disk edits without discarding more recent unsaved memory on reload.
  private func loadLatestLocked() {
    guard let url = profilesFileURL(), FileManager.default.fileExists(atPath: url.path) else { return }
    do {
      let disk = try Data(contentsOf: url)
      let memory = try JSONEncoder().encode(profiles)
      let merged = try KeyedTimestampDocumentMerger(timestampKey: "updatedAt").merge(local: memory, remote: disk)
      profiles = try JSONDecoder().decode([String: GameProfile].self, from: merged)
    } catch {
      fileLog.error("[Profiles] Failed to load: \(String(describing: error))")
    }
  }

  private func saveLocked() {
    guard let url = profilesFileURL() else { return }
    do {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      try encoder.encode(profiles).write(to: url, options: .atomic)
    } catch {
      fileLog.error("[Profiles] Failed to save: \(String(describing: error))")
    }
  }

  func save() {
    LibraryStateStore.withFileAccess {
      loadLatestLocked()
      saveLocked()
    }
  }

  func hasSavedProfile(for gameID: String) -> Bool {
    LibraryStateStore.withFileAccess { profiles[gameID] != nil && profiles[gameID]?.isReset != true }
  }

  func profile(for gameID: String) -> GameProfile? {
    LibraryStateStore.withFileAccess {
      if let saved = profiles[gameID], saved.isReset != true { return saved }
      return recommendedProfile(for: gameID)
    }
  }

  private func nextStamp(for gameID: String) -> Date {
    max(Date(), profiles[gameID]?.updatedAt?.addingTimeInterval(0.001) ?? .distantPast)
  }

  func setProfile(_ profile: GameProfile, for gameID: String) {
    LibraryStateStore.withFileAccess {
      loadLatestLocked()
      var stamped = profile
      // Graphics snapshots do not own the user's sharing decision.
      if stamped.excludedFromNearbySharing == nil {
        stamped.excludedFromNearbySharing = profiles[gameID]?.excludedFromNearbySharing
      }
      stamped.updatedAt = nextStamp(for: gameID)
      stamped.isReset = nil
      profiles[gameID] = stamped
      saveLocked()
    }
  }

  /// Adopt a sync commit while retaining more recent local records.
  func reloadAfterSync() {
    LibraryStateStore.withFileAccess {
      loadLatestLocked()
      saveLocked()
    }
  }

  // MARK: - Nearby Sharing exclusion

  /// Whether this title is withheld from devices browsing this one's library.
  ///
  /// Reads the **stored** profile only, deliberately bypassing
  /// `profile(for:)`'s recommended-profile fallback: a curated recommendation
  /// is about how a game runs, and must never be able to decide what leaves
  /// the device. Absent means shared, which is the right default for a feature
  /// the user has to opt into at the device level anyway.
  func isExcludedFromNearbySharing(gameID: String) -> Bool {
    guard !gameID.isEmpty else { return false }
    return LibraryStateStore.withFileAccess { profiles[gameID]?.excludedFromNearbySharing == true }
  }

  /// Sets (or clears) the exclusion, preserving every other profile field.
  ///
  /// Storing `nil` rather than `false` when re-including keeps
  /// `game_profiles.json` free of entries that say nothing — a game the user
  /// toggled twice should leave no trace.
  func setExcludedFromNearbySharing(_ excluded: Bool, forGameID gameID: String) {
    guard !gameID.isEmpty else { return }
    LibraryStateStore.withFileAccess {
      loadLatestLocked()
      var profile = profiles[gameID] ?? GameProfile()
      profile.excludedFromNearbySharing = excluded ? true : nil
      profile.updatedAt = nextStamp(for: gameID)
      profiles[gameID] = profile
      saveLocked()
    }
  }

  /// Every GameID the user has excluded. Backs the review list in Settings, so
  /// an exclusion made from a long-press months ago is still findable.
  func excludedFromNearbySharingGameIDs() -> [String] {
    LibraryStateStore.withFileAccess {
      profiles.filter { $0.value.excludedFromNearbySharing == true }.keys.sorted()
    }
  }

  func clearProfile(for gameID: String) {
    // The Nearby Sharing exclusion survives a profile reset. Everything else
    // here is about how the game RUNS and resetting it is harmless; the
    // exclusion is about what leaves the device, and silently re-sharing a
    // game because the user reset its graphics settings is not a trade they
    // agreed to.
    LibraryStateStore.withFileAccess {
      loadLatestLocked()
      let wasExcluded = profiles[gameID]?.excludedFromNearbySharing
      var reset = GameProfile()
      reset.updatedAt = nextStamp(for: gameID)
      reset.isReset = true
      reset.excludedFromNearbySharing = wasExcluded == true ? true : nil
      profiles[gameID] = reset
      saveLocked()
    }
    // Reset runtime-affecting settings to defaults that won’t surprise the user
    // Do not change global user prefs except those we might have overridden
    DOLConfigBridge.setGfxWidescreenHack(false)
    // Clear shader preset to None and notify so UI/backend can refresh
    UserDefaults.standard.removeObject(forKey: "shader_preset_path")
    NotificationCenter.default.post(name: Notification.Name("DOLShaderSettingsDidChange"), object: nil)
  }

  /// Builds a profile from the current global settings the user has configured
  func buildProfileFromCurrentSettings() -> GameProfile {
    let widescreen = DOLConfigBridge.gfxWidescreenHack()
    let ir = DOLConfigBridge.mainTouchPadIRMode()
    #if os(iOS)
    let opacity = DOLConfigBridge.mainTouchPadOpacity()
    #else
    let opacity: Float? = nil
    #endif
    let preset = UserDefaults.standard.string(forKey: "shader_preset_path")
    // Attempt to capture current Wii IR sensitivity if available
    let wiimoteSens = DOLConfigBridge.sysconfSensorBarSensitivity()
    return GameProfile(
      shaderPresetPath: preset,
      irMode: ir,
      widescreenHack: widescreen,
      touchOpacity: opacity,
      wiimoteIRSensitivity: wiimoteSens,
      wiimoteTouchIRMode: ir,
      shaderPreviewName: preset?.split(separator: "/").last.map(String.init)
    )
  }

  /// Saves the current settings snapshot as this game's profile
  func saveCurrentSettings(asProfileFor gameID: String) {
    let snap = buildProfileFromCurrentSettings()
    setProfile(snap, for: gameID)
  }

  /// Pre-boot part of a per-game profile: only app-side preferences. Dolphin config values are
  /// applied by `applyRuntimeOverrides(for:)` once the title is running, into the CurrentRun
  /// layer. Writing them here went through `SetBaseOrCurrent`, which lands in the persisted Base
  /// config before a boot (no CurrentRun layer yet) — one game's profile silently became every
  /// other game's global setting, with nothing ever restoring the previous values.
  func applyProfileIfAvailable(for item: TVGameItem) {
    if UserDefaults.standard.object(forKey: "profiles_enabled") as? Bool == false { return }
    let gameID = item.gameID
    guard let profile = profile(for: gameID) else { return }
    // A title is already running (Properties sheet from the pause menu): apply live.
    if TVEmulationBridge.isRunning() {
      applyConfigOverrides(profile)
    }
    // Shader preset intent
    if let preset = profile.shaderPresetPath {
      let current = UserDefaults.standard.string(forKey: "shader_preset_path")
      if current != preset {
        UserDefaults.standard.set(preset, forKey: "shader_preset_path")
        NotificationCenter.default.post(name: Notification.Name("DOLShaderSettingsDidChange"), object: nil)
      }
    }
  }

  /// Runtime part of a per-game profile. Call once the title is running (emulation-did-start):
  /// BootManager clears the CurrentRun layer at boot, so these must be written after it, and
  /// they vanish with the title instead of leaking into the global config.
  func applyRuntimeOverrides(for item: TVGameItem) {
    if UserDefaults.standard.object(forKey: "profiles_enabled") as? Bool == false { return }
    guard let profile = profile(for: item.gameID) else { return }
    applyConfigOverrides(profile)
  }

  private func applyConfigOverrides(_ profile: GameProfile) {
    if let ws = profile.widescreenHack, ws != DOLConfigBridge.gfxWidescreenHack() {
      DOLConfigBridge.setCurrentRunGfxWidescreenHack(ws)
    }
    // Per-game Wii touch IR mode (the legacy `irMode` field applies when the new one is unset)
    let irOverride = profile.wiimoteTouchIRMode ?? profile.irMode
    if let mode = irOverride, mode >= 0, mode != DOLConfigBridge.mainTouchPadIRMode() {
      // Through PointerModeController so the live touch pad follows the per-game mode
      // (`.DOLPointerModeDidChange`). Every caller runs on the main queue: EmulationScreen's
      // `addObserver(queue: .main)` blocks and view actions.
      MainActor.assumeIsolated { PointerModeController.shared.setCurrentRun(rawValue: mode) }
    }
    if let sens = profile.wiimoteIRSensitivity, sens != DOLConfigBridge.sysconfSensorBarSensitivity() {
      DOLConfigBridge.setCurrentRunSysconfSensorBarSensitivity(sens)
    }
    if let opacity = profile.touchOpacity, fabsf(opacity - DOLConfigBridge.mainTouchPadOpacity()) > 0.001 {
      DOLConfigBridge.setCurrentRunMainTouchPadOpacity(opacity)
    }
  }

  // Optional: derive a simple diff
  func diffCurrentSettings(from profile: GameProfile) -> [(String, String, String)] {
    var rows: [(String, String, String)] = []
    // widescreen
    let wsNow = DOLConfigBridge.gfxWidescreenHack()
    if let ws = profile.widescreenHack, ws != wsNow { rows.append((L("Widescreen Hack"), ws ? L("On") : L("Off"), wsNow ? L("On") : L("Off"))) }
    // pointer mode
    let irNow = DOLConfigBridge.mainTouchPadIRMode()
    if let ir = profile.wiimoteTouchIRMode ?? profile.irMode, ir != irNow {
      rows.append((L("Pointer"), Self.pointerModeTitle(ir), Self.pointerModeTitle(irNow)))
    }
    // sensor bar sensitivity
    let sensNow = DOLConfigBridge.sysconfSensorBarSensitivity()
    if let s = profile.wiimoteIRSensitivity, s != sensNow { rows.append((L("Sensor Bar Sensitivity"), String(s), String(sensNow))) }
    // opacity
    #if os(iOS)
    let opNow = DOLConfigBridge.mainTouchPadOpacity()
    if let op = profile.touchOpacity, fabsf(op - opNow) > 0.001 {
      rows.append((L("On-Screen Controls Opacity"), String(format: "%.2f", op), String(format: "%.2f", opNow)))
    }
    #endif
    // shader
    let presetNow = UserDefaults.standard.string(forKey: "shader_preset_path") ?? "-"
    if let pr = profile.shaderPresetPath, pr != presetNow { rows.append((L("Shader Preset"), (pr as NSString).lastPathComponent, (presetNow as NSString).lastPathComponent)) }
    return rows
  }

  /// `PointerMode`'s title for a raw `MAIN_TOUCH_PAD_IR_MODE` value; an unknown value shows as the number.
  private static func pointerModeTitle(_ raw: Int) -> String {
    PointerMode(rawValue: raw)?.title ?? String(raw)
  }

  // Stub for curated recommendations; currently unused.
  private func recommendedProfile(for gameID: String) -> GameProfile? {
    // If we add curated per-title presets, return them here. Returning nil hides any effect.
    return nil
  }
}
