// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Drives one mod file from "Download" to installed: fetch, verify, unpack, classify, then run
/// whichever installs the user picks.
///
/// A model outlives the screen that shows it: `ModInstallCenter` keeps it while it has work or a
/// download worth keeping, and `ModInstallLedger` remembers the rest across launches.
@MainActor
final class ModInstallModel: ObservableObject {
  enum Phase: Equatable {
    case idle
    case downloading(Double)
    case verifying
    case extracting
    case ready(ModPackageClassification)
    case failed(String)
  }

  /// Where a file sits in the browser's lists.
  enum Status: Equatable {
    case none
    case downloading(Double)
    case preparing
    case downloaded
    case installed
  }

  let file: GameBananaFile
  let modName: String
  /// The catalogue game the file was found under.
  let bananaGameID: Int?
  /// The library game the user came from or owns, if any. Follows the screen that shows the file.
  @Published private(set) var ownedGame: ModLibraryGame?

  @Published private(set) var phase: Phase = .idle
  /// What has been installed so far, one line each. Survives a relaunch.
  @Published private(set) var log: [String] = []
  @Published private(set) var isInstalling = false
  /// Indices into the classification's kinds that were installed from this download.
  @Published private(set) var installedKinds: Set<Int> = []
  /// The names of the codes in each Gecko file of the download.
  @Published private(set) var codeNames: [ModCodeFormat: [URL: [String]]] = [:]
  /// Set when a download needs the user's go-ahead because of its size.
  @Published var largeDownloadBytes: Int64?
  /// Set after a texture pack went in while custom textures are off.
  @Published var offerCustomTextures = false
  /// Set after Gecko codes went in while cheats are off globally.
  @Published var offerCheats = false
  /// Set after a Riivolution pack went in for a library game, to offer playing with it.
  @Published var offerPlayWithMods = false

  private let handler: any ModInstallHandling
  private let downloader: ModDownloadManager
  private let ledger: ModInstallLedger
  /// Title code of the catalogue game, for when the user owns no copy.
  private var catalogueTitleCode: String?
  /// What was installed from this download, by `kindKey`, which outlasts a relaunch and a
  /// reclassification where an index does not.
  private var installedKeys: Set<String> = []
  private(set) var workDirectory: URL
  private var downloadTask: Task<Void, Never>?
  private var keepsExtractedFiles = false
  private var didRestore = false
  /// True while `restoreIfNeeded` is looking at a kept download, which nothing may delete meanwhile.
  private var isRestoring = false
  /// Set by `downloadAgain`: the next `start()` replaces the unpacked download.
  private var replacesDownload = false
  /// Set when Download was tapped before the ledger was read: the download starts once it has been.
  private var startsAfterRestore = false

  private nonisolated static let extractedFolderName = "extracted"
  private static let titleCodeLength = 3
  private nonisolated static let maxNestedArchives = 8
  private nonisolated static let maxNestedArchiveBytes: Int64 = 512 * 1024 * 1024

  init(file: GameBananaFile, modName: String = "", bananaGameID: Int? = nil, titleCode: String? = nil,
       ownedGame: ModLibraryGame?, handler: any ModInstallHandling,
       downloader: ModDownloadManager = .background, ledger: ModInstallLedger = .shared) {
    self.file = file
    self.modName = modName.isEmpty ? file.fileName : modName
    self.bananaGameID = bananaGameID
    self.catalogueTitleCode = titleCode
    self.ownedGame = ownedGame
    self.handler = handler
    self.downloader = downloader
    self.ledger = ledger
    self.workDirectory = ModDownloadManager.makeWorkDirectory(forFileID: file.id)
  }

  /// Why this file cannot be installed here, or nil when it can.
  nonisolated static func blockedReason(for file: GameBananaFile) -> String? {
    if file.downloadURL == nil { return L("GameBanana lists no download link for this file.") }
    return nil
  }

  var status: Status {
    switch phase {
    case .downloading(let fraction): return .downloading(fraction)
    case .verifying, .extracting: return .preparing
    case .ready: return log.isEmpty ? .downloaded : .installed
    case .idle, .failed: return log.isEmpty ? .none : .installed
    }
  }

