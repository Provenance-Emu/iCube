// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Controller profiles in and out of the app through the Wi-Fi upload page, which is how an Apple TV
/// (no Files, no keyboard) gets a profile someone wrote on a computer, and gives one back.
///
/// - In: a `.ini` uploaded anywhere under the games folder that reads as a controller profile is
///   moved into the user's profile directory (`Config/Profiles/GCPad` or `.../Wiimote`), where
///   Load Profile… lists it. It never replaces a profile: a taken name gets a number.
/// - Out: a port's mapping is written to `Profiles/GCPad` or `Profiles/Wiimote` inside the games
///   folder, the only tree the web server serves, to be downloaded from the upload page or Finder.
enum ProfileTransfer {
  enum Kind: Equatable {
    case gameCube
    case wiiRemote

    /// The profile directory's name, in the user directory and in the export folder alike.
    var folderName: String { self == .gameCube ? "GCPad" : "Wiimote" }

    init(_ kind: PlayerState.Kind) { self = kind == .gameCube ? .gameCube : .wiiRemote }
  }

  enum ImportResult: Equatable {
    /// Installed under `name` (the file's name, or a free variant of it).
    case added(name: String, kind: Kind)
    /// The user already has this exact profile under `name`; the upload was dropped.
    case alreadyPresent(name: String)
    /// A profile, but it could not be moved into place. The upload is left where it landed.
    case failed(name: String)
  }

  /// A profile is a few kilobytes; anything far larger is not one.
  static let maximumBytes = 1_000_000
  /// The folder inside the games folder that exported profiles are written to.
  static let exportFolderName = "Profiles"
  static let fileExtension = "ini"
  private static let importedSuffix = " (Imported)"

  // MARK: What a file is

  /// Keys only a GameCube controller's profile has (GCPad.cpp's groups).
  private static let gameCubePrefixes = ["Main Stick/", "C-Stick/", "Triggers/"]
  /// Keys only a Wii Remote's profile has (WiimoteEmu's groups and its attachments).
  private static let wiiRemotePrefixes = [
    "IR/", "Nunchuk/", "Classic/", "Shake/", "Tilt/", "Swing/", "IMUIR/", "IMUAccelerometer/", "IMUGyroscope/",
    "Extension", "Buttons/Home", "Buttons/1", "Buttons/2", "Buttons/-", "Buttons/+",
  ]

  /// Which controller the text is a profile of, or nil when it is not a controller profile (a game's
  /// settings `.ini`, say). `folderName` is the folder the file was uploaded into: it settles a
  /// profile with a `[Profile]` section but none of the telling keys (one that only names a device).
  static func kind(ofText text: String, folderName: String? = nil) -> Kind? {
    var gameCube = 0
    var wiiRemote = 0
    var hasProfileSection = false
    for line in ProfileTextDocument.lines(of: text) {
      switch line.content {
      case .section(let name):
        if name == ProfileTextDocument.sectionName { hasProfileSection = true }
      case .entry(let key, _, _, _, _):
        if gameCubePrefixes.contains(where: key.hasPrefix) { gameCube += 1 }
        if wiiRemotePrefixes.contains(where: key.hasPrefix) { wiiRemote += 1 }
      case .blank, .comment, .malformed:
        break
      }
    }
    if gameCube > wiiRemote { return .gameCube }
    if wiiRemote > gameCube { return .wiiRemote }
    guard hasProfileSection, let folderName else { return nil }
    return [Kind.gameCube, .wiiRemote].first { $0.folderName.caseInsensitiveCompare(folderName) == .orderedSame }
  }

