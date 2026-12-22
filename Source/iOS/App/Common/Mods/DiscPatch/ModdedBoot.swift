// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation

/// Tells a boot of a modded disc from a boot of the pristine game.
///
/// Dolphin names save-state slots by game ID and a patched disc keeps its base game's ID, so a modded
/// run shares `{GameID}.auto` with the vanilla game. That file is the "resume where I left off" state:
/// loading it into a patched disc, or overwriting the vanilla one from it, corrupts a run in both
/// directions. A modded boot therefore has no auto-state at all: `TVEmulationBridge.autoStateFilePath`
/// returns nil for it, which skips both the save in `stop` and the load in `SaveStateService`. Manual
/// slots stay shared on purpose.
///
/// A boot is modded by where its file lives, so nothing has to be remembered per game and every way
/// of starting one (library tile, "Apply Patch…" run, Siri, a later launch of a saved copy) agrees:
///   - `<User>/Cache/PatchedDiscs/`: a cached patched disc (disc patching, "this run");
///   - `<Software>/Patched/`: a patched copy saved to the library (disc patching, "copy");
///   - any `.json` file: a Dolphin mod descriptor (Riivolution), which boots a base disc plus patches
///     without a file of its own. The Riivolution flow shares this helper.
@objc(DOLModdedBoot)
final class ModdedBoot: NSObject {
  private static let descriptorExtension = "json"

  /// True when `path` is a modded boot target. Symlinks are resolved on both sides (`/var` against
  /// `/private/var`) and folders are compared whole component by whole component, so `Patched` does
  /// not claim `PatchedX`.
  static func isModded(path: String, patchedDiscsDirectory: String, patchedSoftwareDirectory: String) -> Bool {
    if URL(fileURLWithPath: path).pathExtension.lowercased() == descriptorExtension { return true }
    let target = components(of: path)
    return [patchedDiscsDirectory, patchedSoftwareDirectory].contains { folder in
      let prefix = components(of: folder)
      return target.count > prefix.count && target.starts(with: prefix)
    }
  }

  /// `resolvingSymlinksInPath` drops `/private` only from paths it could resolve, so a path that does not
  /// exist yet would come out as `/private/var/...` on one side and `/var/...` on the other.
  private static func components(of path: String) -> [String] {
    var resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardized.path
    if resolved.hasPrefix(privatePrefix + "/") { resolved.removeFirst(privatePrefix.count) }
    return URL(fileURLWithPath: resolved).pathComponents
  }

  private static let privatePrefix = "/private"

  /// `isModded(path:...)` against the app's real folders.
  @objc static func isModdedPath(_ path: String) -> Bool {
    guard let directories = DiscPatchDirectories.live else {
      return URL(fileURLWithPath: path).pathExtension.lowercased() == descriptorExtension
    }
    return isModded(path: path,
                    patchedDiscsDirectory: directories.patchedDiscs.path,
                    patchedSoftwareDirectory: directories.patchedSoftware.path)
  }

  /// A name for the mod a boot path applies, or nil for the unmodified game. Holds no absolute path.
  static func modIdentity(path: String, patchedDiscsDirectory: String, patchedSoftwareDirectory: String) -> String? {
    let url = URL(fileURLWithPath: path)
    if url.pathExtension.lowercased() == descriptorExtension { return descriptorIdentity(url) }
    let target = components(of: path)
    func isInside(_ folder: String) -> Bool {
      let prefix = components(of: folder)
      return target.count > prefix.count && target.starts(with: prefix)
    }
    // `PatchedDiscs/<cache key>/Patched.iso`
    if isInside(patchedDiscsDirectory) { return "patch:" + url.deletingLastPathComponent().lastPathComponent }
    if isInside(patchedSoftwareDirectory) { return "copy:" + url.lastPathComponent }
    return nil
  }

  /// The part of a GameMod descriptor that changes the game. Its paths are relative to wherever the
  /// descriptor was written, so only the patch file's name takes part.
  private struct Descriptor: Decodable {
    struct Riivolution: Decodable { var patches: [Patch]? }
    struct Patch: Decodable {
      var xml: String
      var options: [Option]?
    }

    struct Option: Decodable {
      var section: String?
      var id: String?
      var name: String?
      var choice: Int?
      enum CodingKeys: String, CodingKey {
        case section = "section-name", id = "option-id", name = "option-name", choice
      }
    }

    var riivolution: Riivolution?
  }

  private static func descriptorIdentity(_ url: URL) -> String {
    guard let data = try? Data(contentsOf: url),
          let descriptor = try? JSONDecoder().decode(Descriptor.self, from: data) else { return "mod:unreadable" }
    let lines = (descriptor.riivolution?.patches ?? []).flatMap { patch -> [String] in
      let pack = URL(fileURLWithPath: patch.xml).lastPathComponent
      // The XML's text catches an updated pack, or another with the same name. Files it pulls in do not count.
      let xml = URL(fileURLWithPath: patch.xml, relativeTo: url.deletingLastPathComponent())
      let content = (try? Data(contentsOf: xml)).map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
      // Every patch and listed option counts: a choice of 0 turns off what the XML may default to on.
      let options = (patch.options ?? []).map {
        "\(pack)|\($0.section ?? "")|\($0.id ?? $0.name ?? "")|\($0.choice ?? 0)"
      }
      // Patches keep the descriptor's order: a later one wins an address both write.
      return ["\(pack)|\(content ?? "")"] + options.sorted()
    }
    let digest = SHA256.hash(data: Data(lines.joined(separator: "\n").utf8))
    return "riivolution:" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  // MARK: - The running boot

  private static let lock = NSLock()
  private static var bootPath: String?
  private static var bootModIdentity: String?

  /// Called by the emulation loop when a boot starts. `nil` for boots without a file (the GameCube menu).
  @objc(beginBootAtPath:)
  static func beginBoot(atPath path: String?) {
    // Read now: the descriptor is what this boot applies, whatever happens to the file later.
    let identity = path.flatMap { path in
      DiscPatchDirectories.live.flatMap {
        modIdentity(path: path, patchedDiscsDirectory: $0.patchedDiscs.path, patchedSoftwareDirectory: $0.patchedSoftware.path)
      }
    }
    lock.lock()
    bootPath = path
    bootModIdentity = identity
    lock.unlock()
  }

  /// Called by the emulation loop when the run ends.
  @objc static func endBoot() {
    lock.lock()
    bootPath = nil
    bootModIdentity = nil
    lock.unlock()
  }

  /// `modIdentity` of the running boot.
  @objc static var currentModIdentity: String? {
    lock.lock()
    defer { lock.unlock() }
    return bootModIdentity
  }

  /// True while the running boot is a modded one.
  @objc static var isCurrentBootModded: Bool {
    lock.lock()
    let path = bootPath
    lock.unlock()
    return path.map(isModdedPath) ?? false
  }
}

extension DiscPatchDirectories {
  /// The app's real folders; nil until Dolphin's user directory exists.
  static var live: DiscPatchDirectories? {
    guard let user = DolphinPaths.userDirectoryURL() else { return nil }
    return DiscPatchDirectories(user: user, software: URL(fileURLWithPath: UserFolderUtil.getSoftwareFolder(), isDirectory: true))
  }
}