  /// True while the model has something a screen would want to come back to.
  var isWorthKeeping: Bool {
    switch phase {
    case .downloading, .verifying, .extracting, .ready: return true
    case .idle, .failed: return isInstalling || isRestoring
    }
  }

  /// True once the unpacked files were handed to the disc-patch flow, which reads them later.
  var holdsFilesForAnotherFlow: Bool { keepsExtractedFiles }

  private var downloadKey: String { String(file.id) }

  /// The game the files are for: the user's copy, else the catalogue's.
  private var titleCode: String? {
    if let owned = ownedGame?.gameID, owned.count >= Self.titleCodeLength { return String(owned.prefix(Self.titleCodeLength)) }
    return catalogueTitleCode
  }

  // MARK: - Restoring

  /// Picks up where an earlier visit, or an earlier launch, left this file: a transfer still under
  /// way, a download that finished while the app was away, an unpacked download, or the list of
  /// what was installed from it.
  func restoreIfNeeded() async {
    guard !didRestore else { return }
    didRestore = true
    isRestoring = true
    await restore()
    isRestoring = false
    guard startsAfterRestore else { return }
    startsAfterRestore = false
    start()
  }

  private func restore() async {
    guard case .idle = phase, let record = ledger.record(forFileID: file.id) else { return }
    log = record.installed
    installedKeys = Set(record.installedKinds ?? [])
    guard let folder = record.workFolder else { return }
    let directory = ModDownloadManager.downloadsDirectory.appendingPathComponent(folder, isDirectory: true)
    let fileManager = FileManager.default

    if record.stage == .downloading {
      let archive = directory.appendingPathComponent(file.fileName)
      let isRunning = await downloader.isDownloading(key: downloadKey)
      guard case .idle = phase else { return }
      if isRunning {
        workDirectory = directory
        begin(finishedArchive: nil)
        return
      }
      if fileManager.fileExists(atPath: archive.path) {
        workDirectory = directory
        begin(finishedArchive: archive)
        return
      }
    }
    // Unpacking deletes the archive last, so an unpacked folder with no archive beside it is whole,
    // even when the app was ended before the ledger heard of it.
    if fileManager.fileExists(atPath: directory.appendingPathComponent(Self.extractedFolderName, isDirectory: true).path) {
      workDirectory = directory
      let classification = await classifyUnpacked()
      guard case .idle = phase else { return }
      present(classification)
      return
    }
    // Nothing of the download is left: keep only what was installed from it. A transfer that
    // reports in later is dropped rather than filed where nobody looks.
    try? fileManager.removeItem(at: directory)
    downloader.discardTransfer(key: downloadKey)
    forgetDownload()
  }

  /// Classifies the unpacked download for the current game, again if the game changed meanwhile.
  private func classifyUnpacked() async -> ModPackageClassification {
    let extracted = extractedRoot
    while true {
      let gameID = ownedGame?.gameID
      let classification = await Task.detached(priority: .userInitiated) {
        ModPackageClassifier.classify(extractedRoot: extracted, gameID: gameID)
      }.value
      if ownedGame?.gameID == gameID { return classification }
    }
  }

  private var extractedRoot: URL {
    workDirectory.appendingPathComponent(Self.extractedFolderName, isDirectory: true)
  }

  /// A screen opened this file for `game`. An install uses the game of the screen in front, not
  /// the one the download was first opened for.
  func update(ownedGame game: ModLibraryGame?, titleCode: String?) {
    if catalogueTitleCode == nil { catalogueTitleCode = titleCode }
    guard let game, game != ownedGame, !isInstalling else { return }
    ownedGame = game
    offerPlayWithMods = false
    guard case .ready = phase else { return }
    // Loose textures and the like are filed under the game's id.
    Task {
      let classification = await classifyUnpacked()
      guard case .ready = phase, !isInstalling else { return }
      present(classification)
    }
  }

  // MARK: - Download

