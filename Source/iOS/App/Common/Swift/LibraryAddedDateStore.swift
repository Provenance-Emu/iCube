// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Persists when each local ROM path was added to the library. File mtimes often
/// reflect the original disc image timestamp, not the import time.
enum LibraryAddedDateStore {
  private static let defaultsKey = "library_added_dates_v1"
  /// Serializes read-modify-write of the stored map: the recent-import scan runs off the main
  /// actor while an import can record a path on it.
  private static let writeLock = NSLock()

  /// Records or refreshes the import timestamp for a local filesystem path.
  static func record(path: String, date: Date = Date(), defaults: UserDefaults = SharedDefaults.suite) {
    let key = normalize(path)
    guard !key.isEmpty else { return }
    writeLock.lock()
    defer { writeLock.unlock() }
    var map = load(defaults)
    map[key] = date.timeIntervalSince1970
    save(map, defaults)
  }

  /// Lookup for sort/display; tries normalized path and bare path variants.
  static func addedDate(forPath path: String, defaults: UserDefaults = SharedDefaults.suite) -> Date? {
    addedDate(forPath: path, in: load(defaults))
  }

  private static func addedDate(forPath path: String, in map: [String: TimeInterval]) -> Date? {
    let key = normalize(path)
    if let t = map[key] { return Date(timeIntervalSince1970: t) }
    if path.hasPrefix("/"), let t = map[path] { return Date(timeIntervalSince1970: t) }
    if let url = URL(string: path), url.isFileURL {
      let p = url.path
      if let t = map[p] { return Date(timeIntervalSince1970: t) }
    }
    return nil
  }

  /// File creation in the sandbox (import time on iOS) when no explicit record exists.
  /// Never uses modification date — ROM copies preserve the source mtime from the PC.
  static func filesystemAddedDate(forPath path: String) -> Date? {
    let url = URL(fileURLWithPath: path)
    if let values = try? url.resourceValues(forKeys: [.creationDateKey]) {
      return values.creationDate
    }
    if let attrs = try? FileManager.default.attributesOfItem(atPath: path) {
      return attrs[.creationDate] as? Date
    }
    return nil
  }

  /// Best available "date added" for sorting.
  static func resolvedAddedDate(forPath path: String) -> Date? {
    if let stored = addedDate(forPath: path) { return stored }
    return filesystemAddedDate(forPath: path)
  }

  /// `resolvedAddedDate` for many paths against one read of the stored map. The fallback reads
  /// each file's creation date, so a pass over the library belongs off the main actor.
  struct Resolver: Sendable {
    private let stored: [String: TimeInterval]

    init(defaults: UserDefaults = SharedDefaults.suite) {
      stored = LibraryAddedDateStore.load(defaults)
    }

    func resolvedAddedDate(forPath path: String) -> Date? {
      LibraryAddedDateStore.addedDate(forPath: path, in: stored) ?? LibraryAddedDateStore.filesystemAddedDate(forPath: path)
    }
  }

  /// After an import burst, stamp software files that landed recently but lack a stored date.
  ///
  /// Walks the whole software folder and reads every file's attributes. ICUBE-18S: called on the
  /// main actor it hung an iPad for 4.2 seconds inside the directory enumerator, so UI code awaits
  /// `recordRecentImportsInSoftwareFolderOffMain()` instead.
  static func recordRecentImportsInSoftwareFolder(within seconds: TimeInterval = 300) {
    recordRecentImports(inFolder: UserFolderUtil.getSoftwareFolder(), within: seconds)
  }

  /// The same scan on a background task; returns once the dates are stored. `folder` defaults to
  /// the software folder, resolved on that task.
  static func recordRecentImportsInSoftwareFolderOffMain(
    inFolder folder: String? = nil,
    within seconds: TimeInterval = 300,
    defaults: UserDefaults = SharedDefaults.suite,
    isSoftwareFile: @escaping @Sendable (URL) -> Bool = { ImportableFileTypes.isSoftwareFile($0) }
  ) async {
    // UserDefaults is thread-safe but not declared Sendable.
    struct Store: @unchecked Sendable { let defaults: UserDefaults }
    let store = Store(defaults: defaults)
    await Task.detached(priority: .userInitiated) {
      recordRecentImports(inFolder: folder ?? UserFolderUtil.getSoftwareFolder(), within: seconds,
                          defaults: store.defaults, isSoftwareFile: isSoftwareFile)
    }.value
  }

  static func recordRecentImports(
    inFolder folder: String,
    within seconds: TimeInterval = 300,
    now: Date = Date(),
    defaults: UserDefaults = SharedDefaults.suite,
    isSoftwareFile: (URL) -> Bool = ImportableFileTypes.isSoftwareFile
  ) {
    let root = URL(fileURLWithPath: folder, isDirectory: true)
    let fm = FileManager.default
    guard fm.fileExists(atPath: folder) else { return }
    let cutoff = now.addingTimeInterval(-seconds)

    guard let enumerator = fm.enumerator(
      at: root,
      includingPropertiesForKeys: [.isRegularFileKey, .creationDateKey],
      options: [.skipsHiddenFiles]
    ) else { return }

    let known = load(defaults)
    var recent: [String] = []
    for case let url as URL in enumerator {
      let isRegular = (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
      guard isRegular, isSoftwareFile(url) else { continue }
      let path = url.path
      if addedDate(forPath: path, in: known) != nil { continue }
      let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
      guard let created, created >= cutoff else { continue }
      recent.append(path)
    }
    guard !recent.isEmpty else { return }

    // One write for the scan. A path recorded while it ran (an import finishing on the main
    // actor) keeps the date it was given.
    writeLock.lock()
    defer { writeLock.unlock() }
    var map = load(defaults)
    for path in recent where addedDate(forPath: path, in: map) == nil {
      let key = normalize(path)
      guard !key.isEmpty else { continue }
      map[key] = now.timeIntervalSince1970
    }
    save(map, defaults)
  }

  private static func normalize(_ path: String) -> String {
    if path.hasPrefix("file://"), let url = URL(string: path), url.isFileURL {
      return url.path
    }
    return (path as NSString).standardizingPath
  }

  private static func load(_ defaults: UserDefaults) -> [String: TimeInterval] {
    defaults.dictionary(forKey: defaultsKey) as? [String: TimeInterval] ?? [:]
  }

  private static func save(_ map: [String: TimeInterval], _ defaults: UserDefaults) {
    defaults.set(map, forKey: defaultsKey)
  }
}

@objcMembers
final class LibraryAddedDateStoreBridge: NSObject {
  static func recordPath(_ path: String) {
    LibraryAddedDateStore.record(path: path)
  }
}