  /// The name an uploaded profile is installed under. A name the app's own default profiles use
  /// would silently replace that default for every pad, so it gets a suffix; a name the user
  /// already has gets a number. Case-insensitive, as the file system is.
  static func installName(for fileName: String, existing: [String]) -> String {
    let stem = ProfileNaming.sanitized((fileName as NSString).deletingPathExtension)
    var base = stem.isEmpty ? L("Imported Profile") : stem
    if ProfileNaming.isBuiltIn(base) { base += importedSuffix }
    guard ProfileNaming.exists(base, in: existing) else { return base }
    var number = 2
    while ProfileNaming.exists("\(base) \(number)", in: existing) { number += 1 }
    return "\(base) \(number)"
  }

  /// A file name for an export: no path separators, and no colon (Finder shows it as a slash).
  static func exportFileName(_ name: String) -> String {
    let cleaned = ProfileNaming.sanitized(name).replacingOccurrences(of: ":", with: "-")
    return (cleaned.isEmpty ? L("Profile") : cleaned) + "." + fileExtension
  }

  // MARK: In

  /// Installs an uploaded file as a user profile. nil when the file is not a controller profile:
  /// it is then left alone for the rest of the upload handling.
  static func installUpload(at url: URL, profilesRoot: URL, fileManager: FileManager = .default) -> ImportResult? {
    guard url.pathExtension.caseInsensitiveCompare(fileExtension) == .orderedSame,
          let size = (try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
          size.intValue <= maximumBytes,
          let data = try? Data(contentsOf: url),
          let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
          let kind = kind(ofText: text, folderName: url.deletingLastPathComponent().lastPathComponent)
    else { return nil }

    let directory = profilesRoot.appendingPathComponent(kind.folderName, isDirectory: true)
    let existing = profileNames(in: directory, fileManager: fileManager)
    let wanted = ProfileNaming.sanitized(url.deletingPathExtension().lastPathComponent)
    if let same = existing.first(where: { $0.caseInsensitiveCompare(wanted) == .orderedSame }),
       (try? Data(contentsOf: directory.appendingPathComponent(same + "." + fileExtension))) == data {
      try? fileManager.removeItem(at: url)
      return .alreadyPresent(name: same)
    }
    let name = installName(for: url.lastPathComponent, existing: existing)
    do {
      try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
      try fileManager.moveItem(at: url, to: directory.appendingPathComponent(name + "." + fileExtension))
      return .added(name: name, kind: kind)
    } catch {
      return .failed(name: name)
    }
  }

  static func profileNames(in directory: URL, fileManager: FileManager = .default) -> [String] {
    ((try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [])
      .filter { ($0 as NSString).pathExtension.caseInsensitiveCompare(fileExtension) == .orderedSame }
      .map { ($0 as NSString).deletingPathExtension }
  }

  /// The upload summary's line for one result.
  static func notice(for result: ImportResult) -> String {
    switch result {
    case .added(let name, let kind):
      let format = kind == .gameCube
        ? L("GameCube controller profile “%@” added. Load it from a player's Load Profile.")
        : L("Wii Remote profile “%@” added. Load it from a player's Load Profile.")
      return String(format: format, name)
    case .alreadyPresent(let name):
      return String(format: L("Controller profile “%@” is already on this device."), name)
    case .failed(let name):
      return String(format: L("Controller profile “%@” couldn't be added."), name)
    }
  }

  // MARK: Out

  /// `Profiles/GCPad` or `Profiles/Wiimote` inside the games folder.
  static func exportDirectory(kind: Kind, softwareFolder: URL) -> URL {
    softwareFolder.appendingPathComponent(exportFolderName, isDirectory: true)
      .appendingPathComponent(kind.folderName, isDirectory: true)
  }

  /// Writes a profile's text where the upload page and Finder can fetch it. A file of the same name
  /// (an earlier export of the same player and pad) is replaced.
  @discardableResult
  static func export(
    text: String, named name: String, kind: Kind, softwareFolder: URL, fileManager: FileManager = .default
  ) throws -> URL {
    let directory = exportDirectory(kind: kind, softwareFolder: softwareFolder)
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(exportFileName(name))
    try Data(ProfileTextDocument.normalized(text).utf8).write(to: url, options: .atomic)
    return url
  }
}
