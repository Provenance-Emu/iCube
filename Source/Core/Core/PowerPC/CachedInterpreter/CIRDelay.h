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

// dcbt and dcbtst only hint at a potential cache fill. Both interpreter handlers are empty.
// Require the reserved fields to be zero. In particular, never swallow dcbz or a writeback.
constexpr bool IsCacheHint(u32 word)
{
  const u32 op = word & 0xffe007ff;
  return op == 0x7c00022c || op == 0x7c0001ec;
}

// Exact addic. rD,rD,-1 / bne cr0,-4, with either prediction hint. No memory access, link,
// absolute branch or CTR dependency. addic. overwrites CA and CR0 without consuming either.
constexpr bool IsGprCountdown(u32 decrement, u32 branch)
{
  return (decrement & 0xfc00ffff) == 0x3400ffff &&
         ((decrement >> 21) & 31) == ((decrement >> 16) & 31) &&
         (branch & ~(1u << 21)) == 0x4082fffc;
}

// Run before the first instruction. Leave the final iteration in this slice to the real
// records so they produce CA, CR0 (including SO), the branch outcome and the final cycle debit.
// Unsigned wrap is deliberate: decrementing an initial zero takes 2^32 iterations.
inline void AdvanceGprCountdown(u32& count, s32& downcount, u32 ticks)
{
  if (ticks == 0 || downcount <= 0)
    return;
  const u32 skip = std::min(count - 1, (static_cast<u32>(downcount) - 1) / ticks);
  count -= skip;
  downcount -= static_cast<s32>(skip * ticks);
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
