// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <algorithm>
#include <array>
#include <chrono>
#include <string>
#include <string_view>

#include "VideoCommon/TextureConverterShaderGen.h"

namespace VideoCommon
{
// This is a hint list, never a shader binary or a native bitfield dump. Version the
// layout independently of the shader disk cache. A miss always uses the live shader.
class EFBCopyHistory
{
public:
  using UID = TextureConversionShaderGen::TCShaderUid;
  static constexpr size_t Capacity = 8;
  static constexpr size_t MaxBytes = 4 + 2 * Capacity;
  static constexpr auto Threshold = std::chrono::milliseconds(1);

  static bool Valid(u32 format) { return format <= 12 || format == 15; }

  // Only a newly learned key needs a disk checkpoint.
  bool Observe(const UID& uid, std::chrono::steady_clock::duration elapsed)
  {
    if (elapsed < Threshold || !Valid(static_cast<u32>(uid.GetUidData()->dst_format)))
      return false;
    if (std::find(m_entries.begin(), m_entries.begin() + m_size, uid) != m_entries.begin() + m_size)
      return false;
    if (m_size == Capacity)
    {
      std::move(m_entries.begin() + 1, m_entries.end(), m_entries.begin());
      --m_size;
    }
    m_entries[m_size++] = uid;
    return true;
  }

  std::string Encode() const
  {
    std::string bytes = "EFB1";
    for (size_t i = 0; i < m_size; ++i)
    {
      const auto& d = *m_entries[i].GetUidData();
      bytes.push_back(static_cast<char>(d.dst_format));
      bytes.push_back(static_cast<char>(d.efb_has_alpha | d.is_depth_copy << 1 |
                                        d.is_intensity << 2 | d.scale_by_half << 3 |
                                        d.all_copy_filter_coefs_needed << 4 |
                                        d.copy_filter_can_overflow << 5 | d.apply_gamma << 6));
    }
    return bytes;
  }

  bool Decode(std::string_view bytes)
  {
    if (bytes.size() > MaxBytes || bytes.size() % 2 || !bytes.starts_with("EFB1"))
      return false;
    EFBCopyHistory decoded;
    for (size_t i = 4; i < bytes.size(); i += 2)
    {
      const auto format = static_cast<u8>(bytes[i]);
      const auto flags = static_cast<u8>(bytes[i + 1]);
      if (!Valid(format) || flags > 127)
        return false;
      UID uid;
      auto& d = *uid.GetUidData();
      d.dst_format = static_cast<EFBCopyFormat>(format);
      d.efb_has_alpha = flags & 1;
      d.is_depth_copy = (flags >> 1) & 1;
      d.is_intensity = (flags >> 2) & 1;
      d.scale_by_half = (flags >> 3) & 1;
      d.all_copy_filter_coefs_needed = (flags >> 4) & 1;
      d.copy_filter_can_overflow = (flags >> 5) & 1;
      d.apply_gamma = (flags >> 6) & 1;
      decoded.Observe(uid, Threshold);
    }
    *this = decoded;
    return true;
  }

  template <class Compile>
  void Prewarm(Compile compile)
  {
    size_t kept = 0;
    for (size_t i = 0; i < m_size; ++i)
    {
      if (compile(m_entries[i]))
        m_entries[kept++] = m_entries[i];
    }
    m_size = kept;
  }

private:
  std::array<UID, Capacity> m_entries{};
  size_t m_size = 0;
};
}  // namespace VideoCommon
