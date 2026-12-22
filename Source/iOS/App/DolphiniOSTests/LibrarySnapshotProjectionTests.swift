// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

/// ICUBE-19K: the snapshot writer resolved every game's custom title, artwork and added date on
/// the main actor, one metadata-store read per game. These pin the two things the fix must keep:
/// the rows are the ones that loop produced, and no lookup runs on the main thread.
final class LibrarySnapshotProjectionTests: XCTestCase {
  private typealias Source = LibrarySnapshotSource<String>

  /// A library large enough to have hung: mixed platforms, some custom titles and covers, some
  /// games with no art at all, a few entries the core could not identify.
  private static func library(count: Int) -> [Source] {
    (0 ..< count).map { index in
      Source(
        gameID: index % 97 == 0 ? "" : String(format: "G%05d", index),
        originalTitle: "Game \(index)",
        filePath: "/Software/game-\(index).rvz",
        platform: index % 5,
        discNumber: index % 2,
        revision: index % 3,
        gametdbID: index % 4 == 0 ? "" : String(format: "T%05d", index),
        countryName: index % 6 == 0 ? "" : "Region \(index % 6)",
        isFavorite: index % 11 == 0,
        hasOriginalCover: index % 3 != 0,
        originalCover: "original-\(index)")
    }
  }

  private static func index(_ source: Source) -> Int { Int(source.originalTitle.dropFirst(5))! }
  private static func customTitle(_ source: Source) -> String? {
    index(source) % 7 == 0 ? "Custom \(index(source))" : nil
  }

  private static func customCover(_ source: Source) -> String? {
    index(source) % 9 == 0 ? "custom-\(index(source))" : nil
  }

  private static func addedDate(_ path: String) -> Date? {
    path.hasSuffix("0.rvz") ? nil : Date(timeIntervalSince1970: TimeInterval(path.count * 1000))
  }

  private static let lookups = LibrarySnapshotLookups<String>(
    customTitle: customTitle, customCover: customCover, addedDate: addedDate)

  /// `LibrarySnapshotWriter.writeNow` as it was, with `item.title`, `item.hasCoverArt` and
  /// `item.coverImage` written out as what `TVGameItem` computes for them.
  private static func rowsFromTheOldLoop(_ items: [Source], lastPlayed: [String: Date])
    -> (rows: [LibrarySnapshotRow], covers: [String: String]) {
    var rows: [LibrarySnapshotRow] = []
    var covers: [String: String] = [:]
    for item in items {
      let gameID = item.gameID
      guard !gameID.isEmpty else { continue }
      let hasCover = customCover(item) != nil || item.hasOriginalCover
      rows.append(LibrarySnapshotRow(
        gameID: gameID,
        title: customTitle(item) ?? item.originalTitle,
        filePath: item.filePath,
        platform: item.platform,
        gametdbID: item.gametdbID,
        countryName: item.countryName,
        lastPlayed: lastPlayed[gameID],
        isFavorite: item.isFavorite,
        dateAdded: addedDate(item.filePath),
        hasCover: hasCover))
      if hasCover { covers[gameID] = customCover(item) ?? item.originalCover }
    }
    return (rows, covers)
  }

  func test_aLargeLibrary_projectsTheRowsTheMainThreadLoopProduced() {
    let library = Self.library(count: 5000)
    let lastPlayed = Dictionary(uniqueKeysWithValues: library.filter { !$0.gameID.isEmpty && Self.index($0) % 13 == 0 }
      .map { ($0.gameID, Date(timeIntervalSince1970: TimeInterval(Self.index($0)))) })

    let projected = LibrarySnapshotProjection.project(library, lastPlayed: lastPlayed, lookups: Self.lookups)
    let expected = Self.rowsFromTheOldLoop(library, lastPlayed: lastPlayed)

    XCTAssertEqual(projected.rows.count, 5000 - 52, "entries with no game ID are left out")
    XCTAssertEqual(projected.rows, expected.rows)
    XCTAssertEqual(projected.covers.map(\.gameID), expected.rows.filter(\.hasCover).map(\.gameID),
                   "one cover per row that says it has one, in row order")
    XCTAssertEqual(Dictionary(uniqueKeysWithValues: projected.covers.map { ($0.gameID, $0.cover) }), expected.covers)
  }

  /// The property that removes the hang: the writer reads only `LibrarySnapshotSource` values on
  /// the main actor and calls `project` from its background task, so every lookup, which in the
  /// app reads a metadata shard or a file's creation date, happens off the main thread.
  @MainActor
  func test_aLargeLibrary_makesNoLookupOnTheMainThread() async {
    final class Probe: @unchecked Sendable {
      private let lock = NSLock()
      private(set) var calls = 0
      private(set) var onMain = 0
      func record() {
        lock.lock()
        calls += 1
        if Thread.isMainThread { onMain += 1 }
        lock.unlock()
      }
    }
    let probe = Probe()
    // Built on the main actor, as the writer builds them from TVGameItem.
    let library = Self.library(count: 5000)
    XCTAssertEqual(probe.calls, 0, "reading the sources makes no lookup")

    let rows = await Task.detached(priority: .utility) {
      LibrarySnapshotProjection.project(library, lastPlayed: [:], lookups: LibrarySnapshotLookups(
        customTitle: { probe.record()
          return Self.customTitle($0)
        },
        customCover: { probe.record()
          return Self.customCover($0)
        },
        addedDate: { probe.record()
          return Self.addedDate($0)
        })).rows
    }.value

    XCTAssertEqual(rows.count, 5000 - 52)
    XCTAssertEqual(probe.calls, rows.count * 3, "one title, cover and date lookup per game, none repeated")
    XCTAssertEqual(probe.onMain, 0)
  }
}
