// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

// clang++ -std=c++23 -O3 -ISource/Core Tools/jitless-cpu/poll-counter.cpp -o
// /tmp/poll
#include <array>
#include <cassert>
#include <chrono>
#include <cstdio>

#include "Core/PowerPC/CachedInterpreter/CIRPollCounter.h"

static void Check() {
  for (u32 r = 0; r < 32; ++r) {
    const u32 load = 0x8001000c | r << 21;
    const u32 add = 0x38000001 | r << 21 | r << 16;
    const u32 store = load | 0x10000000;
    assert(CIR::IsPollCounter(load, add, store) == (r > 1));
    for (u32 bit = 1; bit != 0; bit <<= 1) {
      assert(!CIR::IsPollCounter(load ^ bit, add, store));
      assert(!CIR::IsPollCounter(load, add ^ bit, store));
      assert(!CIR::IsPollCounter(load, add, store ^ bit));
    }
  }
  std::array<u8, 16> bytes{};
  u32 result = 123;
  assert(!CIR::IncrementPollCounter(nullptr, 0, result));
  assert(!CIR::IncrementPollCounter(bytes.data(), 3, result));
  assert(result == 123);
  for (u32 seed : {0u, 255u, 65535u, 0x7fffffffu, 0xffffffffu}) {
    bytes.fill(0xa5);
    u32 word = Common::swap32(seed);
    std::memcpy(bytes.data() + 12, &word, 4);
    assert(CIR::IncrementPollCounter(bytes.data(), 12, result));
    assert(result == seed + 1 && bytes[11] == 0xa5);
    std::memcpy(&word, bytes.data() + 12, 4);
    assert(Common::swap32(word) == result);
  }
}

using Step = void (*)(u8 *, u32 &);
static void Run(bool fused) {
  Step volatile steps[] = {
      [](u8 *p, u32 &r) {
        std::memcpy(&r, p + 12, 4);
        r = Common::swap32(r);
      },
      [](u8 *, u32 &r) { ++r; },
      [](u8 *p, u32 &r) {
        auto w = Common::swap32(r);
        std::memcpy(p + 12, &w, 4);
      },
      [](u8 *p, u32 &r) { CIR::IncrementPollCounter(p, 12, r); }};
  u8 bytes[16]{};
  u32 result = 0;
  constexpr int count = 1000000;
  auto start = std::chrono::steady_clock::now();
  for (int i = 0; i < count; ++i) {
    if (fused)
      steps[3](bytes, result);
    else
      for (int k = 0; k != 3; ++k)
        steps[k](bytes, result);
  }
  const auto elapsed = std::chrono::steady_clock::now() - start;
  assert(result == count);
  std::printf("%s %.2f ns/update\n", fused ? "fused" : "separate",
              std::chrono::duration<double, std::nano>(elapsed).count() /
                  count);
}

int main() {
  Check();
  for (int i = 0; i != 6; ++i)
    Run(((i + 1) / 2) & 1);
}
