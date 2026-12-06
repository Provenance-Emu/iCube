// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
#if canImport(Zip)
import Zip
#endif
#if canImport(PLzmaShim)
import PLzmaShim
#endif
#if canImport(SWCompression)
import SWCompression
#endif
private let fileLog = ICubeLog.logger("ZipImportHelper")

#if canImport(RarArchive)
import RarArchive

#endif

/// Result of attempting to extract an archive of disc images.
///
/// Exposed to Objective-C so `ImportFileManager` and the web-upload bridge can route
/// archive imports through a single synchronous call.
@objc(DOLZipImportResult)
final class ZipImportResult: NSObject {
  @objc let importedCount: Int
  @objc let skippedExistingCount: Int
  @objc let errorMessage: String?
  /// Snackbar text when the archive was a Riivolution pack, which installs into `Load/Riivolution/` instead of the library.
  @objc let installedPackMessage: String?
  /// True when a file the archive held could not be moved into the library, so the archive is the only copy left.
  @objc let hadFailures: Bool
  /// True when the archive failed to import and was moved to Rejected Imports.
  @objc fileprivate(set) var movedToRejectedImports = false

  init(importedCount: Int, skippedExistingCount: Int, errorMessage: String?, installedPackMessage: String? = nil, hadFailures: Bool = false) {
    self.importedCount = importedCount
    self.skippedExistingCount = skippedExistingCount
    self.errorMessage = errorMessage
    self.installedPackMessage = installedPackMessage
    self.hadFailures = hadFailures
    super.init()
  }

  /// True when the archive added something: games, games it already had, or a Riivolution pack.
  @objc var succeeded: Bool {
    importedCount > 0 || skippedExistingCount > 0 || installedPackMessage != nil
  }

  /// True when nothing in the archive was skipped or lost, so deleting it loses nothing.
  var isSafeToDiscardArchive: Bool {
    succeeded && !hadFailures
  }
}

/// Aggregate result from processing multiple orphaned archives during a library rescan.
@objc(DOLArchiveBatchImportResult)
final class ArchiveBatchImportResult: NSObject {
  @objc let archivesProcessed: Int
  @objc let gamesImported: Int
  @objc let gamesSkipped: Int
  @objc let failedArchives: Int
  /// How many of `failedArchives` were moved to Rejected Imports; the rest are still in place.
  @objc let rejectedArchives: Int
  /// One snackbar line per Riivolution pack installed. Packs are not counted in `archivesProcessed`.
  @objc let installedPackMessages: [String]

  init(archivesProcessed: Int, gamesImported: Int, gamesSkipped: Int, failedArchives: Int, rejectedArchives: Int,
       installedPackMessages: [String] = []) {
    self.archivesProcessed = archivesProcessed
    self.gamesImported = gamesImported
    self.gamesSkipped = gamesSkipped
    self.failedArchives = failedArchives
    self.rejectedArchives = rejectedArchives
    self.installedPackMessages = installedPackMessages
    super.init()
  }
}

@objc(DOLZipImportHelper)
final class ZipImportHelper: NSObject {
  enum ArchiveImportError: Error {
    /// The archive is a directory, a link or something else that is not one file the extractors can read.
    case notARegularFile
  }

  private enum ArchiveKind {
    case zip
    case sevenZip
    case rar
    case gzip
    case bzip2
    case tar
    case tarGz
    case tarBz2
    case xz
  }

  private static func mapArchiveKind(_ kind: ImportableFileTypes.ArchiveKind) -> ArchiveKind {
    switch kind {
    case .zip: return .zip
    case .sevenZip: return .sevenZip
    case .rar: return .rar
    case .gzip: return .gzip
    case .bzip2: return .bzip2
    case .tar: return .tar
    case .tarGz: return .tarGz
    case .tarBz2: return .tarBz2
    case .xz: return .xz
    }
  }

  /// File extensions treated as importable archives across all import paths.
  @objc(supportedArchivePathExtensions)
  static func supportedArchivePathExtensions() -> [String] {
    ImportableFileTypesBridge.archivePathExtensions()
  }

  /// Returns true when `path` has a supported archive extension.
  @objc(isArchivePath:)
  static func isArchivePath(_ path: String) -> Bool {
    ImportableFileTypesBridge.isArchivePath(path)
  }

  /// Human-readable snackbar text for a successful archive import.
  @objc(snackbarTextForImportedCount:skippedCount:archivesProcessed:)
  static func snackbarText(importedCount: Int, skippedCount: Int, archivesProcessed: Int) -> String {
    if importedCount == 0, skippedCount > 0 {
      return skippedCount == 1
        ? "Archive already imported"
        : "\(skippedCount) games from archive already imported"
    }
    if archivesProcessed > 1 {
      return importedCount == 1
        ? "Extracted 1 game from \(archivesProcessed) archives"
        : "Extracted \(importedCount) games from \(archivesProcessed) archives"
    }
    return importedCount == 1
      ? "Extracted 1 game from archive"
      : "Extracted \(importedCount) games from archive"
  }

