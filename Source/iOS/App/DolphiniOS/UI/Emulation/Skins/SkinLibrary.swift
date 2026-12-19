// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import Foundation
import UniformTypeIdentifiers
import Zip

/// A skin that has been imported and unpacked into the library.
struct InstalledSkin: Identifiable, Equatable {
  /// The skin's `info.json` identifier, which is also the name of its folder in the library.
  let id: String
  let name: String
  let gameType: SkinGameType
  let directory: URL
}

enum SkinImportError: Error, Equatable {
  /// The file is not a zip archive, or could not be unpacked.
  case unreadableArchive
  /// No `info.json` at the archive root or one folder deep.
  case missingInfo
  /// The skin targets a system iCube does not run. Carries the raw `gameTypeIdentifier`.
  case unsupportedGameType(String)
  /// `info.json` is valid but declares no layout this app can use.
  case noUsableLayout
  /// The skin's identifier cannot be used as a folder name.
  case invalidIdentifier
  /// The archive holds an entry that would write outside the extraction folder, or a symbolic link.
  case unsafeArchive

  /// A short sentence for the player; any other error falls back to its own description.
  static func describe(_ error: Error) -> String {
    switch error as? SkinImportError {
    case .unreadableArchive: return L("the file is not a skin archive")
    case .missingInfo: return L("the skin has no readable info.json")
    case .unsupportedGameType(let identifier): return String(format: L("unsupported game type %@"), identifier)
    case .noUsableLayout: return L("the skin has no usable layout")
    case .invalidIdentifier: return L("the skin's identifier is not valid")
    case .unsafeArchive: return L("the archive contains files that are not safe to unpack")
    case nil: return error.localizedDescription
    }
  }
}

/// The skins the player has imported, and which one they picked per pad kind and orientation.
/// Skins live in `<root>/<identifier>/`; the picks live in `<root>/selection.json`.
@MainActor
final class SkinLibrary: ObservableObject {
  static let shared = SkinLibrary(rootURL: defaultRootURL())

  /// File extensions of the archives the system hands to the app (Delta and Manic share the zip layout).
  nonisolated static let archiveExtensions: Set<String> = ["deltaskin", "manicskin"]

  private static let zipExtension = "zip"

  /// The document types the file importer accepts: the types `Info.plist` exports, whatever type the system resolves
  /// each extension to (another app, such as Delta, may declare `.deltaskin` itself, and the file would not conform to
  /// ours), and plain zip archives. `isImportableArchive` vets the pick afterwards.
  static let archiveContentTypes: [UTType] = [
    UTType(exportedAs: "com.joemattiello.iCube.deltaskin"),
    UTType(exportedAs: "com.joemattiello.iCube.manicskin"),
  ] + archiveExtensions.sorted().compactMap { UTType(filenameExtension: $0) } + [.zip]

  /// Posted (object: the library) after the installed skins or a pick change, so a running game rebuilds its
  /// on-screen controller.
  static let didChangeNotification = Notification.Name("DOLSkinLibraryDidChangeNotification")

  private nonisolated static let rootFolderName = "Skins"
  private nonisolated static let selectionFileName = "selection.json"
  /// The store's record of which catalog entries it installed, beside `selection.json`.
  nonisolated static let storeRecordFileName = "store.json"
  /// The store's record of each installed skin's variant family (SkinKit 0.2.0), beside `store.json`.
  nonisolated static let storeFamiliesFileName = "store-families.json"
  private static let identifierKey = "identifier"
  private static let infoFileName = "info.json"
  private static let stagingArchiveName = "archive.zip"
  private static let stagingExtractFolderName = "extracted"
  private static let gameTypeKey = "gameTypeIdentifier"

  @Published private(set) var skins: [InstalledSkin] = []

  private let rootURL: URL
  /// `"<padKind>.<orientation>"`, with a family suffix for a family pick, to the chosen skin's identifier.
  @Published private var selection: [String: String] = [:]

  init(rootURL: URL) {
    self.rootURL = rootURL
    skins = Self.scan(rootURL)
    selection = Self.loadSelection(from: rootURL.appendingPathComponent(Self.selectionFileName))
    migrateLegacyFamilySelections()
  }

  /// Pure path arithmetic, so default arguments can call it off the main actor.
  nonisolated static func defaultRootURL() -> URL {
    URL(fileURLWithPath: UserFolderUtil.getUserFolder()).appendingPathComponent(rootFolderName, isDirectory: true)
  }

  static func isSkinArchive(_ url: URL) -> Bool {
    url.isFileURL && archiveExtensions.contains(url.pathExtension.lowercased())
  }

  /// A skin archive, or a bare zip (skins are zips; some people rename them).
  static func isImportableArchive(_ url: URL) -> Bool {
    isSkinArchive(url) || (url.isFileURL && url.pathExtension.lowercased() == zipExtension)
  }

  // MARK: - Import and delete

