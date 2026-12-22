// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Removes what a save left behind when the app was killed mid-write. Nothing else does: the writer
/// picks a new temporary name each time, so they only accumulate.
@objc(DOLStateTempSweeper)
final class StateTempSweeper: NSObject {
  /// The names the state writers use, and no others:
  /// - `{state}{counter}.tmp` from the core (`State.cpp`), where `{state}` ends in `.sNN` or `.auto`;
  /// - the same plus `.previous`, the old state staged during the commit (`StateFileTransaction.h`);
  /// - `{GameID}.auto.{UUID}.tmp`, the resume copy made by Save & Quit (`TVEmulationBridge.mm`).
  static func isWriterTemporary(_ name: String) -> Bool {
    let patterns = [
      #"^.+\.(s\d{3,}|auto\d+)\.tmp(\.previous)?$"#,
      #"^.+\.auto\.[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\.tmp$"#,
    ]
    return patterns.contains { name.range(of: $0, options: .regularExpression) != nil }
  }

  /// Sweeps direct children of `directory` last changed before `cutoff`, so a save running alongside
  /// keeps its files. The attribute-change time is compared, not the modification time: `.previous` is a
  /// hard link to the old state and keeps that file's age.
  @discardableResult
  static func sweep(directory: URL, before cutoff: Date) -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.filter { name in
      guard isWriterTemporary(name) else { return false }
      let path = directory.appendingPathComponent(name).path
      var info = stat()
      guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
      let changed = Date(timeIntervalSince1970: Double(info.st_ctimespec.tv_sec) + Double(info.st_ctimespec.tv_nsec) / 1e9)
      return changed < cutoff && unlink(path) == 0
    }
  }

  /// Launch only, after Dolphin's user directory exists. Returns at once.
  @objc static func sweepAtLaunch() {
    let cutoff = Date()
    guard let directory = DolphinPaths.stateSavesURL() else { return }
    DispatchQueue.global(qos: .utility).async { sweep(directory: directory, before: cutoff) }
  }
}
