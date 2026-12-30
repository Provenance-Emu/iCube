// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import GamepadKit

/// One per extended controller. GamepadKit latches the pair through both releases,
/// so a late Share release cannot open the quick menu after a pause or resume.
final class TVPauseChord {
  enum Action: Equatable { case forward, pause, consume }

  private var trigger = PauseTriggerTracker(trigger: .selectStart)
  private var overlayOwned = false

  @MainActor
  func update(_ input: GamepadInput, pressed: Bool, inOverlay: Bool) -> Action {
    if trigger.held.isEmpty { overlayOwned = false }
    if pressed && inOverlay { overlayOwned = true }
    switch trigger.update(input, pressed: pressed) {
    case .forward: return .forward
    case .fired: return overlayOwned ? .consume : .pause
    case .latched: return .consume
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