  /// Unpacks, validates and installs the skin in `archive`, replacing any installed skin with the same identifier.
  /// With `target`, a skin made for another system is rewritten to it first (`info.json` gets the target's game type
  /// and a suffixed identifier); a skin already of that type is installed as-is. Nothing is left on disk when this throws.
  @discardableResult
  func importSkin(from archive: URL, retargetingTo target: SkinGameType? = nil) throws -> InstalledSkin {
    let fileManager = FileManager.default
    let staging = fileManager.temporaryDirectory.appendingPathComponent("SkinImport-\(UUID().uuidString)", isDirectory: true)
    defer { try? fileManager.removeItem(at: staging) }

    let extracted = staging.appendingPathComponent(Self.stagingExtractFolderName, isDirectory: true)
    do {
      try fileManager.createDirectory(at: extracted, withIntermediateDirectories: true)
      // Zip only opens `.zip` / `.cbz`, and skins arrive as `.deltaskin` / `.manicskin`, so unpack a renamed copy.
      let zipCopy = staging.appendingPathComponent(Self.stagingArchiveName)
      try fileManager.copyItem(at: archive, to: zipCopy)
      // Zip does not reject entries like `../../x`, so vet the entry list before anything is written.
      _ = try ZipEntryScanner.scan(fileAt: zipCopy)
      try Zip.unzipFile(zipCopy, destination: extracted, overwrite: true, password: nil)
    } catch ZipEntryScannerError.unsafeEntry, ZipEntryScannerError.inconsistentDirectory {
      throw SkinImportError.unsafeArchive
    } catch {
      throw SkinImportError.unreadableArchive
    }

    let skinFolder = try Self.skinFolder(in: extracted)
    if let target { try Self.retarget(folder: skinFolder, to: target) }
    return try importUnpackedSkin(from: skinFolder)
  }

  /// Commits a staged skin after background extraction. Callers retain staging cleanup ownership.
  @discardableResult
  func importUnpackedSkin(from skinFolder: URL) throws -> InstalledSkin {
    let fileManager = FileManager.default
    let info = try Self.loadInfo(from: skinFolder)
    guard Self.isUsableFolderName(info.identifier) else { throw SkinImportError.invalidIdentifier }

    let destination = rootURL.appendingPathComponent(info.identifier, isDirectory: true)
    try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
    let replacing = fileManager.fileExists(atPath: destination.path)
    if replacing {
      _ = try fileManager.replaceItemAt(destination, withItemAt: skinFolder)
    } else {
      try fileManager.moveItem(at: skinFolder, to: destination)
    }

    let installed = InstalledSkin(id: info.identifier, name: info.name, gameType: info.gameType, directory: destination)
    // The launch-time bundled import already has validated metadata. Reopening every other
    // skin here can stall the main actor for seconds. Keep the full reconciliation on replacement
    // for case-insensitive volumes where the on-disk spelling of an identifier may differ.
    if replacing {
      skins = Self.scan(rootURL)
    } else {
      var updated = skins.filter { $0.id != installed.id }
      let index = updated.firstIndex { installed.name.localizedCaseInsensitiveCompare($0.name) == .orderedAscending }
      updated.insert(installed, at: index ?? updated.endIndex)
      skins = updated
    }
    migrateLegacyFamilySelections()
    announceChange()
    return installed
  }

  func delete(_ skin: InstalledSkin) throws {
    try FileManager.default.removeItem(at: skin.directory)
    skins = Self.scan(rootURL)
    let cleaned = selection.filter { $0.value != skin.id }
    if cleaned.count != selection.count {
      selection = cleaned
      saveSelection()
    }
    announceChange()
  }

  // MARK: - Selection

  private func selectionKey(_ padKind: TouchOverlayPadKind, _ orientation: TouchOverlayOrientation, _ family: SkinFamily?) -> String {
    let key = TouchOverlayLayoutStore.key(padKind, orientation)
    return family.map { key + "." + $0.rawValue } ?? key
  }

  /// Earlier versions let NES and SNES skins occupy the default slot. Move those picks into their
  /// family slots without replacing a family pick already present in the saved file.
  private func migrateLegacyFamilySelections() {
    var migrated = selection
    for padKind in TouchOverlayPadKind.allCases {
      for orientation in TouchOverlayOrientation.allCases {
        let defaultKey = selectionKey(padKind, orientation, nil)
        guard let id = selection[defaultKey],
              let skin = skins.first(where: { $0.id == id }),
              let family = SkinFamily(gameType: skin.gameType) else { continue }
        let familyKey = selectionKey(padKind, orientation, family)
        if selectedSkin(for: padKind, orientation: orientation, family: family) == nil, skin.gameType.padKinds.contains(padKind) {
          migrated[familyKey] = id
        }
        migrated[defaultKey] = nil
      }
    }
    guard migrated != selection else { return }
    selection = migrated
    saveSelection()
  }

