// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#import <Foundation/Foundation.h>

#include <cstdint>
#include <mutex>
#include <optional>

namespace AdaptiveClock
{
// Timer cancellation cannot retract an already queued host job. The coordinator holds
// this lock while starting, stopping or evaluating a tick so each ticket owns one run.
struct Session
{
  std::mutex mutex;
  uint64_t generation = 0;
  std::optional<bool> feedback;

  uint64_t Start(bool enabled)
  {
    feedback = enabled;
    return ++generation;
  }

  uint64_t Stop()
  {
    feedback.reset();
    return ++generation;
  }

  bool IsCurrent(uint64_t ticket) const { return generation == ticket; }
};

// Untagged v7 seeds have no policy provenance. Older releases learned them without
// feedback, but intermediate builds could write either policy. Start both histories
// cold and leave untagged clocks for downgrades. Reset All still clears all three.
struct SeedKeys
{
  NSString* cpu;
  NSString* vi;
};

inline SeedKeys KeysForGame(NSString* game, bool feedback)
{
  if (!game.length)
    return {nil, nil};
  NSString* policy = feedback ? @"feedback_" : @"legacy_";
  NSString* suffix = [policy stringByAppendingString:game];
  return {[@"adaptive_clock_cpu_" stringByAppendingString:suffix],
          [@"adaptive_clock_vi_" stringByAppendingString:suffix]};
}
}  // namespace AdaptiveClock
