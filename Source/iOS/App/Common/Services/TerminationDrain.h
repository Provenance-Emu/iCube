// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <chrono>
#include <thread>

#include "Core/Core.h"
#include "HostQueue.h"

// Run on the final-writes worker. Renderer teardown can itself need the serial host queue.
// Keep the worker in the exit group, but release the host queue between state checks.
inline bool DOLDrainForTermination(std::chrono::steady_clock::time_point deadline,
                                   Core::State (^state)(), void (^stop)(), void (^save)())
{
  using Clock = std::chrono::steady_clock;
  while (Clock::now() < deadline)
  {
    __block bool saved = false;
    DOLHostQueueRunSync(^{
      // A queued check may not start until after the budget has expired.
      if (Clock::now() >= deadline)
        return;
      switch (state())
      {
      case Core::State::Starting:
        // CPU initialization can reset an early stop request to stepping.
      case Core::State::Stopping:
        return;
      case Core::State::Paused:
      case Core::State::Running:
        stop();
        return;
      case Core::State::Uninitialized:
        // EmuThread has torn down video and restored the game's config layers.
        save();
        saved = true;
        return;
      }
    });
    if (saved)
      return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(5));
  }
  return false;
}
