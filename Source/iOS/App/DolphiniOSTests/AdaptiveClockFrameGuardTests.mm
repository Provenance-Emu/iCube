// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later
#import <XCTest/XCTest.h>
#include <initializer_list>
#include "../Common/Emulation/AdaptiveClockFrameGuard.h"
#include "../Common/Emulation/AdaptiveClockSeeds.h"

using namespace AdaptiveClockFrameGuard;

namespace
{
const OperatingPoint kNative{1.0f, 1.0f};

// `fps` new game frames per wall second over a `seconds`-long window.
FrameWindow Window(double fps, double seconds = 4.0)
{
  return FrameWindow{(unsigned long long)(fps * seconds + 0.5), seconds};
}

Reference ReferenceAt(OperatingPoint point, double fps)
{
  return Reference{true, point, fps};
}
}  // namespace

@interface AdaptiveClockFrameGuardTests : XCTestCase
@end

@implementation AdaptiveClockFrameGuardTests

- (void)testUndergroundSlowRaceGetsAReferenceBeforeAnotherClockChange
{
  for (double fps : {16.0, 18.0, 19.0})
  {
    const auto first = Window(fps, 1.5);
    XCTAssertFalse(CanConfirm(first));
    XCTAssertTrue(SampleWindow(first, true) == WindowAction::Extend);
    XCTAssertTrue(SampleWindow(first, false) == WindowAction::Evaluate);
    const auto next = Window(fps, 2.0);
    XCTAssertTrue(SampleWindow(next, true) == WindowAction::Evaluate);
    XCTAssertTrue(CanConfirm(next));
  }
}

- (void)testLoadingDoesNotJustifyAClockChange
{
  XCTAssertTrue(SampleWindow(Window(0, 1.5), true) == WindowAction::Extend);
  XCTAssertTrue(SampleWindow(Window(0, 4), true) == WindowAction::Restart);
  XCTAssertTrue(SampleWindow(Window(1, 7), false) == WindowAction::Restart);
  XCTAssertTrue(SampleWindow(Window(60, 0.5), true) == WindowAction::Extend);
  XCTAssertTrue(SampleWindow(Window(30, 1), true) == WindowAction::Evaluate);
  XCTAssertTrue(SampleWindow(Window(10, 1), false) == WindowAction::Evaluate);
}

- (void)testQueuedTicksAndCleanupCannotCrossRuns
{
  AdaptiveClock::Session session;
  const auto first = session.Start(false);
  XCTAssertTrue(session.IsCurrent(first));
  XCTAssertFalse(session.feedback.value_or(true));  // Live run overrides a changed preference.
  const auto cleanup = session.Stop();
  XCTAssertFalse(session.IsCurrent(first));
  XCTAssertTrue(session.IsCurrent(cleanup));
  XCTAssertTrue(session.feedback.value_or(true));
  const auto second = session.Start(true);
  XCTAssertFalse(session.IsCurrent(first));
  XCTAssertFalse(session.IsCurrent(cleanup));
  XCTAssertTrue(session.IsCurrent(second));
  XCTAssertTrue(session.feedback.value_or(false));
  session.Stop();
  session.Start(true);
  XCTAssertFalse(session.IsCurrent(second));  // Same settings, different game.
}

- (void)testSeedHistoryIsSeparateForEachGameAndPolicy
{
  const auto legacy = AdaptiveClock::KeysForGame(@"GNDE69", false);
  const auto feedback = AdaptiveClock::KeysForGame(@"GNDE69", true);
  const auto other = AdaptiveClock::KeysForGame(@"GGTE01", true);
  XCTAssertEqualObjects(legacy.cpu, @"adaptive_clock_cpu_legacy_GNDE69");
  XCTAssertEqualObjects(legacy.vi, @"adaptive_clock_vi_legacy_GNDE69");
  XCTAssertEqualObjects(feedback.cpu, @"adaptive_clock_cpu_feedback_GNDE69");
  XCTAssertEqualObjects(feedback.vi, @"adaptive_clock_vi_feedback_GNDE69");
  XCTAssertNotEqualObjects(other.cpu, feedback.cpu);
  XCTAssertNotEqualObjects(other.vi, feedback.vi);
  XCTAssertNil(AdaptiveClock::KeysForGame(nil, true).cpu);
  XCTAssertNil(AdaptiveClock::KeysForGame(@"", false).vi);
}

