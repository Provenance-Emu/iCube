// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

/// Only connected server IDs belong here. Bonjour discovery alone must never select a server.
enum PairedLibraryRoute {
  static func destination(
    localIsEmpty: Bool, current: String?, saved: Set<String>, reachable: Set<String>, previous: String? = nil
  ) -> String? {
    guard current == nil else { return nil }
    if let previous, saved.contains(previous) {
      return reachable.contains(previous) ? previous : nil
    }
    // Never let the fastest response win when several servers are saved.
    guard localIsEmpty, saved.count == 1, let id = saved.first, reachable.contains(id) else { return nil }
    return id
  }

  /// Preserve the order within each platform. Keep unknown platforms visible.
  static func sections<Game>(_ games: [Game], platform: (Game) -> String) -> [(id: String, games: [Game])] {
    let groups = Dictionary(grouping: games, by: platform)
    return groups.keys.sorted().compactMap { key in
      groups[key].map { (id: key, games: $0) }
    }
  }
}
