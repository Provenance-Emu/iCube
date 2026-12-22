// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

/// ICUBE-18S: after an import the library walked the whole software folder on the main actor to
/// stamp new files, and hung for 4.2 seconds inside the directory enumerator.
final class LibraryAddedDateStoreTests: XCTestCase {
  private var folder: URL!
  private var defaults: UserDefaults!
  private var suiteName: String!

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent("added-dates-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    suiteName = "LibraryAddedDateStoreTests.\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: folder)
    defaults.removePersistentDomain(forName: suiteName)
  }

  /// A software folder with `count` games: every fourth one imported long ago, every fifth one
  /// already recorded, plus files that are not games and a nested folder.
  private func makeLibrary(count: Int, now: Date) throws -> (recent: Set<String>, recorded: [String: Date]) {
    let fm = FileManager.default
    let nested = folder.appendingPathComponent("Wii", isDirectory: true)
    try fm.createDirectory(at: nested, withIntermediateDirectories: true)
    var recent: Set<String> = []
    var recorded: [String: Date] = [:]
    for index in 0 ..< count {
      let directory = index % 2 == 0 ? folder! : nested
      let url = directory.appendingPathComponent("game-\(index).rvz")
      XCTAssertTrue(fm.createFile(atPath: url.path, contents: Data([0x47])))
      let path = url.resolvingSymlinksInPath().path
      if index % 4 == 0 {
        try fm.setAttributes([.creationDate: now.addingTimeInterval(-3600)], ofItemAtPath: url.path)
      } else if index % 5 == 0 {
        recorded[path] = Date(timeIntervalSince1970: TimeInterval(1_000_000 + index))
      } else {
        recent.insert(path)
      }
      if index % 50 == 0 {
        XCTAssertTrue(fm.createFile(atPath: directory.appendingPathComponent("notes-\(index).txt").path, contents: Data()))
      }
    }
    defaults.set(recorded.mapValues(\.timeIntervalSince1970), forKey: "library_added_dates_v1")
    return (recent, recorded)
  }

  private func storedDates() -> [String: Date] {
    (defaults.dictionary(forKey: "library_added_dates_v1") as? [String: TimeInterval] ?? [:])
      .reduce(into: [:]) { $0[URL(fileURLWithPath: $1.key).resolvingSymlinksInPath().path] = Date(timeIntervalSince1970: $1.value) }
  }

  private static func isGame(_ url: URL) -> Bool { url.pathExtension == "rvz" }

  func test_aLargeFolder_stampsOnlyRecentUnrecordedGames() throws {
    let now = Date()
    let library = try makeLibrary(count: 2000, now: now)

    LibraryAddedDateStore.recordRecentImports(inFolder: folder.path, now: now, defaults: defaults, isSoftwareFile: Self.isGame)

    let stored = storedDates()
    XCTAssertEqual(Set(stored.keys), library.recent.union(library.recorded.keys))
    for path in library.recent {
      XCTAssertEqual(stored[path]?.timeIntervalSince1970 ?? 0, now.timeIntervalSince1970, accuracy: 0.001)
    }
    for (path, date) in library.recorded { XCTAssertEqual(stored[path], date, "a recorded date is kept") }
  }

  /// What the library view now awaits: the scan runs off the main thread, and the dates are
  /// stored by the time it returns, so the rescan that follows sorts with them.
  @MainActor
  func test_offMainScan_neverTouchesTheMainThread_andFinishesBeforeItReturns() async throws {
    final class Probe: @unchecked Sendable {
      private let lock = NSLock()
      private(set) var files = 0
      private(set) var onMain = 0
      func record() {
        lock.lock()
        files += 1
        if Thread.isMainThread { onMain += 1 }
        lock.unlock()
      }
    }
    let probe = Probe()
    let now = Date()
    let library = try makeLibrary(count: 2000, now: now)

    await LibraryAddedDateStore.recordRecentImportsInSoftwareFolderOffMain(
      inFolder: folder.path, defaults: defaults, isSoftwareFile: { url in
        probe.record()
        return Self.isGame(url)
      })

    XCTAssertEqual(probe.files, 2000 + 40, "every regular file in the folder was examined")
    XCTAssertEqual(probe.onMain, 0)
    XCTAssertEqual(Set(storedDates().keys), library.recent.union(library.recorded.keys))
  }

  func test_resolver_matchesResolvedAddedDate() throws {
    let recordedPath = folder.appendingPathComponent("recorded.rvz").path
    let unrecordedPath = folder.appendingPathComponent("unrecorded.rvz").path
    XCTAssertTrue(FileManager.default.createFile(atPath: unrecordedPath, contents: Data()))
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    LibraryAddedDateStore.record(path: recordedPath, date: date, defaults: defaults)

    let resolver = LibraryAddedDateStore.Resolver(defaults: defaults)
    XCTAssertEqual(resolver.resolvedAddedDate(forPath: recordedPath), date)
    XCTAssertEqual(resolver.resolvedAddedDate(forPath: "file://" + recordedPath), date)
    XCTAssertEqual(resolver.resolvedAddedDate(forPath: unrecordedPath), LibraryAddedDateStore.filesystemAddedDate(forPath: unrecordedPath))
    XCTAssertNotNil(resolver.resolvedAddedDate(forPath: unrecordedPath))
    XCTAssertNil(resolver.resolvedAddedDate(forPath: folder.appendingPathComponent("missing.rvz").path))
  }
}
