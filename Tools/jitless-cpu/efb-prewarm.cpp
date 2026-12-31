// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

// clang++ -std=c++23 -O3 -ISource/Core -IExternals/fmt/fmt/include
// Tools/jitless-cpu/efb-prewarm.cpp
#include <cassert>
#include <chrono>
#include <cstdio>
#include <set>

#include "VideoCommon/EFBCopyHistory.h"

using History = VideoCommon::EFBCopyHistory;
using namespace std::chrono_literals;

static History::UID Make(unsigned format) {
  History::UID uid;
  uid.GetUidData()->dst_format = static_cast<EFBCopyFormat>(format);
  return uid;
}

int main() {
  History h;
  for (unsigned format = 0; format < 16; ++format) {
    for (int flags = 0; flags < 256; ++flags) {
      std::string raw = "EFB1";
      raw.push_back(static_cast<char>(format));
      raw.push_back(static_cast<char>(flags));
      const bool valid = (format <= 12 || format == 15) && flags < 128;
      assert(h.Decode(raw) == valid);
      if (valid)
        assert(h.Encode() == raw);
    }
  }
  h = {};
  // Model an interrupted session: the next boot sees only the immutable
  // checkpoint, without any call to the cache shutdown or reload path.
  assert(!h.Observe(Make(4), 999us));
  assert(!h.Observe(Make(13), 2ms));
  assert(h.Encode() == "EFB1");
  assert(h.Observe(Make(4), 1ms));
  const auto checkpoint = h.Encode();
  assert(!h.Observe(Make(4), 5ms));
  assert(h.Observe(Make(5), 1ms));
  History interrupted;
  assert(interrupted.Decode(checkpoint));
  assert(interrupted.Encode().size() == 6);
  assert(!interrupted.Observe(Make(4), 1ms));
  assert(interrupted.Observe(Make(5), 1ms));
  assert(interrupted.Encode() == h.Encode());
  for (unsigned i = 0; i < 10; ++i)
    h.Observe(Make(i), 2ms);
  const auto saved = h.Encode();
  assert(saved.size() == History::MaxBytes);
  assert(!h.Decode("EFB0") && !h.Decode("EFB1x") && !h.Decode(saved + "zz"));
  assert(h.Encode() == saved);

  // Count misses in the same repeated effect sequence, with and without boot
  // replay.
  for (bool warm : {false, true}) {
    std::set<History::UID> cache;
    History next;
    if (warm) {
      assert(next.Decode(saved));
      next.Prewarm([&](const auto &uid) {
        cache.insert(uid);
        return true;
      });
    }
    const auto initial = cache.size();
    for (unsigned pass = 0; pass < 3; ++pass)
      for (unsigned i = 0; i < 10; ++i)
        cache.insert(Make(i));
    assert(cache.size() == 10 && initial == (warm ? 8 : 0));
    std::printf("boot %zu, first-use misses %zu\n", initial,
                cache.size() - initial);
  }
  h.Prewarm([](const auto &) { return false; });
  assert(h.Encode() == "EFB1");
  const auto start = std::chrono::steady_clock::now();
  int seen = 0;
  for (int i = 0; i != 100000; ++i) {
    const bool ok = h.Decode(saved);
    assert(ok);
    h.Prewarm([&](const auto &) {
      ++seen;
      return true;
    });
  }
  assert(seen == 800000);
  const auto elapsed = std::chrono::steady_clock::now() - start;
  std::printf("%.1f ns for eight validated keys, excluding driver and disk\n",
              std::chrono::duration<double, std::nano>(elapsed).count() /
                  100000);
}
