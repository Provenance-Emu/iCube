// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What the snapshot needs from one library item, read on the main actor from values the item
/// already holds. Nothing here touches a file.
struct LibrarySnapshotSource<Cover> {
  let gameID: String
  /// The core's title, before a custom metadata edit.
  let originalTitle: String
  let filePath: String
  /// `DiscIO::Platform` raw value.
  let platform: Int
  let discNumber: Int
  let revision: Int
  let gametdbID: String
  let countryName: String
  let isFavorite: Bool
  /// Whether `originalCover` is real art and not the NoCover placeholder.
  let hasOriginalCover: Bool
  let originalCover: Cover
}

// The cover is a UIImage, which is safe to hand to another thread once it is no longer mutated.
extension LibrarySnapshotSource: @unchecked Sendable {}

/// One game as the snapshot stores it, with the custom title, artwork and added date resolved.
struct LibrarySnapshotRow: Equatable {
  let gameID: String
  let title: String
  let filePath: String
  let platform: Int
  let gametdbID: String
  let countryName: String
  let lastPlayed: Date?
  let isFavorite: Bool
  let dateAdded: Date?
  let hasCover: Bool
}

/// The per-game lookups that read files: a metadata shard for the custom title and artwork, and
/// the ROM's creation date when no import date was recorded.
struct LibrarySnapshotLookups<Cover> {
  var customTitle: (LibrarySnapshotSource<Cover>) -> String?
  var customCover: (LibrarySnapshotSource<Cover>) -> Cover?
  var addedDate: (_ filePath: String) -> Date?
}

/// Resolves the library's items into snapshot rows.
///
/// ICUBE-19K: `LibrarySnapshotWriter.writeNow` did this on the main actor, asking every game for
/// `hasCoverArt`, `title` and `coverImage`. Each reads the game's metadata shard, and a game with
/// no shard costs two failed lookups every time; an iPad with a large library hung for 5.5 seconds
/// in `getattrlist`. The writer now reads `LibrarySnapshotSource` values on main and calls
/// `project` from its background task. The rows are the ones the old loop produced.
enum LibrarySnapshotProjection {
  static func project<Cover>(
    _ sources: [LibrarySnapshotSource<Cover>],
    lastPlayed: [String: Date],
    lookups: LibrarySnapshotLookups<Cover>,
    mirror: (_ gameID: String, _ cover: Cover) -> Void
  ) -> [LibrarySnapshotRow] {
    var rows: [LibrarySnapshotRow] = []
    rows.reserveCapacity(sources.count)
    for source in sources {
      guard !source.gameID.isEmpty else { continue }
      // A scan can still be finishing when a game boots. Mirror each image before the next
      // lookup so cache eviction can release it and UIKit's temporary render buffers can drain.
      autoreleasepool {
        let customCover = lookups.customCover(source)
        let hasCover = customCover != nil || source.hasOriginalCover
        rows.append(LibrarySnapshotRow(
          gameID: source.gameID,
          title: lookups.customTitle(source) ?? source.originalTitle,
          filePath: source.filePath,
          platform: source.platform,
          gametdbID: source.gametdbID,
          countryName: source.countryName,
          lastPlayed: lastPlayed[source.gameID],
          isFavorite: source.isFavorite,
          dateAdded: lookups.addedDate(source.filePath),
          hasCover: hasCover))
        if hasCover { mirror(source.gameID, customCover ?? source.originalCover) }
      }
    }
    return rows
  }
}
