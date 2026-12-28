// Copyright 2026 Dolphin Emulator Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <cstring>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

#include "Common/CommonTypes.h"
#include "Common/Swap.h"

namespace PowerPC
{
// Only used after validating the complete lmw/stmw span. Byte loads are
// intentional since neither end has to be aligned to a vector boundary.
template <bool load>
inline void TransferRegisters(u32* regs, u8* ram, u32 count, [[maybe_unused]] bool vectorize)
{
#if defined(__aarch64__)
  if (vectorize)
  {
    for (; count >= 4; count -= 4, regs += 4, ram += 16)
    {
      auto* const bytes = reinterpret_cast<u8*>(regs);
      if constexpr (load)
        vst1q_u8(bytes, vrev32q_u8(vld1q_u8(ram)));
      else
        vst1q_u8(ram, vrev32q_u8(vld1q_u8(bytes)));
    }
  }
#endif
  for (; count != 0; --count, ++regs, ram += 4)
  {
    if constexpr (load)
    {
      u32 word;
      std::memcpy(&word, ram, sizeof(word));
      *regs = Common::swap32(word);
    }
    else
    {
      const u32 word = Common::swap32(*regs);
      std::memcpy(ram, &word, sizeof(word));
    }
  }
}
}  // namespace PowerPC
