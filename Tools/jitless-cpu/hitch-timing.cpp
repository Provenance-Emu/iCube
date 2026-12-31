// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

// clang++ -std=c++23 -O3 -ISource/Core Tools/jitless-cpu/hitch-timing.cpp
#include <array>
#include <cassert>
#include <chrono>
#include <cstdio>

#include "VideoCommon/StallMetrics.h"

namespace StallMetrics {
std::atomic<bool> s_frame_timing{false};
std::atomic<bool> s_enabled{false};
static std::array<std::atomic<u64>, static_cast<size_t>(Site::COUNT)> totals{};
void Record(Site site, u64 ns) {
  totals[static_cast<size_t>(site)].fetch_add(ns, std::memory_order_relaxed);
}

struct TestClock {
  using time_point = std::chrono::steady_clock::time_point;
  static inline int reads = 0;
  static time_point now() {
    return time_point{} + std::chrono::microseconds(++reads * 17);
  }
};

void Test() {
  for (bool stalls : {false, true})
    for (bool frames : {false, true})
    {
      SetTimingGates(stalls, frames);
      assert(s_enabled.load() == stalls);
      assert(s_frame_timing.load() == (stalls && frames));
    }
  SetTimingGates(true, false);
  const bool first = s_frame_timing.load();
  SetTimingGates(true, true);
  assert(*TimingAnnotation(Site::DrawableAcquire, first) != 0);
  assert(*TimingAnnotation(Site::GpuFlushWait, first) == 0);
  const bool second = s_frame_timing.load();
  SetTimingGates(true, false);
  assert(*TimingAnnotation(Site::ControllerPoll, second) == 0);
  {
    FrameWorkTimer<TestClock> timer(Site::ControllerPoll);
    s_frame_timing = true;
  }
  assert(TestClock::reads == 0);
  for (Site site : {Site::ControllerPoll, Site::GXPipeline, Site::UberPipeline,
                    Site::EFBCopyPipeline, Site::DrawableAcquire}) {
    {
      FrameWorkTimer<TestClock> timer(site);
    }
    assert(totals[static_cast<size_t>(site)] == 17000);
  }
  assert(TestClock::reads == 10);
  {
    FrameWorkTimer<TestClock> timer(Site::ControllerPoll);
    SetTimingGates(true, false);
  }
  assert(totals[static_cast<size_t>(Site::ControllerPoll)] == 17000);
  assert(totals[static_cast<size_t>(Site::GpuFlushWait)] == 0);
}

void Benchmark(bool enabled) {
  s_frame_timing = enabled;
  constexpr int rounds = 1000000;
  const auto start = std::chrono::steady_clock::now();
  for (int i = 0; i != rounds; ++i) {
    FrameWorkTimer<> timer(Site::ControllerPoll);
    asm volatile("" : : : "memory");
  }
  const auto elapsed = std::chrono::steady_clock::now() - start;
  std::printf(
      "%s %.2f ns/scope with one relaxed counter\n", enabled ? "on" : "off",
      std::chrono::duration<double, std::nano>(elapsed).count() / rounds);
}
} // namespace StallMetrics

int main() {
  StallMetrics::Test();
  for (const bool enabled : {false, true, true, false, false, true})
    StallMetrics::Benchmark(enabled);
}
