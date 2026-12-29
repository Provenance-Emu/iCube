// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

// The adaptive clock's frame-rate guard, kept free of Dolphin and UIKit so the decision is unit
// tested (iCubeTests/AdaptiveClockFrameGuardTests.mm).
//
// The clock controller descends while the emulated speed reads below 100 %. That speed sensor
// cannot tell a game whose frame rate is what the clock buys: on a CPU-bound 60 fps title (F-Zero
// GX, Melee with 4 players) every underclock step raises the speed toward 100 % while the game
// finishes FEWER frames per real second, so the descent ends near the floor in slow motion. The
// guard compares what each operating point actually delivers, new game frames per wall second,
// against the highest point measured this run (CPU and VI both at their ceiling). A point that
// delivers clearly less is suspect; the controller re-measures at the reference and, if the
// reference really delivers more, goes back to it.
//
// Only a LARGE loss counts. Running at full speed costs host time (more VI fields, audio and XFB
// copies per wall second), so a struggling title shows a few percent fewer frames at the clock that
// makes it playable. Thresholds of 5 % (suspect) and 3 % (confirm) read that cost as starvation and
// parked GoldenEye 007 on an iPad Pro A12Z at 1.0 in slow motion, where a hand-set 0.68 ran at full
// speed. The losses this guard exists for are a third of the frames (Melee: 27 -> 18 fps).
//
// The rate counts unique presents (total minus duplicates). With Skip Duplicate XFBs on (the
// default) duplicates are never presented and so never counted; the total is then the unique
// count. The guard this replaces compared duplicate ratios and was blind in that configuration.

namespace AdaptiveClockFrameGuard
{
// Applied clocks of one window. A lever under manual control is passed equal to the reference.
struct OperatingPoint
{
  float cpu = 1.0f;
  float vi = 1.0f;
};

struct FrameWindow
{
  unsigned long long uniqueFrames = 0;
  double seconds = 0.0;
};

struct Reference
{
  bool valid = false;
  OperatingPoint point;
  double rate = 0.0;  // unique frames per wall second at `point`
};

enum class Verdict
{
  Ignore,          // too short to judge
  Reference,       // at/above the reference point with enough frames: becomes the new reference
  Keep,            // below the reference and delivers about as many frames: fine
  Suspect,         // below the reference and delivers clearly fewer frames
  NeedsReference,  // below the top with no reference yet (seeded boot): measure the top first
};

constexpr float kClockEpsilon = 0.001f;
// A window shorter than this is not a measurement (clock changed a moment ago).
constexpr double kMinWindowSeconds = 1.0;
// A reference needs this many new frames; fewer is loading or a black screen.
constexpr unsigned long long kMinReferenceFrames = 30;
// A lower point is judged from this many new frames. Below it the window is loading, not play
// (a starving 60 fps game still finishes ~15 frames per second).
constexpr unsigned long long kMinJudgedFrames = 10;
// A lower point losing more than this share of the reference rate is suspect, and the same loss
// against the re-measured reference confirms it. One rule for both paths: a seeded or fresh run has
// no reference when it trips (NeedsReference), so the confirmation is the only comparison it gets.
constexpr double kStarvationLoss = 0.15;

enum class WindowAction
{
  Evaluate,
  Extend,
  Restart,
};

// The search phase wakes after three 500 ms ticks. A 16 fps race cannot provide the
// 30 frames required for a reference in that interval. Keep the same clock and counters
// until there is a sample. Discard an empty/loading window instead of learning from it.
inline WindowAction SampleWindow(const FrameWindow& window, bool measuring_reference)
{
  const auto minimum = measuring_reference ? kMinReferenceFrames : kMinJudgedFrames;
  if (window.seconds >= kMinWindowSeconds && window.uniqueFrames >= minimum)
    return WindowAction::Evaluate;
  return window.seconds < 4.0 ? WindowAction::Extend : WindowAction::Restart;
}

// Start one fresh window on a cap change, even during loading. Once the ceiling
// stabilizes the controller must keep measuring and may step down further. On cooling,
// the old capped reference cannot be used to endorse an unmeasured higher clock.
struct ThermalWindow
{
  float ceiling = 1.0f;

  float before_cap = 1.0f;

  bool Changing(float next, bool manual) const { return !manual && next != ceiling; }

  // Keep the rollback point from before the first cap. A hot Search may still move
  // down. On partial or full cooling, remeasure the original request up to the new cap.
  float Restart(float next, float requested)
  {
    if (ceiling == 1.0f)
      before_cap = requested;
    const bool cooling = next > ceiling;
    ceiling = next;
    return Limit(cooling ? before_cap : requested);
  }

  float Limit(float requested) const { return requested < ceiling ? requested : ceiling; }
};

enum class FineRollback
{
  None,
  Stable,
  Baseline,
};

// A missed upward probe returns to the confirmed point first. A predictive drop that
// bought no speed returns to its pre-drop baseline, even if the bottleneck has changed.
inline FineRollback FineTuneRollback(bool confirmed, float stable, float current, double speed_gain,
                                     double minimum_gain)
{
  if (confirmed && stable < current - kClockEpsilon)
    return FineRollback::Stable;
  if (speed_gain < minimum_gain)
    return FineRollback::Baseline;
  return FineRollback::None;
}

// When the existing sensor positively identifies a GPU bottleneck, a downward CPU/VI
// sweep trades away guest work without addressing that limit. A failed probe must
// still get its normal rollback, and thermal protection always takes precedence.
inline bool HoldForGpu(bool gpu_bound, bool meets_target, bool rollback_pending, bool cool)
{
  return gpu_bound && !meets_target && !rollback_pending && cool;
}

inline double Rate(const FrameWindow& w)
{
  return w.seconds > 0.0 ? (double)w.uniqueFrames / w.seconds : 0.0;
}

inline bool IsBelow(const OperatingPoint& p, const OperatingPoint& ref)
{
  return p.cpu < ref.cpu - kClockEpsilon || p.vi < ref.vi - kClockEpsilon;
}

// `top` is the highest point the controller may apply now (CPU at the thermal ceiling, VI 1.0).
inline Verdict Judge(const OperatingPoint& point, const FrameWindow& w, const Reference& ref,
                     const OperatingPoint& top)
{
  if (w.seconds < kMinWindowSeconds)
    return Verdict::Ignore;
  const OperatingPoint& bar = ref.valid ? ref.point : top;
  if (!IsBelow(point, bar))
    return w.uniqueFrames >= kMinReferenceFrames ? Verdict::Reference : Verdict::Ignore;
  if (w.uniqueFrames < kMinJudgedFrames)
    return Verdict::Ignore;
  if (!ref.valid)
    return Verdict::NeedsReference;
  return Rate(w) < ref.rate * (1.0 - kStarvationLoss) ? Verdict::Suspect : Verdict::Keep;
}

// The re-measurement at the reference after a Suspect (or NeedsReference) window. True: the lower
// point lost more than kStarvationLoss of what the reference delivers now, so it was starving the
// game (not a scene change, and not the small cost of running at full speed).
inline bool ConfirmsStarvation(double suspectRate, const FrameWindow& atReference)
{
  return suspectRate < Rate(atReference) * (1.0 - kStarvationLoss);
}

// A confirmation window needs as many frames as a reference; fewer means measure again.
inline bool CanConfirm(const FrameWindow& atReference)
{
  return atReference.seconds >= kMinWindowSeconds &&
         atReference.uniqueFrames >= kMinReferenceFrames;
}
}  // namespace AdaptiveClockFrameGuard
