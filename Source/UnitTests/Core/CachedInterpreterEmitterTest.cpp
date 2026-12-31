// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#include <cstring>

#include <gtest/gtest.h>

#include "Core/PowerPC/CachedInterpreter/CachedInterpreterEmitter.h"

namespace
{
s32 Callback(PowerPC::PowerPCState&, const void*)
{
  return 0;
}

using Entry = decltype(&Callback);
constexpr size_t slot = sizeof(Entry);

Entry ReadEntry(const u8* address)
{
  Entry entry;
  std::memcpy(&entry, address, sizeof(entry));
  return entry;
}

TEST(CachedInterpreterEmitter, ClearPoisonsRewoundAndReusedRangesButLeavesTailUntouched)
{
  CachedInterpreterCodeBlock tape;
  tape.AllocCodeSpace(4096);
  auto* const start = tape.GetRegionPtr();
  ASSERT_NE(start, nullptr);
  std::memset(start, 0x55, 4096);
  tape.ClearCodeSpace();
  EXPECT_EQ(start[0], 0x55);

  tape.SetCodePtr(start + 8 * slot, start + 12 * slot);
  tape.Write(Callback);
  tape.RewindTo(start + 8 * slot);
  tape.SetCodePtr(start, start + 4 * slot);
  tape.Write(Callback);
  ASSERT_FALSE(tape.HasWriteFailed());
  tape.ClearCodeSpace();

  const Entry poison = CachedInterpreterEmitter::PoisonCallback;
  EXPECT_EQ(ReadEntry(start), poison);
  EXPECT_EQ(ReadEntry(start + 8 * slot), poison);
  EXPECT_EQ(start[9 * slot], 0x55);
  EXPECT_EQ(tape.GetCodePtr(), start);

  // A rejected write near the end must not expand the next clear.
  start[slot] = 0x55;
  tape.Write(Callback);
  tape.SetCodePtr(start + 4096 - slot, start + 4096);
  tape.Write(Callback);
  EXPECT_TRUE(tape.HasWriteFailed());
  tape.ClearCodeSpace();
  EXPECT_EQ(ReadEntry(start), poison);
  EXPECT_EQ(start[slot], 0x55);
  EXPECT_FALSE(tape.HasWriteFailed());
}
}  // namespace