  /// Snackbar text for a batch orphan recovery pass during library rescan.
  @objc(snackbarTextForBatchImportResult:)
  static func snackbarText(for batch: ArchiveBatchImportResult) -> String? {
    let extracted = batch.archivesProcessed > 0
      ? snackbarText(importedCount: batch.gamesImported,
                     skippedCount: batch.gamesSkipped,
                     archivesProcessed: batch.archivesProcessed)
      : nil
    let rejected = rejectedSnackbarText(count: batch.rejectedArchives, name: nil, movedAside: true)
    let failed = rejectedSnackbarText(count: batch.failedArchives - batch.rejectedArchives, name: nil, movedAside: false)
    let lines = [extracted] + batch.installedPackMessages.map(Optional.some) + [rejected, failed]
    let text = lines.compactMap { $0 }
    return text.isEmpty ? nil : text.joined(separator: "\n")
  }

  /// Snackbar text for archives that failed to import. `movedAside` says whether they were
  /// moved to Rejected Imports; `name` is used only when exactly one archive failed.
  static func rejectedSnackbarText(count: Int, name: String?, movedAside: Bool) -> String? {
    guard count > 0 else { return nil }
    guard movedAside else {
      if count > 1 {
        return String(format: L("%d archives couldn't be imported."), count)
      }
      if let name {
        return String(format: L("Couldn't import %@."), name)
      }
      return L("An archive couldn't be imported.")
    }
    if count > 1 {
      return String(format: L("%d archives couldn't be imported and were moved to Rejected Imports."), count)
    }
    if let name {
      return String(format: L("Couldn't import %@. It was moved to Rejected Imports."), name)
    }
    return L("An archive couldn't be imported and was moved to Rejected Imports.")
  }

  /// Shown when an archive holds an entry that would be written outside the import folder, or a link.
  static var unsafeArchiveMessage: String {
    L("This archive contains files that would be written outside the import folder, so it was not imported.")
  }

  /// Shown when the archive's layout is one the importer cannot read safely, which is not the same as a corrupt archive.
  static var unsupportedLayoutMessage: String {
    L("This archive's layout isn't supported. Try creating the archive again with another tool.")
  }

  /// An unsafe archive and one the scanner cannot read are not corrupt archives, so they get messages of their own.
  /// A truncated archive is the one scanner failure that does look like corruption.
  private static func failureMessage(for error: Error) -> String {
    switch error as? ZipEntryScannerError {
    case .unsafeEntry:
      return unsafeArchiveMessage
    case .notAZip, .inconsistentDirectory, .multiDisk, .directoryTooLarge:
      return unsupportedLayoutMessage
    case .truncated, nil:
      return "The archive could not be extracted. It may be corrupt or password-protected.\n\n\(error.localizedDescription)"
    }
  }

  /// Extract a supported archive and import contained disc images into `destinationFolder`.
  @objc(importArchiveAtPath:toFolder:)
  static func importArchive(atPath sourcePath: String, toFolder destinationFolder: String) -> ZipImportResult {
    importArchive(atPath: sourcePath, toFolder: destinationFolder, riivolutionRoot: RiivolutionLocation.installRoot())
  }

  /// As `importArchive(atPath:toFolder:)`, with the folder a Riivolution pack installs into.
  static func importArchive(atPath sourcePath: String, toFolder destinationFolder: String, riivolutionRoot: URL) -> ZipImportResult {
    SentryTelemetryService.trace("import.archive", op: "import.archive", tags: ["path_ext": (sourcePath as NSString).pathExtension]) {
      importArchiveImpl(atPath: sourcePath, toFolder: destinationFolder, riivolutionRoot: riivolutionRoot)
    }
  }

  private static func importArchiveImpl(atPath sourcePath: String, toFolder destinationFolder: String, riivolutionRoot: URL) -> ZipImportResult {
    guard ImportableFileTypes.archiveKind(for: URL(fileURLWithPath: sourcePath)) != nil else {
      return ZipImportResult(importedCount: 0,
                             skippedExistingCount: 0,
                             errorMessage: "Not a supported archive format.")
    }

    let fm = FileManager.default
    let sourceURL = URL(fileURLWithPath: sourcePath)
    let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("dol_archive_import-\(UUID().uuidString)", isDirectory: true)

    defer { try? fm.removeItem(at: tempDir) }

    do {
      try extractArchive(at: sourceURL, to: tempDir)
    } catch {
      return ZipImportResult(importedCount: 0, skippedExistingCount: 0, errorMessage: failureMessage(for: error))
    }

    guard !RiivolutionPackInstaller.packRoots(in: tempDir).isEmpty else {
      return importSupportedFiles(from: tempDir, toFolder: destinationFolder)
    }
    return installRiivolutionPack(from: tempDir, archiveName: archiveDisplayName(sourceURL), into: riivolutionRoot, thenImportInto: destinationFolder)
  }

