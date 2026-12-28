// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <algorithm>
#include <chrono>

#include <Foundation/Foundation.h>

#include "Core/Core.h"

// The Metal pipeline archive is otherwise saved only when the renderer is torn down, so a game the
// system ends in the background loses every pipeline it compiled since the last clean quit.
//
// A save that does not return costs the archive file on the next launch (the lost-save count in
// MTLObjectCache.mm), and a process suspended mid-save looks the same as a fault there. So the
// background save runs only with this much of the background allowance left.
constexpr std::chrono::seconds kDOLPipelineArchiveSaveFloor{10};

// UIApplication reports DBL_MAX while the app is in the foreground; no allowance is longer than
// this.
constexpr std::chrono::seconds kDOLBackgroundAllowanceCap{60};

/// When the background allowance reported at `now` runs out.
inline std::chrono::steady_clock::time_point
DOLBackgroundDeadline(std::chrono::steady_clock::time_point now, NSTimeInterval remaining)
{
  const double cap = static_cast<double>(kDOLBackgroundAllowanceCap.count());
  // !(remaining > 0) also catches NaN.
  const double seconds = !(remaining > 0) ? 0.0 : std::min(remaining, cap);
  return now + std::chrono::duration_cast<std::chrono::steady_clock::duration>(
                   std::chrono::duration<double>(seconds));
}

// The pause that sceneWillResignActive requests is asynchronous, so the core can still report
// Running when the background work starts. Checks this far apart, at most this many.
constexpr std::chrono::milliseconds kDOLPauseSettleInterval{20};
constexpr int kDOLPauseSettleChecks = 100;

/// The core state once the queued pause has been applied, or after `maxChecks` waits without it.
/// Any state other than Running is final here. Blocks, so never call it on the main thread.
inline Core::State DOLCoreStateAfterPauseSettles(Core::State (^state)(), void (^wait)(),
                                                 int maxChecks = kDOLPauseSettleChecks)
{
  Core::State current = state();
  for (int checks = 0; current == Core::State::Running && checks < maxChecks; ++checks)
  {
    wait();
    current = state();
  }
  return current;
}

/// Whether to save the archive now, in the background. Only a paused game qualifies: its CPU
/// thread submits no draws, so the renderer asks for no new pipelines while the archive is written.
/// A running, starting or stopping game is left to the save at renderer teardown.
///
/// `sessionIsSafe` is false when the player resumes where they left off and this background
/// transition committed no resume state: a fault in the save would then cost the session.
/// `appIsBackgrounded` is false once the app is active again: a save started then would hold the
/// archive lock against the pipelines the resuming game asks for.
inline bool DOLShouldSavePipelineArchiveInBackground(Core::State state, bool sessionIsSafe,
                                                     bool appIsBackgrounded,
                                                     std::chrono::steady_clock::time_point now,
                                                     std::chrono::steady_clock::time_point deadline)
{
  return sessionIsSafe && appIsBackgrounded && state == Core::State::Paused &&
         deadline - now >= kDOLPipelineArchiveSaveFloor;
}
