// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <algorithm>
#include <cmath>
#include <limits>
#include <type_traits>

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
  const auto bits = static_cast<std::make_unsigned_t<T>>(ScaleAndClamp<T>(value, scale));
  if constexpr (sizeof(T) == 2)
    *dest++ = static_cast<u8>(bits >> 8);
  *dest = static_cast<u8>(bits);
}

inline bool TryStoreQuantized(u8* dest, EQuantizeType type, u32 scale, bool single, double a,
                              double b)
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
