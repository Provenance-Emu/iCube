// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include "Common/CommonTypes.h"

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace CIR
{
// One psq_l followed by seven addi/psq_l pairs. No update forms, displacement,
// single loads or alternate GQRs. Only the last add may overwrite the base.
constexpr bool MatrixStart(u32 first)
{
  return (first & 0xfc00ffff) == 0xe0000000 && (first & 0x1f0000) != 0 &&
         ((first >> 21) & 31) <= 24;
}

constexpr bool MatrixStep(u32 first, u32 index, u32 add, u32 load)
{
  const u32 base = (first >> 16) & 31;
  const u32 temp = (add >> 21) & 31;
  return index > 0 && index < 8 && temp && (temp != base || index == 7) &&
         add == (0x38000000u | (temp << 21) | (base << 16) | (index * 8)) &&
         load == (((first & 0xffe00000) + (index << 21)) | (temp << 16));
}

constexpr bool MatrixSpan(u32 offset, u32 page_size, u32 gqr, bool enabled)
{
  return enabled && gqr == 0 && (offset & 3) == 0 && page_size >= 64 && offset <= page_size - 64;
}

#if defined(__aarch64__)
// Convert normal floats and signed zeros exactly. Other inputs stay on Dolphin's
// integer conversion to preserve denormals, signalling NaNs and payload bits.
template <typename SetPair, typename Widen>
inline void LoadMatrix(const u8* src, SetPair set_pair, Widen widen)
{
  for (u32 i = 0; i < 8; i += 2)
  {
    const auto bits = vreinterpretq_u32_u8(vrev32q_u8(vld1q_u8(src + i * 8)));
    const auto mag = vandq_u32(bits, vdupq_n_u32(0x7fffffff));
    const auto tiny = vandq_u32(vcltq_u32(mag, vdupq_n_u32(0x00800000)), mag);
    if (vmaxvq_u32(mag) >= 0x7f800000 || vmaxvq_u32(tiny) != 0) [[unlikely]]
    {
      set_pair(i, widen(vgetq_lane_u32(bits, 0)), widen(vgetq_lane_u32(bits, 1)));
      set_pair(i + 1, widen(vgetq_lane_u32(bits, 2)), widen(vgetq_lane_u32(bits, 3)));
      continue;
    }
    const auto f = vreinterpretq_f32_u32(bits);
    const auto low = vreinterpretq_u64_f64(vcvt_f64_f32(vget_low_f32(f)));
    const auto high = vreinterpretq_u64_f64(vcvt_high_f64_f32(f));
    set_pair(i, vgetq_lane_u64(low, 0), vgetq_lane_u64(low, 1));
    set_pair(i + 1, vgetq_lane_u64(high, 0), vgetq_lane_u64(high, 1));
  }
}
#endif
}  // namespace CIR
