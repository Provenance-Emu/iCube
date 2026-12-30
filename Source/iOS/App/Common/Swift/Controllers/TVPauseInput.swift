// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GamepadKit

/// One per extended controller. GamepadKit latches the pair through both releases,
/// so a late Share release cannot open the quick menu after a pause or resume.
final class TVPauseChord {
  enum Action: Equatable { case forward, pause, consume }

  private var trigger = PauseTriggerTracker(trigger: .selectStart)
  private var overlayOwned = false

  // Options can be held on two controllers at once. Keep the start time
  // and game binding with the same pad that owns the chord.
  struct OptionsPress: Equatable {
    let start: TimeInterval
    let gameOwned: Bool
  }

  private var pendingOptions: OptionsPress?

  @MainActor
  func takeOptionsPress() -> OptionsPress? {
    defer { pendingOptions = nil }
    return pendingOptions
  }

  @MainActor
  func update(_ input: GamepadInput, pressed: Bool, inOverlay: Bool,
              gameOwned: Bool = false, now: TimeInterval = Date.timeIntervalSinceReferenceDate) -> Action {
    if trigger.held.isEmpty { overlayOwned = false }
    if pressed && inOverlay { overlayOwned = true }
    switch trigger.update(input, pressed: pressed) {
    case .forward:
      if input == .options && pressed {
        pendingOptions = inOverlay ? nil : OptionsPress(start: now, gameOwned: gameOwned)
      }
      return .forward
    case .fired:
      pendingOptions = nil
      return overlayOwned ? .consume : .pause
    case .latched:
      pendingOptions = nil
      return .consume
    }
  }
}

/// SwiftUI can receive a complete command without a UIKit press pair. Never
/// turn the same Menu press into a second action, including Start on a pad.
enum TVRemotePauseInput {
  enum Command { case back, playPause }

  static func shouldRequest(_ command: Command, overlay: Bool, menuInFlight: Bool,
                            padStartDown: Bool) -> Bool {
    guard !overlay else { return false }
    switch command {
    case .back: return !menuInFlight && !padStartDown
    case .playPause: return true
    }
  }
}
