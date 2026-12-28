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

/// Whether to save the archive now, in the background. Only a paused game qualifies: its CPU
/// thread submits no draws, so the renderer asks for no new pipelines while the archive is written.
/// A running, starting or stopping game is left to the save at renderer teardown.
inline bool DOLShouldSavePipelineArchiveInBackground(Core::State state,
                                                     std::chrono::steady_clock::time_point now,
                                                     std::chrono::steady_clock::time_point deadline)
{
  return state == Core::State::Paused && deadline - now >= kDOLPipelineArchiveSaveFloor;
}
