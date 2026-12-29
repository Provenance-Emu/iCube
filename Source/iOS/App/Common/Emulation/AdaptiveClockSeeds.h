// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#import <Foundation/Foundation.h>

namespace AdaptiveClock
{
// A clock learned by one policy must not seed the other after an A/B toggle. Keep the old
// names for legacy mode and both prefixes for settings repair and Reset All.
struct SeedKeys
{
  NSString* cpu;
  NSString* vi;
};

inline SeedKeys KeysForGame(NSString* game, bool feedback)
{
  if (!game.length)
    return {nil, nil};
  NSString* suffix = feedback ? [@"feedback_" stringByAppendingString:game] : game;
  return {[@"adaptive_clock_cpu_" stringByAppendingString:suffix],
          [@"adaptive_clock_vi_" stringByAppendingString:suffix]};
}
}  // namespace AdaptiveClock
