// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation

/// Gives a GameCube homebrew program the SD card it expects.
///
/// A Dolphin Depot package is the contents of an SD card: `apps/<name>/default.dol` with the
/// program's levels, music and settings beside it, and programs read those from the card while
/// they run. The emulator core has no folder-backed card for a GameCube, so each launch packs the
/// title's own folder (`Software/Homebrew/<slug>/`) into a FAT image, puts it in memory card slot
/// B for that run, and afterwards copies back what the program wrote. Files the user adds to the
/// folder (an emulator's ROMs, a player's music) are on the card at the next launch.
///
/// A loader on a console tells the program where it was started from, and the program looks for
/// its files from that. The core passes the program its path on the card for programs that build
/// their paths from it (FruitY), with no device name, because slot B is `cardb:` to one libfat and
/// `sdb:` to another. A path without a device does not move the program's working folder off the
/// card's root, so the card also shows what is in the program's own folder (`apps/<name>/`)
/// there. Older programs have their folder's place on the card built in instead (FruitY reads
/// `/fruity/data`, from before packages lived under `apps/`), so that folder is at the root under
/// its own name too.
@objc(DOLHomebrewSDCard)
final class HomebrewSDCard: NSObject {
  /// The emulator core's side of the work. Tests pass their own.
  struct Core {
    var pack: (_ folder: URL, _ image: URL) -> Bool
    var unpack: (_ image: URL, _ folder: URL) -> Bool
    var insert: (_ image: URL, _ programPath: String) -> Void
    var remove: () -> Void

    static let live = Core(
      pack: { DOLSDCardPackFolder($0.path, $1.path) },
      unpack: { DOLSDCardUnpackImage($0.path, $1.path) },
      insert: { DOLSDCardInsertForThisRun($0.path, $1) },
      remove: { DOLSDCardRemoveForThisRun() })
  }

  private struct Card {
    let folder: URL
    /// The program's folder inside `folder`, as path components; empty when it is the folder.
    let programDirectory: [String]
    /// The program's path on the card, which it is given as its first argument.
    let programPath: String
    let image: URL
    let dataAlias: [String]?
    let packed: Date?
    var inserted = false
  }

  private let core: Core
  private let workDirectory: URL
  private let lock = NSLock()
  private var card: Card?

  init(core: Core = .live,
       workDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("HomebrewSD", isDirectory: true)) {
    self.core = core
    self.workDirectory = workDirectory
  }

  /// The folder that is the card of the program at `path`: its title's folder directly under the
  /// Homebrew folder. Nil for anything that is not an installed homebrew program.
  static func cardFolder(forProgram path: String, homebrewRoot: URL) -> URL? {
    let root = components(of: homebrewRoot.path)
    let program = components(of: path)
    // At least `<root>/<slug>/<program>`.
    guard program.count >= root.count + 2, program.starts(with: root) else { return nil }
    let slug = program[root.count]
    guard HomebrewName.isSafe(slug) else { return nil }
    return homebrewRoot.appendingPathComponent(slug, isDirectory: true)
  }

  /// Both sides spelled the same way: a path that does not resolve keeps `/private` while one
  /// that does loses it.
  private static func components(of path: String) -> [String] {
    var resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardized.path
    if resolved.hasPrefix(privatePrefix + "/") { resolved.removeFirst(privatePrefix.count) }
    return URL(fileURLWithPath: resolved).pathComponents
  }

  private static let privatePrefix = "/private"

  /// True from `prepare` until `finish`, when there is a card to deal with.
  var hasCard: Bool { lock.withLock { card != nil } }

  /// Packs the card for the program about to boot. Does nothing for other programs, and leaves
  /// the boot without a card if packing fails.
  func prepare(programPath: String?, homebrewRoot: URL?) {
    discard()
    guard let programPath, let homebrewRoot,
          let folder = Self.cardFolder(forProgram: programPath, homebrewRoot: homebrewRoot) else { return }
    let fm = FileManager.default
    let name = folder.lastPathComponent
    let image = workDirectory.appendingPathComponent(name + ".img")
    let staging = workDirectory.appendingPathComponent(name + ".card", isDirectory: true)
    try? fm.removeItem(at: image)
    try? fm.removeItem(at: staging)
    defer { try? fm.removeItem(at: staging) }
    let inside = Self.components(of: programPath).dropFirst(Self.components(of: folder.path).count)
    let programDirectory = Array(inside.dropLast())
    let dataAlias: [String]?
    do {
      try fm.createDirectory(at: workDirectory, withIntermediateDirectories: true)
      dataAlias = try Self.stage(folder, programDirectory: programDirectory, program: inside.last, at: staging)
    } catch {
      return
    }
    guard core.pack(staging, image) else {
      try? fm.removeItem(at: image)
      return
    }
    lock.withLock {
      card = Card(folder: folder, programDirectory: programDirectory, programPath: "/" + inside.joined(separator: "/"),
                  image: image, dataAlias: dataAlias, packed: Self.modified(image))
    }
  }

