// Copyright 2026 Dolphin Emulator Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <algorithm>

#include "Common/CommonTypes.h"
#include "Core/PowerPC/Gekko.h"

namespace CIR
{
// These exact encodings have empty interpreter handlers. Keep the analyser boundary,
// hook lookup and cycle charge, even when there is no executable record.
constexpr bool IsEmptyBarrier(u32 word)
{
  return word == 0x4c00012c || word == 0x7c0004ac;  // isync, sync
}

// Called after a taken bdnz. EndBlock still owes the current iteration. Stop at
// the last complete iteration fitting in the slice and leave the next one to
// the normal dispatcher if it would cross an event boundary.
inline void AdvanceDelay(u32& ctr, s32& downcount, u32& npc, u32 exit_pc, u32 ticks)
{
  if (ticks == 0 || downcount <= 0 || static_cast<u32>(downcount) <= ticks)
    return;
  const u32 extra = std::min(ctr, (static_cast<u32>(downcount) - ticks) / ticks);
  downcount -= static_cast<s32>(extra * ticks);
  ctr -= extra;
  if (ctr == 0)
    npc = exit_pc;
}
}  // namespace CIR