  func selectedSkin(for padKind: TouchOverlayPadKind, orientation: TouchOverlayOrientation, family: SkinFamily? = nil) -> InstalledSkin? {
    guard let id = selection[selectionKey(padKind, orientation, family)] else { return nil }
    return skins.first { $0.id == id && SkinFamily(gameType: $0.gameType) == family && $0.gameType.padKinds.contains(padKind) }
  }

  /// Skip resolving the active pad if neither its family nor the default could have a pick.
  func hasSelection(orientation: TouchOverlayOrientation, family: SkinFamily? = nil) -> Bool {
    TouchOverlayPadKind.allCases.contains {
      selection[selectionKey($0, orientation, family)] != nil || selection[selectionKey($0, orientation, nil)] != nil
    }
  }

  /// Picks or clears a skin for a pad kind, orientation and game family.
  func select(_ skin: InstalledSkin?, for padKind: TouchOverlayPadKind, orientation: TouchOverlayOrientation, family: SkinFamily? = nil) {
    let key = selectionKey(padKind, orientation, family)
    let picked: String?
    if let skin {
      guard skin.gameType.padKinds.contains(padKind), SkinFamily(gameType: skin.gameType) == family else { return }
      picked = skin.id
    } else {
      picked = nil
    }
    // Re-picking what is already picked changes nothing, so a running game keeps its pads.
    guard selection[key] != picked else { return }
    selection[key] = picked
    saveSelection()
    // The selection changed, but the decoded artwork and any pending background scan are still valid.
    NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
  }

  // MARK: - Helpers

  /// A changed library may hold re-imported skins that kept their file names, and a deterministic zip even keeps their
  /// modification times, so the caches keyed on those would serve the old skin.
  private func announceChange() {
    SkinAssetRenderer.clearCache()
    SkinMount.clearInfoCache()
    NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
  }

  /// The folder holding `info.json`: the archive root, or the single folder beside any `__MACOSX` litter.
  private static func skinFolder(in extracted: URL) throws -> URL {
    let fileManager = FileManager.default
    if fileManager.fileExists(atPath: extracted.appendingPathComponent(infoFileName).path) { return extracted }
    let children = (try? fileManager.contentsOfDirectory(at: extracted, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
    for child in children {
      let isDirectory = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
      if isDirectory, fileManager.fileExists(atPath: child.appendingPathComponent(infoFileName).path) { return child }
    }
    throw SkinImportError.missingInfo
  }

  /// Rewrites `info.json` so the skin declares `target`: the Manic game type, and the identifier with the target's
  /// suffix. Comments are stripped and the JSON re-serialised; assets are untouched. No-op when the skin already
  /// declares `target`.
  private static func retarget(folder: URL, to target: SkinGameType) throws {
    let infoURL = folder.appendingPathComponent(infoFileName)
    guard let raw = try? Data(contentsOf: infoURL),
          let data = try? SkinInfo.stripComments(raw),
          var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let identifier = json[identifierKey] as? String else { throw SkinImportError.missingInfo }
    if let current = json[gameTypeKey] as? String, SkinGameType(identifier: current) == target { return }
    json[gameTypeKey] = target.manicIdentifier
    json[identifierKey] = identifier + target.retargetSuffix
    let rewritten = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
    try rewritten.write(to: infoURL, options: .atomic)
  }

  private static func loadInfo(from folder: URL) throws -> SkinInfo {
    do {
      return try SkinInfo.load(directory: folder)
    } catch SkinInfoError.noUsableRepresentation {
      throw SkinImportError.noUsableLayout
    } catch {
      if let identifier = rawGameTypeIdentifier(in: folder), SkinGameType(identifier: identifier) == nil {
        throw SkinImportError.unsupportedGameType(identifier)
      }
      throw SkinImportError.missingInfo
    }
  }

  private static func rawGameTypeIdentifier(in folder: URL) -> String? {
    guard let raw = try? Data(contentsOf: folder.appendingPathComponent(infoFileName)),
          let data = try? SkinInfo.stripComments(raw),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return json[gameTypeKey] as? String
  }

  /// An identifier becomes a folder name, so it must not be able to climb out of the library or hide.
  private static func isUsableFolderName(_ name: String) -> Bool {
    !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && name.lowercased() != selectionFileName
      && name.lowercased() != storeRecordFileName && name.lowercased() != storeFamiliesFileName
      && ZipEntryScanner.isSafeRelativePath(name)
  }

  private static func scan(_ root: URL) -> [InstalledSkin] {
    let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
    return folders.compactMap { folder in
      guard let info = try? SkinInfo.load(directory: folder) else { return nil }
      return InstalledSkin(id: folder.lastPathComponent, name: info.name, gameType: info.gameType, directory: folder)
    }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  private static func loadSelection(from url: URL) -> [String: String] {
    guard let data = try? Data(contentsOf: url) else { return [:] }
    return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
  }

  private func saveSelection() {
    try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    guard let data = try? JSONEncoder().encode(selection) else { return }
    try? data.write(to: rootURL.appendingPathComponent(Self.selectionFileName), options: .atomic)
  }
}
#endif