  // The Depot slug differs from the absolute directory compiled into the GameCube port.
  static let pinballDirectory = "apps/SpaceCadetPinball/Data"

  /// Normalize only system aliases. Resolving the whole path here would hide title links.
  static func lexicalParts(_ location: URL) -> [String] {
    var parts = location.pathComponents
    if parts.starts(with: ["/", "private", "var"]) || parts.starts(with: ["/", "private", "tmp"]) {
      parts.remove(at: 1)
    }
    return parts
  }

  /// Follow only ordinary path components under the selected title, including
  /// when a directory was replaced by a link while the emulator was running.
  private static func unlinked(_ url: URL, under root: URL) -> Bool {
    guard (try? FileManager.default.destinationOfSymbolicLink(atPath: root.path)) == nil else { return false }
    let base = lexicalParts(root)
    let parts = lexicalParts(url)
    guard parts.starts(with: base), parts.dropFirst(base.count).allSatisfy(HomebrewName.isSafe) else { return false }
    var current = root
    for part in parts.dropFirst(base.count) {
      current.appendPathComponent(part)
      if (try? FileManager.default.destinationOfSymbolicLink(atPath: current.path)) != nil { return false }
    }
    return true
  }

  static func pinballData(in folder: URL, beside program: URL) -> URL? {
    let fm = FileManager.default
    for candidate in [folder.appendingPathComponent(pinballDirectory),
                      program.deletingLastPathComponent().appendingPathComponent("Data"),
                      folder.appendingPathComponent("Data")] {
      guard unlinked(candidate, under: folder) else { continue }
      for file in ["PINBALL.DAT", "CADET.DAT"] {
        let url = candidate.appendingPathComponent(file)
        if let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
           info.isRegularFile == true, (info.fileSize ?? 0) > 0, fm.isReadableFile(atPath: url.path) {
          return candidate
        }
      }
    }
    return nil
  }

  static func isPinballProgram(_ name: String) -> Bool {
    ["space-cadet-pinball.dol", "space-cadet-pinball.elf"].contains(name.lowercased())
  }

  @objc(missingPinballDataAtPath:)
  static func missingPinballData(at path: String?) -> Bool {
    guard let path, isPinballProgram(URL(fileURLWithPath: path).lastPathComponent),
          let root = try? HomebrewPaths.root(),
          let folder = cardFolder(forProgram: path, homebrewRoot: root),
          folder.lastPathComponent == "space-cadet-pinball" else { return false }
    return pinballData(in: folder, beside: URL(fileURLWithPath: path)) == nil
  }

