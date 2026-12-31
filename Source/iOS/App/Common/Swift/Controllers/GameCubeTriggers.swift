// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

enum TriggerTouchMode: String, CaseIterable {
  case normal, slide, split
}

/// Values going into Dolphin are raw travel. MixedTriggers removes the dead zone
/// before comparing the digital binding to Threshold.
struct GameCubeTriggers: Equatable {
  static let modeKey = "gc.trigger.touchMode"
  static let softKey = "gc.trigger.softPercent"
  static let zoneKey = "gc.trigger.softZonePercent"
  static let resistanceKey = "gc.trigger.resistancePercent"

  var threshold = 90.0
  var deadZone = 0.0

  func raw(_ percent: Double) -> Double {
    (deadZone + (100 - deadZone) * percent / 100) / 100
  }

  var click: Double { raw(threshold) }

  struct Detent: Equatable {
    let start: Float
    let end: Float
    let strength: Float
  }

  func detent(resistance: Int) -> Detent? {
    guard resistance > 0, click > 0, click <= 1 else { return nil }
    let end = Float(click)
    return Detent(start: max(0, end - 0.16), end: end, strength: Float(min(100, resistance)) / 100)
  }

  func soft(_ percent: Double) -> Double {
    raw(min(max(percent, 1), threshold * 0.95))
  }

  /// Inward travel is measured from touchdown, so a press anywhere starts soft.
  func travel(mode: TriggerTouchMode, softPercent: Double, zone: Double,
              position: Double, inwardDrag: Double) -> Double {
    let partial = soft(softPercent)
    switch mode {
    case .normal: return 1
    case .split: return position < zone / 100 ? partial : 1
    case .slide:
      let progress = min(1, max(0, inwardDrag / max(0.01, zone / 100)))
      return progress >= 1 ? 1 : partial + (click - partial) * progress
    }
  }
}
