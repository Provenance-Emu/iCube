// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <algorithm>
#include <string>
#include <vector>

namespace AudioCommon
{
// Live edits address only active effects. Keep unavailable entries, including duplicates and
// opaque state, at their saved positions (or at the end when the live chain has shrunk).
inline std::string MergeSavedEffects(std::vector<std::string> live,
                                     const std::vector<std::string>& unavailable)
{
  for (size_t i = 0; i < unavailable.size(); ++i)
  {
    if (!unavailable[i].empty())
      live.insert(live.begin() + std::min(i, live.size()), unavailable[i]);
  }
  std::string result;
  for (const auto& entry : live)
  {
    if (!result.empty())
      result += ';';
    result += entry;
  }
  return result;
}
}  // namespace AudioCommon