  /// Merge into the staged tree without discarding a user's existing scores or settings.
  private static func mergePinballData(from data: URL, into target: URL) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: target, withIntermediateDirectories: true)
    for item in try fm.contentsOfDirectory(at: data, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey]) {
      let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
      let destination = target.appendingPathComponent(item.lastPathComponent)
      if (try? destination.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { continue }
      if values.isSymbolicLink == true { continue }
      if values.isDirectory == true {
        try mergePinballData(from: item, into: destination)
      } else if values.isRegularFile == true {
        if fm.fileExists(atPath: destination.path) {
          guard ["PINBALL.DAT", "CADET.DAT"].contains(item.lastPathComponent),
                let existing = try? destination.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                existing.isRegularFile == true, existing.fileSize == 0 else { continue }
          try fm.removeItem(at: destination)
        }
        try fm.copyItem(at: item, to: destination)
      }
    }
  }

  /// Lays the card out at `staging`: the title's folder, plus the program's own folder twice more
  /// at the root, once as its contents and once under its name. Nothing already at the root is
  /// replaced, and the program file itself is not repeated. On APFS the copies share their blocks
  /// with the originals; a program folder too big to pack three times is left as it is.
  /// Returns the original relative data path when a Space Cadet alias was created.
  @discardableResult
  static func stage(_ folder: URL, programDirectory: [String], program: String?, at staging: URL) throws -> [String]? {
    let fm = FileManager.default
    try fm.copyItem(at: folder, to: staging)
    let own = programDirectory.reduce(staging) { $0.appendingPathComponent($1, isDirectory: true) }
    if folder.lastPathComponent == "space-cadet-pinball", let program, isPinballProgram(program),
       let data = pinballData(in: staging, beside: own.appendingPathComponent(program)) {
      let target = staging.appendingPathComponent(pinballDirectory)
      if data.path != target.path {
        guard unlinked(target, under: staging) else { throw CocoaError(.fileWriteNoPermission) }
        try mergePinballData(from: data, into: target)
        return Array(data.pathComponents.dropFirst(staging.pathComponents.count))
      }
      return nil
    }
    guard let name = programDirectory.last, size(of: own) <= mirrorLimitBytes else { return nil }
    let items = try fm.contentsOfDirectory(atPath: own.path).filter { $0 != program }
    let named = staging.appendingPathComponent(name, isDirectory: true)
    let makesNamedFolder = programDirectory.count > 1 && !fm.fileExists(atPath: named.path)
    for item in items {
      let atRoot = staging.appendingPathComponent(item)
      if !fm.fileExists(atPath: atRoot.path) {
        try fm.copyItem(at: own.appendingPathComponent(item), to: atRoot)
      }
    }
    if makesNamedFolder {
      try fm.createDirectory(at: named, withIntermediateDirectories: true)
      for item in items {
        try fm.copyItem(at: own.appendingPathComponent(item), to: named.appendingPathComponent(item))
      }
    }
    return nil
  }

  /// A program folder larger than this is packed once only.
  static let mirrorLimitBytes: Int64 = 64 * 1024 * 1024

  private static func size(of folder: URL) -> Int64 {
    guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
    var total: Int64 = 0
    for case let file as URL in walker {
      total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }
    return total
  }

  /// Puts the prepared card in slot B. A Wii program has the Wii's own SD card instead.
  func insert(isWii: Bool) {
    lock.withLock {
      guard !isWii, var prepared = card else { return }
      core.insert(prepared.image, prepared.programPath)
      prepared.inserted = true
      card = prepared
    }
  }

  /// Ends the run: takes the card out, copies back what the program changed, deletes the image.
  /// Call it once the core has shut down, which is when the image is complete on disk.
  func finish() {
    guard let used = lock.withLock({ () -> Card? in
      defer { card = nil }
      return card
    }) else { return }
    let fm = FileManager.default
    defer { try? fm.removeItem(at: used.image) }
    guard used.inserted else { return }
    core.remove()
    guard Self.modified(used.image) != used.packed else { return }
    let unpacked = workDirectory.appendingPathComponent(used.folder.lastPathComponent + ".unpacked", isDirectory: true)
    try? fm.removeItem(at: unpacked)
    defer { try? fm.removeItem(at: unpacked) }
    guard core.unpack(used.image, unpacked) else { return }
    Self.copyChanges(from: unpacked, into: used.folder, programDirectory: used.programDirectory, dataAlias: used.dataAlias)
  }

  /// A boot that never started: drop the image and leave slot B alone.
  private func discard() {
    guard let unused = lock.withLock({ () -> Card? in
      defer { card = nil }
      return card
    }) else { return }
    if unused.inserted { core.remove() }
    try? FileManager.default.removeItem(at: unused.image)
  }

  private static func modified(_ file: URL) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
  }

  /// Open each directory relative to its parent. Even if a name becomes a symlink during
  /// write-back, mkdirat and renameat operate on the directory we actually opened.
  private static func openDirectory(_ parts: [String], under root: Int32) -> Int32? {
    guard parts.allSatisfy(HomebrewName.isSafe) else { return nil }
    var parent = dup(root)
    guard parent >= 0 else { return nil }
    for name in parts {
      if mkdirat(parent, name, 0o755) != 0, errno != EEXIST {
        close(parent)
        return nil
      }
      let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      close(parent)
      guard child >= 0 else { return nil }
      parent = child
    }
    return parent
  }

  /// Stage on the destination volume so only the final atomic rename needs a shared filesystem.
  private static func installSave(_ source: URL, named name: String, under parent: Int32) -> Bool {
    let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard input >= 0 else { return false }
    defer { close(input) }
    var info = stat()
    guard fstat(input, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }

    let temporary = ".save-" + UUID().uuidString
    let output = openat(parent, temporary, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard output >= 0 else { return false }
    var installed = false
    defer {
      close(output)
      if !installed { unlinkat(parent, temporary, 0) }
    }
    guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else { return false }

    // Only metadata is read from the old entry. A write-only save can still be replaced.
    let flags = O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
    var previous = openat(parent, name, O_RDONLY | flags)
    let writeOnly = previous < 0 && errno == EACCES
    if writeOnly {
      previous = openat(parent, name, O_WRONLY | flags)
    }
    if previous >= 0 {
      defer { close(previous) }
      guard fstat(previous, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
            fcopyfile(previous, output, nil, copyfile_flags_t(writeOnly ? COPYFILE_ACL : COPYFILE_ACL | COPYFILE_XATTR)) == 0 else { return false }
    } else if errno != ENOENT {
      return false
    }
    // info is the unpacked file for a new save, or the existing file for a replacement.
    guard fchmod(output, info.st_mode & 0o777) == 0 else { return false }
    installed = renameat(parent, temporary, parent, name) == 0
    return installed
  }

  /// Copies every file of `card` that is new or different into `folder`, and returns where each
  /// went. A file that the card shows a second time (see `stage`) goes back to the program's own
  /// folder, where it came from.
  /// Nothing is deleted: a file the program removed from its card stays in the folder, so a bad
  /// run cannot lose the user's files.
  @discardableResult
  static func copyChanges(from card: URL, into folder: URL, programDirectory: [String] = [], dataAlias: [String]? = nil) -> [String] {
    let fm = FileManager.default
    guard let walker = fm.enumerator(at: card, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
    // Decide everything against the folder as it was packed, then copy: the card holds the
    // program folder's files twice, and only one of the two copies may have changed.
    var direct: [String: URL] = [:]
    var mirrored: [String: URL] = [:]
    var newFolders: [[String]] = []
    let canonical = pinballDirectory.components(separatedBy: "/")
    for case let source as URL in walker {
      let relative = Array(source.pathComponents.suffix(walker.level))
      guard relative.allSatisfy(HomebrewName.isSafe) else { continue }
      // A staged alias must never become a higher-priority second installation.
      let destination = relative.reduce(folder) { $0.appendingPathComponent($1) }
      if let dataAlias, relative.starts(with: canonical),
         !fm.fileExists(atPath: destination.path) || ["PINBALL.DAT", "CADET.DAT"].contains(source.lastPathComponent) {
        let mapped = dataAlias + relative.dropFirst(canonical.count)
        let original = mapped.reduce(folder) { $0.appendingPathComponent($1) }
        if (try? source.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
           !fm.contentsEqual(atPath: source.path, andPath: original.path) {
          mirrored[mapped.joined(separator: "/")] = source
        }
        continue
      }
      // Under the folder's name at the root, or straight at the root.
      let isNamedFolder = programDirectory.count > 1 && relative.first == programDirectory.last
      let underName = isNamedFolder && relative.count > 1
      let inProgramFolder = programDirectory + (underName ? Array(relative.dropFirst()) : relative)
      let original = inProgramFolder.reduce(folder) { $0.appendingPathComponent($1) }
      guard (try? source.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
        // A folder the program made (Snes9x GX makes `snes9xgx/roms` for the user to fill) is
        // kept even while it is empty. One the card only shows a second time is not.
        let shownTwice = fm.fileExists(atPath: original.path) || (isNamedFolder && relative.count == 1)
        if !fm.fileExists(atPath: destination.path), !shownTwice { newFolders.append(relative) }
        continue
      }
      if fm.contentsEqual(atPath: source.path, andPath: destination.path) { continue }
      if programDirectory.isEmpty || fm.fileExists(atPath: destination.path) || !fm.fileExists(atPath: original.path) {
        direct[relative.joined(separator: "/")] = source
      } else if !fm.contentsEqual(atPath: source.path, andPath: original.path) {
        mirrored[inProgramFolder.joined(separator: "/")] = source
      }
    }
    // A file changed in its own place wins over the copy of it at the root.
    let plan = mirrored.merging(direct) { _, own in own }
    let root = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard root >= 0 else { return [] }
    defer { close(root) }
    for parts in newFolders {
      if let created = openDirectory(parts, under: root) { close(created) }
    }
    var changed: [String] = []
    for (path, source) in plan {
      var parts = path.components(separatedBy: "/")
      guard let name = parts.popLast(), HomebrewName.isSafe(name),
            let parent = openDirectory(parts, under: root) else { continue }
      defer { close(parent) }
      if installSave(source, named: name, under: parent) { changed.append(path) }
    }
    return changed.sorted()
  }

  // MARK: - The emulation loop's entry points

  private static let shared = HomebrewSDCard()

  @objc(prepareForProgramAtPath:)
  static func prepare(programPath: String?) {
    shared.prepare(programPath: programPath, homebrewRoot: try? HomebrewPaths.root())
  }

  @objc(insertWithIsWii:)
  static func insert(isWii: Bool) {
    shared.insert(isWii: isWii)
  }

  @objc static var hasCard: Bool { shared.hasCard }

  @objc static func finish() {
    shared.finish()
  }
}