- (void)testNeitherPolicyReusesUntaggedClocksFromAnEarlierBuild
{
  NSString* suite = [@"AdaptiveClockTests." stringByAppendingString:NSUUID.UUID.UUIDString];
  NSUserDefaults* defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
  [defaults setFloat:0.55f forKey:@"adaptive_clock_cpu_GNDE69"];
  [defaults setFloat:0.90f forKey:@"adaptive_clock_vi_GNDE69"];
  const auto legacy = AdaptiveClock::KeysForGame(@"GNDE69", false);
  const auto feedback = AdaptiveClock::KeysForGame(@"GNDE69", true);
  XCTAssertNil([defaults objectForKey:legacy.cpu]);
  XCTAssertNil([defaults objectForKey:legacy.vi]);
  [defaults setFloat:0.75f forKey:legacy.cpu];
  [defaults setFloat:0.95f forKey:legacy.vi];
  XCTAssertNil([defaults objectForKey:feedback.cpu]);
  XCTAssertNil([defaults objectForKey:feedback.vi]);
  [defaults setFloat:0.65f forKey:feedback.cpu];
  [defaults setFloat:0.85f forKey:feedback.vi];
  XCTAssertEqual([defaults floatForKey:legacy.cpu], 0.75f);
  XCTAssertEqual([defaults floatForKey:legacy.vi], 0.95f);
  XCTAssertEqual([defaults floatForKey:@"adaptive_clock_cpu_GNDE69"], 0.55f);
  XCTAssertEqual([defaults floatForKey:@"adaptive_clock_vi_GNDE69"], 0.90f);
  [defaults removePersistentDomainForName:suite];
}

- (void)testSparseWindowsRespectThermalCapsAndManualControl
{
  ThermalWindow thermal;
  XCTAssertTrue(SampleWindow(Window(0, 1.5), true) == WindowAction::Extend);
  XCTAssertFalse(thermal.Changing(0.65f, true));
  XCTAssertEqual(thermal.Limit(1.0f), 1.0f);
  XCTAssertTrue(thermal.Changing(0.80f, false));
  XCTAssertEqual(thermal.Restart(0.80f, 1.0f), 0.80f);
  XCTAssertTrue(thermal.Changing(0.65f, false));
  XCTAssertEqual(thermal.Restart(0.65f, 0.80f), 0.65f);
  XCTAssertEqual(thermal.Limit(0.60f), 0.60f);
}

- (void)testProlongedCapRestartsOnlyOnceAndAllowsFurtherDownsteps
{
  ThermalWindow thermal;
  unsigned resets = 0;
  float cpu = 0.90f;
  for (int tick = 0; tick < 60; ++tick)
  {
    if (thermal.Changing(0.80f, false))
    {
      cpu = thermal.Restart(0.80f, cpu);
      ++resets;
      continue;
    }
    XCTAssertLessThanOrEqual(cpu, 0.80f);
    if (tick == 3)
      cpu = thermal.Limit(cpu - 0.10f);
  }
  XCTAssertEqual(resets, 1u);
  XCTAssertEqualWithAccuracy(cpu, 0.70f, 0.001f);
  XCTAssertTrue(thermal.Changing(1.0f, false));
  cpu = thermal.Restart(1.0f, cpu);
  XCTAssertEqual(cpu, 0.90f);
  XCTAssertFalse(thermal.Changing(1.0f, false));
  XCTAssertTrue(Judge({cpu, 1.0f}, Window(20), {}, kNative) == Verdict::NeedsReference);
}

- (void)testCoolingRecoversThePreCapRequestWithoutAcceptingAProbe
{
  ThermalWindow thermal;
  XCTAssertEqual(thermal.Restart(0.65f, 0.95f), 0.65f);
  XCTAssertEqual(thermal.Restart(0.80f, 0.60f), 0.80f);
  XCTAssertEqual(thermal.Restart(0.65f, 0.70f), 0.65f);
  XCTAssertEqual(thermal.Restart(1.0f, 0.65f), 0.95f);
  // A new episode starts from its own learned clock, even below the partial cap.
  XCTAssertEqual(thermal.Restart(0.80f, 0.73f), 0.73f);
  XCTAssertEqual(thermal.Restart(0.65f, 0.73f), 0.65f);
  XCTAssertEqual(thermal.Restart(0.80f, 0.65f), 0.73f);
  XCTAssertEqual(thermal.Restart(1.0f, 0.70f), 0.73f);
}

