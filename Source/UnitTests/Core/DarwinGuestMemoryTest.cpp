// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#include <algorithm>
#include <cstring>

#include <gtest/gtest.h>

#include "Common/MemArena.h"

namespace
{
TEST(DarwinGuestMemory, NewViewsAreZeroEvenAfterDirtyShutdown)
{
  using Arena = Common::MemArena;
  const auto original = Arena::GetDarwinMode();
  constexpr size_t size = 4 * 1024 * 1024;
  for (auto mode :
       {Arena::DarwinMode::MachEntry, Arena::DarwinMode::Remap, Arena::DarwinMode::Plain})
  {
    Arena::SetDarwinMode(mode);
    SCOPED_TRACE(Arena::DarwinModeName());
    for (int boot = 0; boot < 2; ++boot)
    {
      Arena arena;
      arena.GrabSHMSegment(2 * size, "guest-memory-test");
      auto* first = static_cast<u8*>(arena.CreateView(0, size));
      auto* second = static_cast<u8*>(arena.CreateView(size, size));
      EXPECT_NE(first, nullptr);
      EXPECT_NE(second, nullptr);
      if (first && second)
      {
        const auto zero = [](u8 byte) { return byte == 0; };
        EXPECT_TRUE(std::all_of(first, first + size, zero));
        std::memset(first, 0x51, size);
        EXPECT_TRUE(std::all_of(second, second + size, zero));
        std::memset(second, 0x72, size);
        EXPECT_EQ(first[0], 0x51);
      }
      if (first)
        arena.ReleaseView(first, size);
      if (second)
        arena.ReleaseView(second, size);
      arena.ReleaseSHMSegment();
    }
  }
  Arena::SetDarwinMode(original);
}
}  // namespace
