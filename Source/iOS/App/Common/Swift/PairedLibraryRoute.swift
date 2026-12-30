// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

/// Only connected server IDs belong here. Bonjour discovery alone must never select a server.
enum PairedLibraryRoute {
  static func destination(
    localIsEmpty: Bool, current: String?, connected: Set<String>
  ) -> String? {
    guard localIsEmpty, current == nil else { return nil }
    return connected.count == 1 ? connected.first : nil
  }

  /// Preserve the order within each platform. Keep unknown platforms visible.
  static func sections<Game>(_ games: [Game], platform: (Game) -> String) -> [(id: String, games: [Game])] {
    let groups = Dictionary(grouping: games, by: platform)
    return groups.keys.sorted().compactMap { key in
      groups[key].map { (id: key, games: $0) }
    }
  }
}