- (void)testGpuBoundDoesNotBlockFineTuneRecovery
{
  const auto up = FineTuneRollback(true, 0.70f, 0.80f, 0.01, 0.05);
  const auto down = FineTuneRollback(false, 0.70f, 0.70f, 0.01, 0.05);
  const auto gain = FineTuneRollback(false, 0.70f, 0.70f, 0.05, 0.05);
  XCTAssertTrue(up == FineRollback::Stable);
  XCTAssertTrue(down == FineRollback::Baseline);
  XCTAssertTrue(gain == FineRollback::None);
  XCTAssertFalse(HoldForGpu(true, false, up != FineRollback::None, true));
  XCTAssertFalse(HoldForGpu(true, false, down != FineRollback::None, true));
  XCTAssertTrue(HoldForGpu(true, false, gain != FineRollback::None, true));
}

- (void)testGpuBoundDoesNotStartADownwardCpuSweep
{
  XCTAssertTrue(HoldForGpu(true, false, false, true));
  XCTAssertFalse(HoldForGpu(false, false, false, true));
  XCTAssertFalse(HoldForGpu(true, true, false, true));
  XCTAssertFalse(HoldForGpu(true, false, true, true));
  XCTAssertFalse(HoldForGpu(true, false, false, false));
}

// F-Zero GX on the interpreter: clock 1.0 runs at ~55 % speed but every field is a new frame
// (~33 per wall second); clock 0.40 reaches 100 % speed with the game finishing ~20 frames per
// second. Speed alone reads 0.40 as better; the guard must not.
- (void)testFZeroUnderclockThatDeliversFewerFramesIsSuspect
{
  const Reference ref = ReferenceAt(kNative, 33.0);
  XCTAssertEqual(Judge({0.40f, 1.0f}, Window(20.0), ref, kNative), Verdict::Suspect);
  XCTAssertTrue(ConfirmsStarvation(20.0, Window(33.0)));
}

// With Skip Duplicate XFBs on, duplicates are never presented, so the window counts only unique
// frames and the duplicate count stays 0. The rate alone must still expose the loss.
- (void)testSuspectWithoutAnyDuplicateCount
{
  const Reference ref = ReferenceAt(kNative, 36.0);
  const FrameWindow uniqueOnly{30, 1.5};  // 20 fps, dups never counted
  XCTAssertEqual(Judge({0.30f, 1.0f}, uniqueOnly, ref, kNative), Verdict::Suspect);
}

// A 30 fps-by-design title that falls short at 1.0 (24 frames per second at 80 % speed) and
// reaches full speed at 0.80 delivers more frames there: keep the underclock.
- (void)testThirtyFpsTitleThatGainsFramesIsKept
{
  const Reference ref = ReferenceAt(kNative, 24.0);
  XCTAssertEqual(Judge({0.80f, 1.0f}, Window(30.0), ref, kNative), Verdict::Keep);
}

// An idle-loop title delivers the same frames at a lower clock: within noise, keep it.
- (void)testSameFramesWithinNoiseIsKept
{
  const Reference ref = ReferenceAt(kNative, 60.0);
  XCTAssertEqual(Judge({0.60f, 1.0f}, Window(58.5), ref, kNative), Verdict::Keep);
  XCTAssertEqual(Judge({0.60f, 1.0f}, Window(56.0), ref, kNative), Verdict::Keep);
  XCTAssertEqual(Judge({0.60f, 1.0f}, Window(48.0), ref, kNative), Verdict::Suspect);
}

// GoldenEye 007 (SJBE52) on an iPad Pro A12Z: auto learned 1.0 (slow motion) where a hand-set 0.68
// ran at full speed. The rates below are illustrative, not measured (~20 presents per second was
// seen at 0.68). Running at full speed costs a little host time (more VI fields, audio and XFB
// copies per wall second), so a game that already struggles shows a few percent fewer frames at
// the lower clock. That is not starvation: the underclock is what makes it playable.
- (void)testSmallFrameCostOfFullSpeedIsKept
{
  const Reference ref = ReferenceAt(kNative, 20.0);
  XCTAssertEqual(Judge({0.68f, 1.0f}, Window(18.5), ref, kNative), Verdict::Keep);
}

