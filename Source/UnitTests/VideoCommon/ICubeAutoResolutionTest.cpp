// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#include "VideoCommon/ICubeAutoResolution.h"

namespace
{
using namespace VideoCommon::ICubeAutoResolution;

static_assert(IntegralScale(720, 480) == 2);
static_assert(IntegralScale(960, 480) == 2);
static_assert(IntegralScale(961, 480) == 3);
static_assert(IntegralScale(0, 480) == 1);
static_assert(IntegralScale(720, 0) == 1);
static_assert(IntegralScale(480, 480) == 1);
static_assert(IntegralScale(960, 576) == 2);
static_assert(IntegralScale(961, 576) == 2);

// Force-progressive already doubles the texture read. The VI scale input uses the same native
// full-frame height with or without the hack. A real 240p mode still uses 240 native lines.
static_assert(VIFrameHeight(240, true) == 480);
static_assert(VIFrameHeight(288, true) == 576);
static_assert(VIFrameHeight(480, false) == 480);
static_assert(VIFrameHeight(240, false) == 240);
static_assert(ImmediateFrameHeight(240, 240) == 480);
static_assert(ImmediateFrameHeight(480, 240) == 480);
static_assert(ImmediateFrameHeight(240, 0) == 240);
static_assert(ImmediateFrameHeight(448, 240) == 448);
// Immediate output may start before the VI has scanned out any XFB.
static_assert(IntegralScale(720, ImmediateFrameHeight(480, 0)) == 2);
static_assert(IntegralScale(720, ImmediateFrameHeight(240, 240)) == 2);

struct Picture
{
  int width;
  int top;
  int bottom;

  constexpr unsigned int OutputHeight(unsigned int drawable_height,
                                      unsigned int bezel_picture_height = 0) const
  {
    return PictureHeight(top, bottom, drawable_height, bezel_picture_height);
  }
};

constexpr Picture standard_picture{960, 360, 1080};
constexpr Picture widescreen_picture{1280, 360, 1080};
static_assert(standard_picture.OutputHeight(1440) == 720);
static_assert(widescreen_picture.OutputHeight(1440) == 720);

// Consecutive frames of identical drawable size use the picture that was encoded for that frame.
constexpr Picture full_frame{1920, 0, 1440};
constexpr auto small_bezel = BezelPictureHeight(0.25, 0.75, 1440);
constexpr auto large_bezel = BezelPictureHeight(0.125, 0.875, 1440);
static_assert(small_bezel == 720);
static_assert(BezelPictureHeight(0.25, 0.75, 720) == 360);
static_assert(IntegralScale(full_frame.OutputHeight(1440, small_bezel), 480) == 2);
static_assert(IntegralScale(full_frame.OutputHeight(1440, large_bezel), 480) == 3);
static_assert(full_frame.OutputHeight(1440) == 1440);  // Artwork-only or failed encode.

// A plain picture is clipped to the actual drawable, even if a resize changes it between frames.
static_assert(full_frame.OutputHeight(960) == 960);
static_assert(full_frame.OutputHeight(961) == 961);
static_assert(Picture{1920, -150, 1100}.OutputHeight(960) == 960);
static_assert(Picture{1920, 1440, 1700}.OutputHeight(960) == 0);
static_assert(BezelPictureHeight(-0.2, 1.2, 1440) == 1440);
static_assert(BezelPictureHeight(0.2, 0.8, 1600) == 960);
static_assert(BezelPictureHeight(0.2, 0.800125, 1600) == 961);
static_assert(IntegralScale(BezelPictureHeight(0.2, 0.800125, 1600), 480) == 3);

static_assert([] {
  ScaleTransition transition;
  return transition.Observe(2, 961, 480) == 2 && transition.Observe(2, 960, 480) == 2 &&
         transition.Observe(2, 1440, 480) == 2 && transition.Observe(2, 700, 480) == 2 &&
         transition.Observe(2, 1080, 480) == 2 && transition.Observe(2, 1080, 480) == 2 &&
         transition.NeedsObservation(false) && !transition.NeedsObservation(true) &&
         transition.Observe(2, 1080, 480) == 3 && transition.observations == 0;
}());
static_assert(NeedsUpscale(640, 480, 1280, 960, 0, 0));
static_assert(!NeedsUpscale(640, 480, 1280, 960, 640, 480));
static_assert(!NeedsUpscale(640, 480, 1280, 960, 720, 472));
static_assert(NeedsUpscale(640, 480, 1280, 960, 960, 720));
static_assert(!NeedsUpscale(640, 480, 640, 480, 960, 720));

static_assert(CappedScale(3, 2, 6) == 2);
static_assert(CappedScale(3, 6, 2) == 2);
static_assert(CappedScale(3, 0, 6) == 1);
}  // namespace
