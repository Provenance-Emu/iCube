// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Controller profiles in and out of the app through the Wi-Fi upload page, which is how an Apple TV
/// (no Files, no keyboard) gets a profile someone wrote on a computer, and gives one back.
///
/// - In: a `.ini` uploaded anywhere under the games folder that is one `[Profile]` section is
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
    /// Controller bindings, but not one profile: no `[Profile]` section, or other sections beside
    /// it. Dolphin's own `GCPadNew.ini` and `WiimoteNew.ini` are this (a section per port). The
    /// upload is left where it landed.
    case notAProfile(fileName: String)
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

  /// What a text is, as far as importing it goes.
  enum Reading: Equatable {
    /// One `[Profile]` section and nothing else: a profile of this controller.
    case profile(Kind)
    /// It has a controller's keys but is not one profile: they sit outside a `[Profile]` section
    /// (a pasted fragment), or in other sections (`[GCPad1]`, `[Wiimote1]`: Dolphin's own config
    /// of every port, which loaded as one profile would take the last port's bindings for all).
    case controllerConfig
    /// Nothing to do with controllers (a game's settings `.ini`, say).
    case unrelated
  }

  /// Reads `text`. `folderName` is the folder the file was uploaded into: it settles a profile
  /// whose `[Profile]` section has none of the telling keys (one that only names a device).
  static func read(_ text: String, folderName: String? = nil) -> Reading {
    var gameCube = 0
    var wiiRemote = 0
    var hasProfileSection = false
    var hasOtherSection = false
    var keysOutsideProfile = 0
    var section: String?
    for line in ProfileTextDocument.lines(of: text) {
      switch line.content {
      case .section(let name):
        section = name
        if name == ProfileTextDocument.sectionName { hasProfileSection = true } else { hasOtherSection = true }
      case .entry(let key, _, _, _, _):
        let isGameCube = gameCubePrefixes.contains(where: key.hasPrefix)
        let isWiiRemote = wiiRemotePrefixes.contains(where: key.hasPrefix)
        if isGameCube { gameCube += 1 }
        if isWiiRemote { wiiRemote += 1 }
        if isGameCube || isWiiRemote, section != ProfileTextDocument.sectionName { keysOutsideProfile += 1 }
      case .blank, .comment, .malformed:
        break
      }
    }
    guard hasProfileSection, !hasOtherSection, keysOutsideProfile == 0 else {
      return gameCube + wiiRemote > 0 ? .controllerConfig : .unrelated
    }
    if gameCube > wiiRemote { return .profile(.gameCube) }
    if wiiRemote > gameCube { return .profile(.wiiRemote) }
    let byFolder = folderName.flatMap { folder in
      [Kind.gameCube, .wiiRemote].first { $0.folderName.caseInsensitiveCompare(folder) == .orderedSame }
    }
    return byFolder.map(Reading.profile) ?? .unrelated
  }

  /// Which controller the text is a profile of, or nil when it is not one profile (`read`).
  static func kind(ofText text: String, folderName: String? = nil) -> Kind? {
    if case .profile(let kind) = read(text, folderName: folderName) { return kind }
    return nil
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

  /// Installs an uploaded file as a user profile. nil when the file has nothing to do with
  /// controllers: it is then left alone for the rest of the upload handling.
  static func installUpload(at url: URL, profilesRoot: URL, fileManager: FileManager = .default) -> ImportResult? {
    guard url.pathExtension.caseInsensitiveCompare(fileExtension) == .orderedSame,
          let size = (try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
          size.intValue <= maximumBytes,
          let data = try? Data(contentsOf: url),
          let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    else { return nil }
    let kind: Kind
    switch read(text, folderName: url.deletingLastPathComponent().lastPathComponent) {
    case .profile(let found): kind = found
    case .controllerConfig: return .notAProfile(fileName: url.lastPathComponent)
    case .unrelated: return nil
    }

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
    case .notAProfile(let fileName):
      return String(
        format: L("“%@” is not a controller profile, so it was not added. A profile is one [Profile] section; Dolphin's GCPadNew.ini and WiimoteNew.ini hold every port. Save a profile from Dolphin's controller settings and upload that."),
        fileName)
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