  /// A pack goes to the virtual SD card, not the library: its files are not games. Installing moves the pack's files out
  /// of `extracted`, so what is left there is the archive's own software, which is imported beside the pack.
  private static func installRiivolutionPack(from extracted: URL, archiveName: String, into root: URL,
                                             thenImportInto destinationFolder: String) -> ZipImportResult {
    do {
      let summary = try RiivolutionPackInstaller.install(extractedFolder: extracted, name: archiveName, into: root)
      guard !supportedFiles(in: extracted).isEmpty else {
        return ZipImportResult(importedCount: 0, skippedExistingCount: 0, errorMessage: nil, installedPackMessage: summary.message)
      }
      let games = importSupportedFiles(from: extracted, toFolder: destinationFolder)
      // "Already imported" is not a failure when the pack went in.
      let alreadyImported = games.importedCount == 0 && games.skippedExistingCount > 0 && !games.hadFailures
      return ZipImportResult(importedCount: games.importedCount,
                             skippedExistingCount: games.skippedExistingCount,
                             errorMessage: alreadyImported ? nil : games.errorMessage,
                             installedPackMessage: summary.message,
                             hadFailures: games.hadFailures)
    } catch {
      let message = error is ZipEntryScannerError
        ? failureMessage(for: error)
        : L("The Riivolution pack couldn't be installed.") + "\n\n\(error.localizedDescription)"
      return ZipImportResult(importedCount: 0, skippedExistingCount: 0, errorMessage: message)
    }
  }

  /// The archive's name without its extension, including the `.tar` of `.tar.gz`.
  private static func archiveDisplayName(_ url: URL) -> String {
    let name = url.deletingPathExtension()
    return (name.pathExtension.lowercased() == "tar" ? name.deletingPathExtension() : name).lastPathComponent
  }

  /// Document-picker and legacy entry point — delegates to `importArchive`.
  @objc(extractZipAtPath:toFolder:)
  static func extractZip(atPath sourcePath: String, toFolder destinationFolder: String) -> ZipImportResult {
    importArchive(atPath: sourcePath, toFolder: destinationFolder)
  }

  /// Imports an archive the user picked outside the app container (Files, iCloud Drive, an
  /// external drive). The picked file is only ever read: it is copied into a private temp
  /// directory under security-scoped access, extracted and imported from there, and the copy is
  /// discarded. Nothing is written to, or deleted from, the folder the user picked from.
  @objc(importPickedArchiveAtURL:toFolder:)
  static func importPickedArchive(at url: URL, toFolder destinationFolder: String) -> ZipImportResult {
    guard isArchivePath(url.path) else {
      return ZipImportResult(importedCount: 0,
                             skippedExistingCount: 0,
                             errorMessage: "Not a supported archive format.")
    }

    // Balanced with the caller's own access, if any; access is reference counted.
    let accessing = url.startAccessingSecurityScopedResource()
    defer { if accessing { url.stopAccessingSecurityScopedResource() } }

    let fm = FileManager.default
    let stagingDir = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("dol_archive_source-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: stagingDir) }
    let localCopy = stagingDir.appendingPathComponent(url.lastPathComponent)

    var copyError: Error?
    do {
      try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
      var coordinationError: NSError?
      NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readURL in
        do {
          try fm.copyItem(at: readURL, to: localCopy)
        } catch {
          copyError = error
        }
      }
      if let coordinationError { copyError = coordinationError }
    } catch {
      copyError = error
    }

    if let copyError {
      return ZipImportResult(importedCount: 0,
                             skippedExistingCount: 0,
                             errorMessage: L("The archive could not be read.") + "\n\n\(copyError.localizedDescription)")
    }

    return importArchive(atPath: localCopy.path, toFolder: destinationFolder)
  }

  /// Folder name, beside the library folder, that rejected archives are moved into.
  static let rejectedImportsFolderName = "Rejected Imports"

  /// Where archives found in `libraryFolder` that fail to import are moved, so a rescan doesn't
  /// copy, extract and reject them again on every pass. It sits beside the library folder
  /// (outside the web-upload root and the orphan scan) and is visible in the Files app on iOS.
  /// An archive keeps its path relative to the library folder, so `A/x.zip` and `B/x.zip` don't
  /// collide while a re-upload to the same path replaces the earlier rejection.
  @objc(rejectedImportsFolderForLibraryFolder:)
  static func rejectedImportsFolder(forLibraryFolder libraryFolder: String) -> String {
    ((libraryFolder as NSString).deletingLastPathComponent as NSString)
      .appendingPathComponent(rejectedImportsFolderName)
  }

