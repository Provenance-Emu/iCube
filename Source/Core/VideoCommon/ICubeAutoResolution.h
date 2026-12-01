// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <algorithm>

namespace VideoCommon::ICubeAutoResolution
{
// A successful Metal bezel pass supplies normalized coordinates of the game inside the drawable.
constexpr unsigned int BezelPictureHeight(double top, double bottom, unsigned int drawable_height)
{
  const double extent = std::min(bottom, 1.0) - std::max(top, 0.0);
  if (extent <= 0 || drawable_height == 0)
    return 0;
  const double pixels = extent * drawable_height;
  const auto whole_pixels = static_cast<unsigned int>(pixels);
  // Round outward for Auto. Ignore floating-point noise from normalizing an integral aperture.
  constexpr double projection_tolerance = 1e-7;
  return std::max(1u, whole_pixels + (pixels - whole_pixels > projection_tolerance));
}

constexpr unsigned int PictureHeight(int top, int bottom, unsigned int drawable_height,
                                     unsigned int bezel_picture_height)
{
  if (bezel_picture_height > 0)
    return bezel_picture_height;

  return std::max(0, std::min(bottom, static_cast<int>(drawable_height)) - std::max(top, 0));
}

constexpr unsigned int VIFrameHeight(unsigned int field_height, bool interlaced)
{
  return interlaced ? 2 * field_height : field_height;
}

constexpr unsigned int ImmediateFrameHeight(unsigned int copy_height,
                                            unsigned int interlaced_field_height)
{
  // Immediate copies are already in native XFB lines. Only normalize a copy that matches the
  // active interlaced field, preserving full-height copies and other game-selected heights.
  return VIFrameHeight(copy_height,
                       interlaced_field_height > 0 && copy_height == interlaced_field_height);
}

constexpr unsigned int IntegralScale(unsigned int picture_height, unsigned int native_height)
{
  if (picture_height == 0 || native_height == 0)
    return 1;
  return picture_height / native_height + (picture_height % native_height != 0);
}

constexpr unsigned int CappedScale(unsigned int scale, int configured_max, unsigned int texture_max)
{
  return std::min(
      {scale, static_cast<unsigned int>(std::max(configured_max, 1)), std::max(texture_max, 1u)});
}
}  // namespace VideoCommon::ICubeAutoResolution
