// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Decides, from samples taken after a boot-time state load, whether the game is running.
///
/// A load can return success and still leave the core frozen: the picture stays on the frame the
/// load showed and the audio repeats. The main thread is fine, so nothing else notices. Emulated
/// time is the signal: it advances through loading screens that present nothing, and stands still
/// only when the core is frozen or paused.
struct BootLoadLiveness: Equatable {
  enum Verdict: Equatable {
    case waiting
    case alive
    case stuck
  }

  /// Seconds between samples.
  static let sampleInterval: TimeInterval = 1
  /// About a fifth of a second of GameCube time (486 MHz); less on Wii (729 MHz).
  static let requiredTicks: UInt64 = 100_000_000
  /// Samples without enough progress, not counting paused ones, before the game counts as frozen.
  static let stuckSamples = 8

  private let baseline: UInt64
  private var idleSamples = 0

  init(baseline: UInt64) {
    self.baseline = baseline
  }

  /// `paused` is a pause the app asked for (a menu, the app in the background). Time spent there
  /// says nothing about the load.
  mutating func sample(ticks: UInt64, paused: Bool) -> Verdict {
    if ticks >= baseline, ticks - baseline >= Self.requiredTicks { return .alive }
    if paused { return .waiting }
    idleSamples += 1
    return idleSamples >= Self.stuckSamples ? .stuck : .waiting
  }
}