  func requestStart() {
    let available = ModDownloadPolicy.availableBytes(at: URL(fileURLWithPath: UserFolderUtil.getUserFolder()))
    switch ModDownloadPolicy.verdict(fileSize: file.size, availableBytes: available) {
    case .allowed:
      start()
    case .confirmLargeDownload(let bytes):
      largeDownloadBytes = bytes
    case .insufficientSpace(let needed, let available):
      let message = String(format: L("Not enough free space: this needs about %@ and %@ is available."),
                           Self.formatted(needed), Self.formatted(available))
      // An unpacked download stays as it is when its replacement cannot start.
      if case .ready = phase {
        replacesDownload = false
        ModBrowserPresenter.shared.notice = message
      } else {
        phase = .failed(message)
      }
    }
  }

  func start() {
    // The ledger may know of a transfer or a download for this file: it is read first, so the
    // download continues in its folder instead of starting beside it.
    if isRestoring {
      startsAfterRestore = true
      return
    }
    if !didRestore, ledger.record(forFileID: file.id) != nil {
      startsAfterRestore = true
      Task { await restoreIfNeeded() }
      return
    }
    switch phase {
    case .idle, .failed: break
    case .ready:
      guard replacesDownload, !isInstalling, !keepsExtractedFiles else { return }
      removeWorkFolder()
      workDirectory = ModDownloadManager.makeWorkDirectory(forFileID: file.id)
      codeNames = [:]
    case .downloading, .verifying, .extracting: return
    }
    replacesDownload = false
    didRestore = true
    begin(finishedArchive: nil)
  }

  /// Downloads the file again over an unpacked copy, e.g. after the mod was updated.
  func downloadAgain() {
    guard case .ready = phase, !isInstalling, !keepsExtractedFiles else { return }
    // The copy at hand is deleted only once the new download really starts: after the space
    // check, and after the user agreed to a large one.
    replacesDownload = true
    requestStart()
  }

  func cancel() {
    downloadTask?.cancel()
  }

  private func begin(finishedArchive: URL?) {
    phase = finishedArchive == nil ? .downloading(0) : .verifying
    installedKinds = []
    installedKeys = []
    remember(stage: .downloading)
    downloadTask = Task { [weak self] in await self?.run(finishedArchive: finishedArchive) }
  }

  private func run(finishedArchive: URL?) async {
    defer { downloadTask = nil }
    do {
      try Task.checkCancellation()
      let archive: URL
      if let finishedArchive {
        archive = finishedArchive
      } else {
        archive = try await downloader.download(file, into: workDirectory) { [weak self] fraction in
          Task { @MainActor in
            guard let self, case .downloading = self.phase else { return }
            self.phase = .downloading(fraction)
          }
        }
      }
      try Task.checkCancellation()
      // The transfer may have ended while iCube was in the background: ask for time to unpack it.
      let background = BackgroundTime(name: "iCube.mod-unpack")
      defer { background.end() }
      phase = .verifying
      let expected = file.md5
      try await Task.detached(priority: .userInitiated) {
        try ModDownloadPolicy.verifyChecksum(of: archive, expected: expected)
      }.value
      try Task.checkCancellation()
      phase = .extracting
      try await Task.detached(priority: .userInitiated) {
        _ = try Self.unpack(archive, in: archive.deletingLastPathComponent())
      }.value
      try Task.checkCancellation()
      let classification = await classifyUnpacked()
      try Task.checkCancellation()
      present(classification)
    } catch is CancellationError {
      removeWorkFolder()
      forgetDownload()
      phase = .idle
    } catch {
      removeWorkFolder()
      forgetDownload()
      phase = .failed(error.localizedDescription)
    }
  }