  /// Scans `folder` recursively for supported archives, extracts ROMs, and removes each
  /// archive atomically once extraction completes. Archives that fail are moved aside to
  /// `rejectedImportsFolder(forLibraryFolder: folder)`.
  @objc(processOrphanedArchivesInFolder:)
  static func processOrphanedArchives(inFolder folder: String) -> ArchiveBatchImportResult {
    processOrphanedArchives(inFolder: folder, riivolutionRoot: RiivolutionLocation.installRoot())
  }

  static func processOrphanedArchives(inFolder folder: String, riivolutionRoot: URL) -> ArchiveBatchImportResult {
    SentryTelemetryService.trace("import.archive.batch", op: "import.archive", tags: ["source": "orphaned_scan"]) {
      processOrphanedArchivesImpl(inFolder: folder, riivolutionRoot: riivolutionRoot)
    }
  }

  /// The folder under Software that holds installed homebrew (`HomebrewPaths.relativeRoot`'s last part).
  static let installedHomebrewFolderName = "Homebrew"

  private static func processOrphanedArchivesImpl(inFolder folder: String, riivolutionRoot: URL) -> ArchiveBatchImportResult {
    let fm = FileManager.default
    let folderURL = URL(fileURLWithPath: folder, isDirectory: true)
    guard fm.fileExists(atPath: folder) else {
      return ArchiveBatchImportResult(archivesProcessed: 0, gamesImported: 0, gamesSkipped: 0,
                                      failedArchives: 0, rejectedArchives: 0)
    }

    var archivePaths: [String] = []
    if let enumerator = fm.enumerator(at: folderURL,
                                      includingPropertiesForKeys: [.isRegularFileKey],
                                      options: [.skipsHiddenFiles]) {
      // An installed homebrew package's own archives are its data, not uploads waiting to be unpacked.
      let homebrewFolder = folderURL.appendingPathComponent(installedHomebrewFolderName, isDirectory: true).standardizedFileURL.path
      for case let fileURL as URL in enumerator {
        if fileURL.standardizedFileURL.path == homebrewFolder {
          enumerator.skipDescendants()
          continue
        }
        let isRegular = (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
        guard isRegular, isArchivePath(fileURL.path) else { continue }
        archivePaths.append(fileURL.path)
      }
    }

    var archivesProcessed = 0
    var gamesImported = 0
    var gamesSkipped = 0
    var failedArchives = 0
    var rejectedArchives = 0
    var installedPackMessages: [String] = []

    for path in archivePaths {
      guard let result = processArchiveInPlace(atPath: path, libraryFolder: folder, riivolutionRoot: riivolutionRoot) else { continue }
      if let packMessage = result.installedPackMessage {
        installedPackMessages.append(packMessage)
      }
      if result.importedCount > 0 || result.skippedExistingCount > 0 {
        archivesProcessed += 1
        gamesImported += result.importedCount
        gamesSkipped += result.skippedExistingCount
      } else if result.errorMessage != nil {
        failedArchives += 1
        if result.movedToRejectedImports { rejectedArchives += 1 }
      }
    }

    return ArchiveBatchImportResult(archivesProcessed: archivesProcessed,
                                    gamesImported: gamesImported,
                                    gamesSkipped: gamesSkipped,
                                    failedArchives: failedArchives,
                                    rejectedArchives: rejectedArchives,
                                    installedPackMessages: installedPackMessages)
  }

  /// Extracts an archive that already sits inside the app's library folder beside its
  /// contents and removes the archive on success. On failure the archive is moved under
  /// `rejectedImportsFolder(forLibraryFolder: libraryFolder)` so later rescans don't process it
  /// again; `movedToRejectedImports` on the result says whether that move succeeded.
  ///
  /// Only for archives inside the app container: never call this on a user-picked URL, which
  /// must go through `importPickedArchive(at:toFolder:)` instead.
  @objc(processArchiveInPlaceAtPath:libraryFolder:)
  @discardableResult
  static func processArchiveInPlace(atPath path: String, libraryFolder: String) -> ZipImportResult? {
    processArchiveInPlace(atPath: path, libraryFolder: libraryFolder, riivolutionRoot: RiivolutionLocation.installRoot())
  }

  @discardableResult
  static func processArchiveInPlace(atPath path: String, libraryFolder: String, riivolutionRoot: URL) -> ZipImportResult? {
    guard isArchivePath(path) else { return nil }

    let destinationFolder = (path as NSString).deletingLastPathComponent
    let result = importArchive(atPath: path, toFolder: destinationFolder, riivolutionRoot: riivolutionRoot)

    if result.isSafeToDiscardArchive {
      removeArchiveAtomically(atPath: path)
      return result
    }

    if let message = result.errorMessage {
      fileLog.error("[ArchiveImport] Archive import failed for \(path): \(message)")
      result.movedToRejectedImports = moveArchiveAside(atPath: path, libraryFolder: libraryFolder)
    }
    return result
  }

  /// Moves a rejected archive out of the library folder, keeping its path relative to it. A
  /// rejection already at that path is replaced, so re-uploading one bad archive doesn't pile up
  /// copies. Returns false (and leaves the archive in place) if the move fails.
  private static func moveArchiveAside(atPath path: String, libraryFolder: String) -> Bool {
    let fm = FileManager.default
    guard fm.fileExists(atPath: path) else { return false }
    let rejectedRoot = URL(fileURLWithPath: rejectedImportsFolder(forLibraryFolder: libraryFolder), isDirectory: true)
    let target = rejectedRoot.appendingPathComponent(relativePath(of: path, in: libraryFolder))
    do {
      try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      if fm.fileExists(atPath: target.path) {
        try fm.removeItem(at: target)
      }
      try fm.moveItem(atPath: path, toPath: target.path)
      return true
    } catch {
      fileLog.error("[ArchiveImport] Failed to move rejected archive \(path) aside: \(error.localizedDescription)")
      return false
    }
  }

  /// `path` relative to `folder`, or just its file name when it isn't inside `folder`.
  private static func relativePath(of path: String, in folder: String) -> String {
    let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    let resolvedFolder = URL(fileURLWithPath: folder, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
    let prefix = resolvedFolder.hasSuffix("/") ? resolvedFolder : resolvedFolder + "/"
    guard resolvedPath.hasPrefix(prefix) else { return (path as NSString).lastPathComponent }
    let relative = String(resolvedPath.dropFirst(prefix.count))
    return relative.isEmpty ? (path as NSString).lastPathComponent : relative
  }

  /// Moves the archive out of the library folder before deletion so a failed unlink
  /// never leaves a half-imported archive beside extracted ROMs.
  private static func removeArchiveAtomically(atPath path: String) {
    let fm = FileManager.default
    let sourceURL = URL(fileURLWithPath: path)
    guard fm.fileExists(atPath: path) else { return }

    let trashURL = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("dol_archive_trash-\(UUID().uuidString)")
      .appendingPathExtension(sourceURL.pathExtension)

    do {
      try fm.moveItem(at: sourceURL, to: trashURL)
      try fm.removeItem(at: trashURL)
    } catch {
      fileLog.error("[ArchiveImport] Failed to remove archive at \(path): \(error.localizedDescription)")
      try? fm.removeItem(atPath: path)
    }
  }

  // MARK: - Extraction

  /// Extracts the archive at `sourceURL` into the new directory `destination`.
  ///
  /// The archive is first copied into a private directory of its own, and everything below reads that copy: `sourceURL`
  /// is a Files-app, web-upload or `Software/` file that another writer can rewrite at any time.
  static func extractArchive(at sourceURL: URL, to destination: URL) throws {
    guard let sourceKind = ImportableFileTypes.archiveKind(for: sourceURL) else {
      throw archiveUnavailableError("This archive format")
    }
    let fm = FileManager.default
    let copyDir = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("dol_archive_source-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: copyDir) }
    try fm.createDirectory(at: copyDir, withIntermediateDirectories: true)
    let copyURL = copyDir.appendingPathComponent(sourceURL.lastPathComponent)
    try fm.copyItem(at: sourceURL.resolvingSymlinksInPath(), to: copyURL)
    let copyKind = try copyURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard copyKind.isRegularFile == true, copyKind.isSymbolicLink != true else { throw ArchiveImportError.notARegularFile }
    try fm.createDirectory(at: destination, withIntermediateDirectories: true)
    try extractArchive(kind: mapArchiveKind(sourceKind), sourceURL: copyURL, to: destination)
  }

  /// Throws `unsafeEntry` for the first archive item path that could be written outside the extraction folder.
  static func validateItemPaths(_ paths: [String]) throws {
    if let unsafe = paths.first(where: { !ZipEntryScanner.isSafeRelativePath($0) }) {
      throw ZipEntryScannerError.unsafeEntry(unsafe)
    }
  }

  private static func extractArchive(kind: ArchiveKind, sourceURL: URL, to tempDir: URL) throws {
    switch kind {
    case .zip:
      try extractZipArchive(sourceURL: sourceURL, to: tempDir)
    case .sevenZip:
      try extractSevenZip(sourceURL: sourceURL, to: tempDir)
    case .rar:
      try extractRar(sourceURL: sourceURL, to: tempDir)
    case .xz:
      try extractXz(sourceURL: sourceURL, to: tempDir)
    case .tar:
      try extractTarArchive(sourceURL: sourceURL, to: tempDir)
    case .tarGz:
      try extractTarGzArchive(sourceURL: sourceURL, to: tempDir)
    case .tarBz2:
      try extractTarBz2Archive(sourceURL: sourceURL, to: tempDir)
    case .gzip:
      try extractGzipSingleFile(sourceURL: sourceURL, to: tempDir)
    case .bzip2:
      try extractBzip2SingleFile(sourceURL: sourceURL, to: tempDir)
    }
  }

  private static func extractZipArchive(sourceURL: URL, to tempDir: URL) throws {
    #if canImport(Zip)
    // The scan and the extraction read the same private copy, and `tempDir` is empty, so a rejected archive writes nothing.
    _ = try ZipEntryScanner.scan(fileAt: sourceURL)
    try Zip.unzipFile(sourceURL, destination: tempDir, overwrite: true, password: nil, progress: nil)
    #else
    throw archiveUnavailableError("Zip")
    #endif
  }

  /// RAR and RAR5, through libarchive. `RarArchive` checks every entry's path before it writes, never writes links, and
  /// refuses password-protected archives; an unsafe path is reported the way the other formats report it.
  /// Free space a RAR is never allowed to unpack into, so an archive cannot leave the device full.
  private static let rarFreeSpaceReserve: Int64 = 256 * 1024 * 1024

  private static func extractRar(sourceURL: URL, to tempDir: URL) throws {
    #if canImport(RarArchive)
    do {
      // The sizes an archive claims are not trusted: unpacking stops short of filling the volume,
      // and does not start when the free space cannot be read.
      guard let free = (try? tempDir.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init) else {
        throw NSError(domain: "DOLArchiveImport", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: L("The free space on this device could not be read, so the archive was not unpacked.")])
      }
      try RarArchive.extract(archiveAt: sourceURL, to: tempDir, maximumBytes: max(0, free - rarFreeSpaceReserve))
    } catch RarArchive.Failure.unsafePath(let path) {
      throw ZipEntryScannerError.unsafeEntry(path)
    } catch RarArchive.Failure.encrypted {
      throw NSError(domain: "DOLArchiveImport", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: L("This RAR archive is password-protected, so it cannot be opened.")])
    }
    #else
    throw archiveUnavailableError("RAR")
    #endif
  }

  #if canImport(PLzmaShim)
  private static func extractSevenZip(sourceURL: URL, to tempDir: URL) throws {
    try extractWithPLzma(sourceURL: sourceURL, to: tempDir, fileType: .sevenZ)
  }

  private static func extractXz(sourceURL: URL, to tempDir: URL) throws {
    try extractWithPLzma(sourceURL: sourceURL, to: tempDir, fileType: .xz)
  }

  /// PLzmaSDK joins each item path onto the destination with `Path.append`, which only collapses separators and never
  /// resolves `..` (`ExtractCallback::getExtractStream`, `normalize` in `plzma_path_utils.hpp`), so an item named
  /// `../x` is written outside the destination. It creates plain files only, never links. The paths are checked from
  /// `decoder.items()`, which reads them from the same `kpidPath` property as the extraction, before anything is written.
  /// An xz stream holds one unnamed file, so its output name comes from the archive's own name, never from its contents.
  private static func extractWithPLzma(sourceURL: URL, to tempDir: URL, fileType: FileType) throws {
    let stream = try InStream(path: Path(sourceURL.path))
    let decoder = try Decoder(stream: stream, fileType: fileType, delegate: nil)
    _ = try decoder.open()
    if fileType == .xz {
      let outputName = sourceURL.deletingPathExtension().lastPathComponent
      _ = try decoder.extract(to: Path(tempDir.appendingPathComponent(outputName).path))
      return
    }
    let items = try decoder.items()
    guard items.count == (try decoder.count()) else { throw ZipEntryScannerError.inconsistentDirectory }
    var paths: [String] = []
    for index in 0 ..< items.count {
      let item = try items.item(at: index)
      // An item PLzmaSDK could not read the path of is null, and asking it for its path dereferences it.
      guard hasObject(item) else { throw ZipEntryScannerError.inconsistentDirectory }
      paths.append(try item.path().description)
    }
    try validateItemPaths(paths)
    _ = try decoder.extract(to: Path(tempDir.path))
  }

  /// Whether `item` wraps a real archive item. `OpenCallback::initialItemAt` returns a null item when it cannot read an
  /// item's path, and PLzmaSDK exposes no way to ask for that, so the item's `object` pointer is read by reflection. An
  /// item whose pointer cannot be read counts as null, so a change in PLzmaSDK's layout rejects 7z archives instead of
  /// letting a null item through; the 7z import test catches that.
  private static func hasObject(_ item: Item) -> Bool {
    let object = Mirror(reflecting: item).children.first { $0.label == "object" }?.value
    let pointer = object.flatMap { Mirror(reflecting: $0).children.first { $0.label == "object" }?.value }
    return (pointer as? UnsafeMutableRawPointer) != nil
  }
  #else
  private static func extractSevenZip(sourceURL: URL, to tempDir: URL) throws {
    throw archiveUnavailableError("7z")
  }

  private static func extractXz(sourceURL: URL, to tempDir: URL) throws {
    throw archiveUnavailableError("xz")
  }
  #endif

  #if canImport(SWCompression)
  private static func extractGzipSingleFile(sourceURL: URL, to tempDir: URL) throws {
    let data = try Data(contentsOf: sourceURL)
    let decompressed = try GzipArchive.unarchive(archive: data)
    let outputName = sourceURL.deletingPathExtension().lastPathComponent
    try decompressed.write(to: tempDir.appendingPathComponent(outputName))
  }

  private static func extractBzip2SingleFile(sourceURL: URL, to tempDir: URL) throws {
    let data = try Data(contentsOf: sourceURL)
    let decompressed = try BZip2.decompress(data: data)
    let outputName = sourceURL.deletingPathExtension().lastPathComponent
    try decompressed.write(to: tempDir.appendingPathComponent(outputName))
  }

  private static func extractTarArchive(sourceURL: URL, to tempDir: URL) throws {
    let data = try Data(contentsOf: sourceURL)
    try writeTarEntries(try TarContainer.open(container: data), to: tempDir)
  }

  private static func extractTarGzArchive(sourceURL: URL, to tempDir: URL) throws {
    let data = try Data(contentsOf: sourceURL)
    let tarData = try GzipArchive.unarchive(archive: data)
    try writeTarEntries(try TarContainer.open(container: tarData), to: tempDir)
  }

  private static func extractTarBz2Archive(sourceURL: URL, to tempDir: URL) throws {
    let data = try Data(contentsOf: sourceURL)
    let tarData = try BZip2.decompress(data: data)
    try writeTarEntries(try TarContainer.open(container: tarData), to: tempDir)
  }

  /// Checks every entry before writing any, so a rejected archive leaves `tempDir` empty. Only regular files are written.
  /// Symbolic and hard links are rejected outright: a ROM tarball has no use for them, and a link followed by an entry
  /// beneath it would write through the link. Names are checked as they are joined onto `tempDir`, after the leading and
  /// trailing slashes are trimmed (an absolute name lands inside `tempDir`); `""` and `"."` name `tempDir` itself.
  private static func writeTarEntries(_ entries: [TarEntry], to tempDir: URL) throws {
    var files: [(relative: String, payload: Data)] = []
    for entry in entries {
      if entry.info.type == .symbolicLink || entry.info.type == .hardLink {
        throw ZipEntryScannerError.unsafeEntry(entry.info.name)
      }
      let relative = entry.info.name.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      guard !relative.isEmpty, relative != "." else { continue }
      try validateItemPaths([relative])
      guard entry.info.type == .regular, let payload = entry.data, !shouldSkipArchiveRelativePath(relative) else { continue }
      files.append((relative, payload))
    }
    let fm = FileManager.default
    for file in files {
      let outURL = tempDir.appendingPathComponent(file.relative)
      try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      try file.payload.write(to: outURL)
    }
  }
  #else
  private static func extractGzipSingleFile(sourceURL: URL, to tempDir: URL) throws {
    throw archiveUnavailableError("gzip")
  }

  private static func extractBzip2SingleFile(sourceURL: URL, to tempDir: URL) throws {
    throw archiveUnavailableError("bzip2")
  }

  private static func extractTarArchive(sourceURL: URL, to tempDir: URL) throws {
    #if canImport(PLzmaShim)
    try extractWithPLzma(sourceURL: sourceURL, to: tempDir, fileType: .tar)
    #else
    throw archiveUnavailableError("tar")
    #endif
  }

  private static func extractTarGzArchive(sourceURL: URL, to tempDir: URL) throws {
    throw archiveUnavailableError("tar.gz")
  }

  private static func extractTarBz2Archive(sourceURL: URL, to tempDir: URL) throws {
    throw archiveUnavailableError("tar.bz2")
  }
  #endif

  private static func archiveUnavailableError(_ component: String) -> NSError {
    NSError(domain: "DOLArchiveImport", code: -1,
            userInfo: [NSLocalizedDescriptionKey: "\(component) support is unavailable in this build."])
  }

  static func shouldSkipArchiveRelativePath(_ relative: String) -> Bool {
    let normalized = relative.replacingOccurrences(of: "\\", with: "/").lowercased()
    return normalized.hasPrefix("__macosx/") || normalized.contains("/__macosx/")
      || normalized == ".ds_store" || normalized.hasSuffix("/.ds_store")
  }

  // MARK: - Import extracted files

  static func supportedFiles(in tempDir: URL) -> [URL] {
    var supportedFiles: [URL] = []
    guard let enumerator = FileManager.default.enumerator(at: tempDir,
                                                          includingPropertiesForKeys: [.isRegularFileKey],
                                                          options: [.skipsHiddenFiles]) else { return [] }
    for case let fileURL as URL in enumerator {
      let isRegular = (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
      guard isRegular else { continue }
      guard ImportableFileTypes.isSoftwareFile(fileURL) else { continue }

      let relative = fileURL.path.replacingOccurrences(of: tempDir.path + "/", with: "")
      guard !shouldSkipArchiveRelativePath(relative) else { continue }
      supportedFiles.append(fileURL)
    }
    return supportedFiles
  }

  private static func importSupportedFiles(from tempDir: URL, toFolder destinationFolder: String) -> ZipImportResult {
    let fm = FileManager.default
    let supportedFiles = supportedFiles(in: tempDir)

    guard !supportedFiles.isEmpty else {
      return ZipImportResult(importedCount: 0,
                             skippedExistingCount: 0,
                             errorMessage: "This archive does not contain any supported disc images.")
    }

    let destinationURL = URL(fileURLWithPath: destinationFolder, isDirectory: true)
    var imported = 0
    var skippedExisting = 0
    var moveErrors: [String] = []
    var reservedNames = Set<String>()

    for fileURL in supportedFiles {
      // A game whose name was already in the library before this import is already imported.
      // This has to be checked before uniqueFlatDestinationURL, which never returns an existing
      // path: it would rename the game to "Game (1).iso" and import a duplicate.
      let flatName = fileURL.lastPathComponent
      if !reservedNames.contains(flatName.lowercased()),
         fm.fileExists(atPath: destinationURL.appendingPathComponent(flatName).path) {
        skippedExisting += 1
        reservedNames.insert(flatName.lowercased())
        continue
      }

      let target = uniqueFlatDestinationURL(for: fileURL,
                                            relativeTo: tempDir,
                                            in: destinationURL,
                                            reservedNames: &reservedNames)

      do {
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: fileURL, to: target)
        LibraryAddedDateStore.record(path: target.path)
        imported += 1
        reservedNames.insert(target.lastPathComponent.lowercased())
      } catch {
        moveErrors.append("\(fileURL.lastPathComponent): \(error.localizedDescription)")
      }
    }

    if imported == 0 {
      if skippedExisting > 0, moveErrors.isEmpty {
        return ZipImportResult(importedCount: 0,
                               skippedExistingCount: skippedExisting,
                               errorMessage: "Every game in this archive has already been imported.")
      }
      let detail = moveErrors.isEmpty ? "" : "\n\n" + moveErrors.joined(separator: "\n")
      return ZipImportResult(importedCount: 0,
                             skippedExistingCount: skippedExisting,
                             errorMessage: "No games from this archive could be imported.\(detail)",
                             hadFailures: true)
    }

    let errorMessage = moveErrors.isEmpty ? nil : "Some files could not be imported:\n\n" + moveErrors.joined(separator: "\n")
    return ZipImportResult(importedCount: imported,
                           skippedExistingCount: skippedExisting,
                           errorMessage: errorMessage,
                           hadFailures: !moveErrors.isEmpty)
  }

  /// Flattens nested archive paths into `Software/` while avoiding basename collisions.
  private static func uniqueFlatDestinationURL(for fileURL: URL,
                                               relativeTo tempDir: URL,
                                               in destinationURL: URL,
                                               reservedNames: inout Set<String>) -> URL {
    let fm = FileManager.default
    let flatName = fileURL.lastPathComponent
    var candidate = destinationURL.appendingPathComponent(flatName)
    if !fm.fileExists(atPath: candidate.path), !reservedNames.contains(flatName.lowercased()) {
      return candidate
    }

    let relative = fileURL.path.replacingOccurrences(of: tempDir.path + "/", with: "")
    let flattened = relative.replacingOccurrences(of: "/", with: "_")
    candidate = destinationURL.appendingPathComponent(flattened)

    if !fm.fileExists(atPath: candidate.path), !reservedNames.contains(flattened.lowercased()) {
      return candidate
    }

    let base = fileURL.deletingPathExtension().lastPathComponent
    let ext = fileURL.pathExtension
    var counter = 1
    while true {
      let suffix = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
      candidate = destinationURL.appendingPathComponent(suffix)
      if !fm.fileExists(atPath: candidate.path), !reservedNames.contains(suffix.lowercased()) {
        return candidate
      }
      counter += 1
    }
  }
}
