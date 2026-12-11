// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Explains the Options button when the running game owns it (Wii "−" in the per-family profiles).
///
/// A tap then goes to the game and only a hold opens the menu (`PauseGestureTracker.optionsTapBelongsToGame`).
/// Before the game runs the same tap pauses, so without a word the button seems to stop working once
/// the game starts. A game-owned tap shows the hint at most once per launch, and never again once the
/// player has opened the menu with a hold.
struct OptionsHoldHint {
  /// Set once the player has opened the menu by holding a game-owned Options button.
  static let learnedKey = "options_hold_hint_learned"

  private var shownThisLaunch = false

  /// What a release of a game-owned Options press means for the hint.
  enum Outcome: Equatable {
    /// Show the hint now.
    case show
    /// The player held the button: they know, stop showing the hint.
    case learned
    case none
  }

  /// `held` is how long the game-owned press lasted; `learned` is the persisted flag.
  mutating func release(held: TimeInterval, learned: Bool) -> Outcome {
    if held >= PauseGestureTracker.quickMenuHoldDuration { return learned ? .none : .learned }
    guard !learned, !shownThisLaunch else { return .none }
    shownThisLaunch = true
    return .show
  }

  static var text: String { L("That button belongs to the game here. Hold it to open the menu.") }
}