  private func present(_ classification: ModPackageClassification) {
    var names: [ModCodeFormat: [URL: [String]]] = [:]
    for case .codes(let codesFile, let format) in classification.kinds {
      names[format, default: [:]][codesFile] = (try? ModContentInstaller.geckoText(of: codesFile)).map { GeckoCodeParser.parse($0, format: format).map(\.name) } ?? []
    }
    codeNames = names
    if let game = ownedGame {
      for kind in classification.kinds {
        guard case .codes(let file, let format) = kind,
              let current = kindKey(of: kind), let legacy = kindKey(of: kind, legacy: true),
              let codes = names[format]?[file], !codes.isEmpty else { continue }
        let wholeFile = installedKeys.contains(legacy)
        let claimed = codes.indices.filter { wholeFile || installedKeys.contains("single:\($0):\(legacy)") }
        guard !claimed.isEmpty else { continue }
        // Older receipts had no revision. Only carry over codes present for this copy of the game.
        let store: any GeckoCodeStoring = format == .gecko ? CoreGeckoStore() : CoreActionReplayStore()
        let existing = Set(store.codeNames(gameID: game.gameID, revision: game.revision))
        let verified = claimed.filter { existing.contains(codes[$0]) }
        for index in verified { installedKeys.insert("single:\(index):\(current)") }
        if verified.count == codes.count { installedKeys.insert(current) }
        installedKeys.remove(legacy)
        for index in claimed { installedKeys.remove("single:\(index):\(legacy)") }
      }
    }
    installedKinds = Set(classification.kinds.indices.filter { index in
      kindKey(of: classification.kinds[index]).map(installedKeys.contains) ?? false
    })
    phase = .ready(classification)
    remember(stage: log.isEmpty ? .downloaded : .installed)
  }

  /// Extracts an archive next to itself (or files a bare download under the same folder) and deletes the archive.
  private nonisolated static func unpack(_ archive: URL, in directory: URL) throws -> URL {
    let fm = FileManager.default
    let extracted = directory.appendingPathComponent(extractedFolderName, isDirectory: true)
    try? fm.removeItem(at: extracted)
    if ImportableFileTypes.archiveKind(for: archive) != nil {
      try ZipImportHelper.extractArchive(at: archive, to: extracted)
      expandNestedArchives(in: extracted)
    } else {
      try fm.createDirectory(at: extracted, withIntermediateDirectories: true)
      try fm.moveItem(at: archive, to: extracted.appendingPathComponent(archive.lastPathComponent))
    }
    try? fm.removeItem(at: archive)
    return extracted
  }

