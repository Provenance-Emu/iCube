// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <cstring>

#include "Common/CommonTypes.h"
#include "Common/Swap.h"

namespace CIR
{
// lwz rD,d(r1) / addi rD,rD,1 / stw rD,d(r1). r0 changes the meaning of addi,
// and updating r1 would change the store address. No update, overflow or record forms.
constexpr bool IsPollCounter(u32 load, u32 add, u32 store)
{
  const u32 reg = (load >> 21) & 31;
  return reg > 1 && (load & 0xfc1f0003) == 0x80010000 &&
         add == (0x38000001 | (reg << 21) | (reg << 16)) && store == (load | 0x10000000);
}

inline bool IncrementPollCounter(u8* page, u32 offset, u32& result)
{
  if (!page || (offset & 3))
    return false;
  u32 word;
  std::memcpy(&word, page + offset, sizeof(word));
  result = Common::swap32(word) + 1;
  word = Common::swap32(result);
  std::memcpy(page + offset, &word, sizeof(word));
  return true;
}
}  // namespace CIR
