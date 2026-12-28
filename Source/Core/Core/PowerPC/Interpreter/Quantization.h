// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <algorithm>
#include <cmath>
#include <limits>
#include <type_traits>

#include "Common/Inline.h"
#include "Core/PowerPC/Gekko.h"

namespace PowerPC
{
// quantize table
inline constexpr float m_quantizeTable[] = {
    (1ULL << 0),        (1ULL << 1),        (1ULL << 2),        (1ULL << 3),
    (1ULL << 4),        (1ULL << 5),        (1ULL << 6),        (1ULL << 7),
    (1ULL << 8),        (1ULL << 9),        (1ULL << 10),       (1ULL << 11),
    (1ULL << 12),       (1ULL << 13),       (1ULL << 14),       (1ULL << 15),
    (1ULL << 16),       (1ULL << 17),       (1ULL << 18),       (1ULL << 19),
    (1ULL << 20),       (1ULL << 21),       (1ULL << 22),       (1ULL << 23),
    (1ULL << 24),       (1ULL << 25),       (1ULL << 26),       (1ULL << 27),
    (1ULL << 28),       (1ULL << 29),       (1ULL << 30),       (1ULL << 31),
    1.0 / (1ULL << 32), 1.0 / (1ULL << 31), 1.0 / (1ULL << 30), 1.0 / (1ULL << 29),
    1.0 / (1ULL << 28), 1.0 / (1ULL << 27), 1.0 / (1ULL << 26), 1.0 / (1ULL << 25),
    1.0 / (1ULL << 24), 1.0 / (1ULL << 23), 1.0 / (1ULL << 22), 1.0 / (1ULL << 21),
    1.0 / (1ULL << 20), 1.0 / (1ULL << 19), 1.0 / (1ULL << 18), 1.0 / (1ULL << 17),
    1.0 / (1ULL << 16), 1.0 / (1ULL << 15), 1.0 / (1ULL << 14), 1.0 / (1ULL << 13),
    1.0 / (1ULL << 12), 1.0 / (1ULL << 11), 1.0 / (1ULL << 10), 1.0 / (1ULL << 9),
    1.0 / (1ULL << 8),  1.0 / (1ULL << 7),  1.0 / (1ULL << 6),  1.0 / (1ULL << 5),
    1.0 / (1ULL << 4),  1.0 / (1ULL << 3),  1.0 / (1ULL << 2),  1.0 / (1ULL << 1),
};

// dequantize table
inline constexpr float m_dequantizeTable[] = {
    1.0 / (1ULL << 0),  1.0 / (1ULL << 1),  1.0 / (1ULL << 2),  1.0 / (1ULL << 3),
    1.0 / (1ULL << 4),  1.0 / (1ULL << 5),  1.0 / (1ULL << 6),  1.0 / (1ULL << 7),
    1.0 / (1ULL << 8),  1.0 / (1ULL << 9),  1.0 / (1ULL << 10), 1.0 / (1ULL << 11),
    1.0 / (1ULL << 12), 1.0 / (1ULL << 13), 1.0 / (1ULL << 14), 1.0 / (1ULL << 15),
    1.0 / (1ULL << 16), 1.0 / (1ULL << 17), 1.0 / (1ULL << 18), 1.0 / (1ULL << 19),
    1.0 / (1ULL << 20), 1.0 / (1ULL << 21), 1.0 / (1ULL << 22), 1.0 / (1ULL << 23),
    1.0 / (1ULL << 24), 1.0 / (1ULL << 25), 1.0 / (1ULL << 26), 1.0 / (1ULL << 27),
    1.0 / (1ULL << 28), 1.0 / (1ULL << 29), 1.0 / (1ULL << 30), 1.0 / (1ULL << 31),
    (1ULL << 32),       (1ULL << 31),       (1ULL << 30),       (1ULL << 29),
    (1ULL << 28),       (1ULL << 27),       (1ULL << 26),       (1ULL << 25),
    (1ULL << 24),       (1ULL << 23),       (1ULL << 22),       (1ULL << 21),
    (1ULL << 20),       (1ULL << 19),       (1ULL << 18),       (1ULL << 17),
    (1ULL << 16),       (1ULL << 15),       (1ULL << 14),       (1ULL << 13),
    (1ULL << 12),       (1ULL << 11),       (1ULL << 10),       (1ULL << 9),
    (1ULL << 8),        (1ULL << 7),        (1ULL << 6),        (1ULL << 5),
    (1ULL << 4),        (1ULL << 3),        (1ULL << 2),        (1ULL << 1),
};

// Non-updating integer psq_l. The caller has a word-aligned BAT mapping, so even
// a pair of 16-bit elements fits. W=1 must not touch a second element.
inline bool TryLoadQuantized(const u8* src, EQuantizeType type, u32 scale, bool single, double& ps0,
                             double& ps1)
{
  const auto load = [&]<typename T>() {
    const auto lane = [scale](const u8* p) {
      const u16 bits = sizeof(T) == 1 ? p[0] : (u16{p[0]} << 8) | p[1];
      return static_cast<double>(float(T(bits)) * m_dequantizeTable[scale]);
    };
    ps0 = lane(src);
    ps1 = single ? 1.0 : lane(src + sizeof(T));
    return true;
  };
  switch (type)
  {
  case QUANTIZE_U8:
    return load.operator()<u8>();
  case QUANTIZE_S8:
    return load.operator()<s8>();
  case QUANTIZE_U16:
    return load.operator()<u16>();
  case QUANTIZE_S16:
    return load.operator()<s16>();
  default:
    return false;
  }
}

template <typename SType>
SType ScaleAndClamp(double ps, u32 st_scale)
{
  const float conv_ps = float(ps) * m_quantizeTable[st_scale];
  constexpr float min = float(std::numeric_limits<SType>::min());
  constexpr float max = float(std::numeric_limits<SType>::max());

  return SType(std::clamp(conv_ps, min, max));
}

// The caller has already established an aligned, writable RAM mapping.
template <typename T>
inline void StoreQuantizedLane(u8* dest, double value, u32 scale)
{
  // The caller rejected non-finite operands. Multiplying by a positive power of
  // two can overflow to infinity but never yields NaN. fmin/fmax map directly
  // to ARM64 min/max and clamp before the truncating integer conversion.
  const float scaled = static_cast<float>(value) * m_quantizeTable[scale];
  const float clamped = std::fmin(float(std::numeric_limits<T>::max()),
                                  std::fmax(float(std::numeric_limits<T>::min()), scaled));
  const auto bits = static_cast<std::make_unsigned_t<T>>(static_cast<T>(clamped));
  if constexpr (sizeof(T) == 2)
    *dest++ = static_cast<u8>(bits >> 8);
  *dest = static_cast<u8>(bits);
}

DOLPHIN_FORCE_INLINE bool TryStoreQuantized(u8* dest, EQuantizeType type, u32 scale, bool single,
                                            double a, double b)
{
  // Leave exceptional conversions to the interpreter before writing either lane.
  if (!std::isfinite(a) || (!single && !std::isfinite(b)))
    return false;

  const auto store = [&]<typename T>() {
    StoreQuantizedLane<T>(dest, a, scale);
    if (!single)
      StoreQuantizedLane<T>(dest + sizeof(T), b, scale);
    return true;
  };
  switch (type)
  {
  case QUANTIZE_U8:
    return store.operator()<u8>();
  case QUANTIZE_S8:
    return store.operator()<s8>();
  case QUANTIZE_U16:
    return store.operator()<u16>();
  case QUANTIZE_S16:
    return store.operator()<s16>();
  default:
    return false;
  }
}
}  // namespace PowerPC