  /// Unpacks archives found inside the download, one level deep, each into a folder named after
  /// it. Mods are often a zip of zips ("Voice Packs.rar" beside the files). An archive that cannot
  /// be opened stays where it is, and the classifier then says so.
  nonisolated static func expandNestedArchives(in root: URL) {
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return }
    var archives: [URL] = []
    for case let url as URL in enumerator where ImportableFileTypes.archiveKind(for: url) != nil {
      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
      if values?.isRegularFile == true, Int64(values?.fileSize ?? 0) <= maxNestedArchiveBytes { archives.append(url) }
    }
    for archive in archives.sorted(by: { $0.path < $1.path }).prefix(maxNestedArchives) {
      var target = archive.deletingPathExtension()
      if fm.fileExists(atPath: target.path) { target = archive.deletingLastPathComponent().appendingPathComponent(target.lastPathComponent + "-contents") }
      do {
        try ZipImportHelper.extractArchive(at: archive, to: target)
        try? fm.removeItem(at: archive)
      } catch {
        try? fm.removeItem(at: target)
      }
    }
  }

  // MARK: - Installing

  /// The kinds "Install All" would run: everything but disc patches, which need the user to pick
  /// a game and a destination, and what cannot be installed at all.
  func installableKinds(in classification: ModPackageClassification) -> [Int] {
    classification.kinds.indices.filter { index in
      guard !installedKinds.contains(index) else { return false }
      switch classification.kinds[index] {
      case .textures, .riivolution, .gameFiles: return true
      case .codes: return ownedGame != nil
      case .discPatch, .unsupported: return false
      }
    }
  }

  func install(kindAt index: Int) {
    guard case .ready(let classification) = phase, classification.kinds.indices.contains(index) else { return }
    perform { try await self.runInstall(of: classification.kinds[index], at: index) }
  }

  /// Installs everything in the download that needs no further choice, one after another. A kind
  /// that fails is reported and the rest still go in.
  func installAll() {
    guard case .ready(let classification) = phase else { return }
    let indices = installableKinds(in: classification)
    perform {
      var failures: [String] = []
      for index in indices {
        do {
          try await self.runInstall(of: classification.kinds[index], at: index)
        } catch {
          failures.append(error.localizedDescription)
        }
      }
      if !failures.isEmpty { ModBrowserPresenter.shared.notice = failures.joined(separator: "\n") }
    }
  }

  private func runInstall(of kind: ModPackageKind, at index: Int) async throws {
    switch kind {
    case .textures(let gameID, let root): try await installTextures(gameID: gameID, root: root)
    case .codes(let file, let format): try installCodes(file: file, format: format, section: index)
    case .riivolution(let root): try await runRiivolutionPackInstall(root: root)
    case .gameFiles(let pack): try await installGameFiles(pack)
    case .discPatch, .unsupported: return
    }
    installedKinds.insert(index)
    if let key = kindKey(of: kind) {
      installedKeys.insert(key)
      remember(stage: .installed)
    }
  }

  /// A name for an installable kind that is the same after a relaunch: what it is and where it
  /// sits in the download.
  private func kindKey(of kind: ModPackageKind, legacy: Bool = false) -> String? {
    func relative(_ url: URL) -> String {
      let root = extractedRoot.standardizedFileURL.path
      let path = url.standardizedFileURL.path
      return path.hasPrefix(root) ? String(path.dropFirst(root.count)) : url.lastPathComponent
    }
    switch kind {
    case .textures(let gameID, let root): return "textures:\(gameID):\(relative(root))"
    case .codes(let codesFile, let format):
      let revision = legacy ? "" : "\(ownedGame?.revision ?? 0):"
      return "\(format.rawValue):\(ownedGame?.gameID ?? ""):\(revision)\(relative(codesFile))"
    case .riivolution(let root): return "riivolution:\(relative(root))"
    case .gameFiles: return "gameFiles"
    case .discPatch, .unsupported: return nil
    }
  }

  private func installTextures(gameID: String, root: URL) async throws {
    guard let texturesRoot = ModContentInstaller.bridgedTexturesRoot() else { throw ModContentInstaller.InstallError.emptyTexturePack }
    let result = try await Task.detached(priority: .userInitiated) {
      try ModContentInstaller.installTextures(from: root, gameID: gameID, texturesRoot: texturesRoot)
    }.value
    var line = String(format: L("Installed %d textures for %@."), result.filesCopied, gameID)
    if let mismatch = Self.regionWarning(packID: gameID, ownedID: ownedGame?.gameID) { line += " " + mismatch }
    record(line)
    if !DOLConfigBridge.gfxHiresTextures() { offerCustomTextures = true }
  }

  func enableCustomTextures() {
    DOLConfigBridge.setGfxHiresTextures(true)
    record(L("Custom textures are on."))
  }

  func enableCheats() {
    DOLConfigBridge.setMainEnableCheats(true)
    record(L("Cheats are on."))
  }

  private func singleCodeKey(section: Int, index: Int) -> String? {
    guard case .ready(let result) = phase, result.kinds.indices.contains(section),
          case .codes = result.kinds[section], let key = kindKey(of: result.kinds[section]) else { return nil }
    return "single:\(index):\(key)"
  }

  func hasInstalledCode(section: Int, index: Int) -> Bool {
    installedKinds.contains(section) || singleCodeKey(section: section, index: index).map(installedKeys.contains) == true
  }

  func installSelectedCodes(section: Int, indices: [Int]) {
    guard case .ready(let result) = phase, result.kinds.indices.contains(section),
          case .codes(let file, let format) = result.kinds[section],
          let names = codeNames[format]?[file] else { return }
    let pending = Set(indices.filter { names.indices.contains($0) && !hasInstalledCode(section: section, index: $0) })
    guard !pending.isEmpty else { return }
    perform {
      try self.installCodes(file: file, format: format, indices: pending, section: section)
      if names.indices.allSatisfy({ self.hasInstalledCode(section: section, index: $0) }),
         let sectionKey = self.kindKey(of: result.kinds[section]) {
        self.installedKeys.insert(sectionKey)
        self.installedKinds.insert(section)
        self.remember(stage: .installed)
      }
    }
  }

  private func installCodes(file codesFile: URL, format: ModCodeFormat, indices: Set<Int>? = nil, section: Int? = nil) throws {
    guard let game = ownedGame else { throw ModContentInstaller.InstallError.geckoNeedsLibraryGame }
    let text = try ModContentInstaller.geckoText(of: codesFile)
    let store: any GeckoCodeStoring = format == .gecko ? CoreGeckoStore() : CoreActionReplayStore()
    let result = try ModContentInstaller.installGecko(text: text, gameID: game.gameID, revision: game.revision,
                                                      store: store, format: format, indices: indices)
    if let section {
      installedKeys.formUnion(result.completedIndices.compactMap { singleCodeKey(section: section, index: $0) })
    }
    let addedMessage = result.added.count == 1 ? L("Added %d cheat code to %@ and turned it on.")
      : L("Added %d cheat codes to %@ and turned them on.")
    var parts = [String(format: addedMessage, result.added.count, game.title)]
    if !result.alreadyPresent.isEmpty {
      parts.append(String(format: L("%d were already there."), result.alreadyPresent.count))
    }
    let stem = (codesFile.lastPathComponent as NSString).deletingPathExtension
    if let mismatch = Self.regionWarning(packID: stem, ownedID: game.gameID) { parts.append(mismatch) }
    if !result.completedIndices.isEmpty {
      record(parts.joined(separator: " "))
    }
    if !result.added.isEmpty, !DOLConfigBridge.mainEnableCheats() { offerCheats = true }
    // Keep this section available for retry. Successfully added names will be skipped next time.
    if !result.rejected.isEmpty {
      throw ModContentInstaller.InstallError.rejectedCodes(file: codesFile.lastPathComponent,
                                                           count: result.rejected.count,
                                                           examples: result.rejected.prefix(3).joined(separator: ", "))
    }
  }

  /// Installs the pack in `root` on its own, for a caller that holds a pack folder and no classification.
  func installRiivolutionPack(root: URL) {
    perform { try await self.runRiivolutionPackInstall(root: root) }
  }

  private func runRiivolutionPackInstall(root: URL) async throws {
    try await Task.detached(priority: .userInitiated) { try ModPackageClassifier.gatherLooseRiivolutionXMLs(in: root) }.value
    record(try await handler.installRiivolutionPack(at: root, named: modName, replacingFolder: nil))
    offerPlayWithMods = ownedGame != nil
  }

  /// Loose game files go in as a Riivolution pack iCube writes around them, so Dolphin's own
  /// patcher swaps them in at boot and "Play with Mods" lists them like any other pack.
  private func installGameFiles(_ downloaded: ModGameFilePack) async throws {
    var pack = downloaded
    var leftOut: [String] = []
    // With the user's disc at hand, leave out what it has no file for, and say so.
    if let game = ownedGame, let discPath = game.discPath {
      let names = await Task.detached(priority: .userInitiated) { DiscImageBridge.fileNames(inImageAtPath: discPath) }.value
      if let names {
        (pack, leftOut) = downloaded.keeping(discFileNames: names)
        if pack.groups.isEmpty {
          throw ModGameFilePackBuilder.BuildError.nothingOnDisc(fileCount: leftOut.count, gameTitle: game.title)
        }
      }
    }
    let plan = try ModGameFilePackBuilder.plan(pack: pack, modName: modName,
                                               packID: ModGameFilePackBuilder.packID(forFileID: file.id), titleCode: titleCode)
    let stage = workDirectory.appendingPathComponent("pack-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: stage) }
    try await Task.detached(priority: .userInitiated) {
      try ModGameFilePackBuilder.stage(plan, in: stage)
    }.value
    // The pack's own folder is replaced, not merged: Dolphin applies every file it finds there,
    // so one left from an earlier version of the mod would still be swapped in.
    _ = try await handler.installRiivolutionPack(at: stage, named: modName, replacingFolder: plan.filesFolder)
    let format = pack.fileCount == 1 ? L("Installed %d game file from %@ as a pack with %d option(s).")
      : L("Installed %d game files from %@ as a pack with %d option(s).")
    var line = String(format: format, pack.fileCount, modName, plan.options.count)
    if !leftOut.isEmpty {
      line += " " + String(format: L("%d were left out because your disc has no file with that name."), leftOut.count)
    }
    record(line)
    offerPlayWithMods = ownedGame != nil
  }

  /// Closes the browser and opens "Play with Mods" for the game the pack was installed for.
  func playWithMods() {
    guard let game = ownedGame else { return }
    ModBrowserPresenter.shared.closeAndShowMods(for: game)
  }

  func presentDiscPatch(_ patches: [URL], suggestedGameID: String?) {
    keepsExtractedFiles = true
    handler.presentDiscPatch(patches, suggestedGameID: suggestedGameID)
  }

  private func perform(_ work: @escaping @MainActor () async throws -> Void) {
    guard !isInstalling else { return }
    isInstalling = true
    Task {
      do {
        try await work()
      } catch {
        ModBrowserPresenter.shared.notice = error.localizedDescription
      }
      isInstalling = false
    }
  }

  /// Warns when a pack made for one region is installed for another. Not blocking: many packs
  /// are region-free in practice and revisions share most files.
  nonisolated static func regionWarning(packID: String, ownedID: String?) -> String? {
    guard packID.count == 6, let ownedID, ownedID.count == 6, packID.uppercased() != ownedID.uppercased(),
          packID.prefix(3) == ownedID.prefix(3) else { return nil }
    return String(format: L("This is for %@ and your game is %@, so it may not apply."), packID, ownedID)
  }

  // MARK: - Memory

  private func record(_ line: String) {
    log.append(line)
    remember(stage: .installed)
  }

  /// Writes this file's state to the ledger.
  private func remember(stage: ModInstallRecord.Stage) {
    ledger.save(ModInstallRecord(
      fileID: file.id, fileName: file.fileName, fileSize: file.size, downloadURL: file.downloadURL, md5: file.md5,
      modName: modName, bananaGameID: bananaGameID, workFolder: workDirectory.lastPathComponent, stage: stage,
      installed: log, installedKinds: installedKeys.sorted(), updatedAt: Date()))
  }

  /// The download is gone: keep the record only for what was installed from it.
  private func forgetDownload() {
    if log.isEmpty {
      ledger.remove(fileID: file.id)
    } else {
      ledger.update(fileID: file.id) { record in
        record.workFolder = nil
        record.installedKinds = nil
        record.stage = .installed
      }
    }
  }

  // MARK: - Cleanup

  /// Called when no screen shows the file any more. A transfer keeps running and an unpacked
  /// download the user has not installed from is kept for their return; a download that is done
  /// with, or never got anywhere, is deleted.
  func cleanUp() {
    guard downloadTask == nil, !isInstalling, !isRestoring else { return }
    switch phase {
    case .ready(let classification):
      // A disc patch is applied in another flow, which this model never hears back from: a
      // download that holds one is kept until the user removes it.
      let holdsPatch = classification.kinds.contains { if case .discPatch = $0 { return true } else { return false } }
      let isSpent = !log.isEmpty && !holdsPatch && installableKinds(in: classification).isEmpty
      if isSpent, !keepsExtractedFiles { discardDownload() }
    case .idle, .failed:
      if !keepsExtractedFiles { removeWorkFolder() }
    case .downloading, .verifying, .extracting:
      break
    }
  }

  /// Deletes the unpacked download and returns to "not downloaded". What was installed stays listed.
  func discardDownload() {
    guard downloadTask == nil, !isInstalling, !isRestoring, !keepsExtractedFiles else { return }
    removeWorkFolder()
    forgetDownload()
    installedKinds = []
    installedKeys = []
    codeNames = [:]
    phase = .idle
  }

  private func removeWorkFolder() {
    try? FileManager.default.removeItem(at: workDirectory)
  }

  nonisolated static func formatted(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }
}

/// Time from the system to finish a short job after the app left the foreground.
@MainActor
private final class BackgroundTime {
  #if canImport(UIKit)
  private var identifier = UIBackgroundTaskIdentifier.invalid

  init(name: String) {
    identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in self?.end() }
  }

  func end() {
    guard identifier != .invalid else { return }
    UIApplication.shared.endBackgroundTask(identifier)
    identifier = .invalid
  }
  #else
  init(name: String) {}
  func end() {}
  #endif
}