// The same title on a seeded or fresh run with no reference yet: the top is measured, and a top
// that is only ~5 % ahead must not park the CPU lever at native.
- (void)testSmallLeadAtTheTopDoesNotConfirm
{
  XCTAssertEqual(Judge({0.68f, 1.0f}, Window(18.5), Reference{}, kNative), Verdict::NeedsReference);
  XCTAssertFalse(ConfirmsStarvation(18.5, Window(19.5)));
  XCTAssertFalse(ConfirmsStarvation(18.5, Window(21.0)));
}

// Melee with 4 players on an iPhone 16 Pro Max: 1.0 gives 25-30 game fps at 85 % speed, 0.40
// gives 18 at "100 %". A loss this size is still caught and confirmed.
- (void)testMeleeSizedLossIsSuspectAndConfirms
{
  const Reference ref = ReferenceAt(kNative, 27.0);
  XCTAssertEqual(Judge({0.40f, 1.0f}, Window(18.0), ref, kNative), Verdict::Suspect);
  XCTAssertTrue(ConfirmsStarvation(18.0, Window(27.0)));
  XCTAssertEqual(Judge({0.40f, 1.0f}, Window(18.0), Reference{}, kNative), Verdict::NeedsReference);
  XCTAssertTrue(ConfirmsStarvation(18.0, Window(26.0)));
}

// Shedding VI (lower field rate) must be judged like the CPU lever, not waved through.
- (void)testViUnderclockIsJudged
{
  const Reference ref = ReferenceAt(kNative, 33.0);
  XCTAssertEqual(Judge({0.30f, 0.70f}, Window(21.0), ref, kNative), Verdict::Suspect);
  XCTAssertEqual(Judge({1.0f, 0.90f}, Window(25.0), ref, kNative), Verdict::Suspect);
}

// Loading or a black screen: too few frames to become the reference, and too few to judge.
- (void)testLoadingWindowsNeverBecomeTheReference
{
  XCTAssertEqual(Judge(kNative, Window(2.0), Reference{}, kNative), Verdict::Ignore);
  XCTAssertEqual(Judge(kNative, Window(30.0), Reference{}, kNative), Verdict::Reference);
  const Reference ref = ReferenceAt(kNative, 33.0);
  XCTAssertEqual(Judge({0.40f, 1.0f}, Window(1.0), ref, kNative), Verdict::Ignore);
  XCTAssertFalse(CanConfirm(Window(3.0)));
  XCTAssertTrue(CanConfirm(Window(33.0)));
}

// A window shorter than a second is not a measurement.
- (void)testShortWindowIsIgnored
{
  const Reference ref = ReferenceAt(kNative, 33.0);
  XCTAssertEqual(Judge({0.40f, 1.0f}, FrameWindow{5, 0.5}, ref, kNative), Verdict::Ignore);
}

// A seeded boot starts below native with no reference: no lower point is trusted until the top
// has been measured this run.
- (void)testSeededBootBelowNativeNeedsTheTopMeasuredFirst
{
  XCTAssertEqual(Judge({0.30f, 1.0f}, Window(20.0), Reference{}, kNative), Verdict::NeedsReference);
  XCTAssertEqual(Judge({0.30f, 0.80f}, Window(20.0), Reference{}, kNative),
                 Verdict::NeedsReference);
}

// The thermal ceiling lowers the top: a point at the ceiling is the top, not an underclock.
- (void)testThermalCeilingIsTheTop
{
  const OperatingPoint hot{0.80f, 1.0f};
  XCTAssertEqual(Judge(hot, Window(30.0), Reference{}, hot), Verdict::Reference);
  XCTAssertEqual(Judge({0.70f, 1.0f}, Window(20.0), ReferenceAt(hot, 30.0), hot), Verdict::Suspect);
}

// A higher point than the reference (cooled down, or a higher scene clock) re-bases it.
- (void)testPointAboveTheReferenceBecomesTheReference
{
  const Reference ref = ReferenceAt({0.80f, 1.0f}, 30.0);
  XCTAssertEqual(Judge(kNative, Window(31.0), ref, kNative), Verdict::Reference);
}

// A trip from a stale reference (a 60 fps menu before 33 fps racing) is not confirmed when the
// reference delivers no more in the current scene.
- (void)testSceneChangeDoesNotConfirm
{
  const Reference menu = ReferenceAt(kNative, 60.0);
  XCTAssertEqual(Judge({0.90f, 1.0f}, Window(34.0), menu, kNative), Verdict::Suspect);
  XCTAssertFalse(ConfirmsStarvation(34.0, Window(33.5)));
  XCTAssertFalse(ConfirmsStarvation(34.0, Window(34.5)));
}

@end
