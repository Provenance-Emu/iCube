// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import PVLibrarySnapshot

/// The sending half of the shared drop box (see `EcosystemHandoff`): puts one
/// game's file set where a sibling app will find it.
///
/// Files are copied with `FileManager.copyItem`, which clones on APFS: the app
/// container and the group container sit on one volume, so a multi-gigabyte
/// disc image is staged in milliseconds and takes no extra space.
enum EcosystemHandoffStager {
  typealias StageError = PVLibrarySnapshot.EcosystemHandoffStager.StageError
  typealias Entry = PVLibrarySnapshot.EcosystemHandoffStager.Entry

  /// Lays out a game's file set (primary first) for the drop box.
  ///
  /// A file below the primary's directory keeps its path relative to it; a
  /// file from anywhere else goes to the top level under its own name. Two
  /// files that would land on one path: the first wins. Every disc image is
  /// a primary (the receiver lists it); anything else rides along as a
  /// companion. An iCube game is one disc image today, so a set is normally
  /// a single primary.
  static func entries(for files: [URL]) -> [Entry] {
    guard let primary = files.first else { return [] }
    let base = primary.deletingLastPathComponent().standardizedFileURL.path + "/"

    var seen = Set<String>()
    var result: [Entry] = []
    for file in files {
      let path = file.standardizedFileURL.path
      let relative = path.hasPrefix(base) ? String(path.dropFirst(base.count)) : file.lastPathComponent
      guard !relative.isEmpty, seen.insert(relative.lowercased()).inserted else { continue }
      let role = file == primary || ImportableFileTypes.isSoftwareFile(file)
        ? EcosystemHandoffManifest.primaryRole
        : EcosystemHandoffManifest.companionRole
      result.append(Entry(source: file, relativePath: relative, role: role))
    }
    return result
  }

  /// Writes the hand-off and returns its manifest. The directory appears
  /// under its final name only once every file and the manifest are in it.
  static func stage(
    files: [URL],
    to peer: String,
    from sender: String = EcosystemSchemes.ownScheme,
    title: String,
    system: String?,
    md5: String?,
    root: URL,
    id: String = UUID().uuidString,
    now: Date = Date(),
    fileManager: FileManager = .default
  ) throws -> EcosystemHandoffManifest {
    try PVLibrarySnapshot.EcosystemHandoffStager.stage(
      entries: entries(for: files), to: peer, from: sender, title: title, system: system,
      md5: md5, root: root, id: id, now: now, fileManager: fileManager
    )
  }

  @discardableResult
  static func collectGarbage(
    root: URL,
    sender: String = EcosystemSchemes.ownScheme,
    now: Date = Date(),
    fileManager: FileManager = .default
  ) -> Int {
    PVLibrarySnapshot.EcosystemHandoffStager.collectGarbage(root: root, sender: sender, now: now, fileManager: fileManager)
  }
}
