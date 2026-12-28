// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import <XCTest/XCTest.h>

#include <cfloat>
#include <cmath>

#import "PipelineArchiveBackgroundSave.h"

using Clock = std::chrono::steady_clock;

@interface PipelineArchiveBackgroundSaveTests : XCTestCase
@end

@implementation PipelineArchiveBackgroundSaveTests

- (void)testPausedGameWithAllowanceSaves
{
  const auto now = Clock::now();
  XCTAssertTrue(DOLShouldSavePipelineArchiveInBackground(Core::State::Paused, true, true, now,
                                                         now + kDOLPipelineArchiveSaveFloor));
}

- (void)testOnlyAPausedGameSaves
{
  const auto now = Clock::now();
  const auto deadline = now + std::chrono::seconds(30);
  for (const auto state : {Core::State::Uninitialized, Core::State::Running, Core::State::Stopping,
                           Core::State::Starting})
  {
    XCTAssertFalse(DOLShouldSavePipelineArchiveInBackground(state, true, true, now, deadline));
  }
}

- (void)testShortOrSpentAllowanceSkipsTheSave
{
  const auto now = Clock::now();
  const auto justShort = now + kDOLPipelineArchiveSaveFloor - std::chrono::milliseconds(1);
  XCTAssertFalse(
      DOLShouldSavePipelineArchiveInBackground(Core::State::Paused, true, true, now, justShort));
  XCTAssertFalse(DOLShouldSavePipelineArchiveInBackground(Core::State::Paused, true, true, now,
                                                          now - std::chrono::seconds(1)));
}

- (void)testTimeSpentBeforeTheSaveCountsAgainstTheAllowance
{
  const auto entered = Clock::now();
  const auto deadline = DOLBackgroundDeadline(entered, 30.0);
  XCTAssertTrue(DOLShouldSavePipelineArchiveInBackground(
      Core::State::Paused, true, true, entered + std::chrono::seconds(5), deadline));
  XCTAssertFalse(DOLShouldSavePipelineArchiveInBackground(
      Core::State::Paused, true, true, entered + std::chrono::seconds(25), deadline));
}

- (void)testDeadlineClampsWhatUIKitReports
{
  const auto now = Clock::now();
  XCTAssertTrue(DOLBackgroundDeadline(now, DBL_MAX) == now + kDOLBackgroundAllowanceCap);
  XCTAssertTrue(DOLBackgroundDeadline(now, 0) == now);
  XCTAssertTrue(DOLBackgroundDeadline(now, -5) == now);
  XCTAssertTrue(DOLBackgroundDeadline(now, NAN) == now);
  XCTAssertTrue(DOLBackgroundDeadline(now, 30.0) == now + std::chrono::seconds(30));
}

- (void)testUncommittedResumeStateSkipsTheSave
{
  const auto now = Clock::now();
  XCTAssertFalse(DOLShouldSavePipelineArchiveInBackground(Core::State::Paused, false, true, now,
                                                          now + std::chrono::seconds(30)));
}

- (void)testAnAppThatIsActiveAgainSkipsTheSave
{
  const auto now = Clock::now();
  XCTAssertFalse(DOLShouldSavePipelineArchiveInBackground(Core::State::Paused, true, false, now,
                                                          now + std::chrono::seconds(30)));
}

- (void)testWaitsForTheQueuedPause
{
  __block int reads = 0;
  __block int waits = 0;
  const Core::State state = DOLCoreStateAfterPauseSettles(
      ^{
        return ++reads < 4 ? Core::State::Running : Core::State::Paused;
      },
      ^{
        ++waits;
      });
  XCTAssertTrue(state == Core::State::Paused);
  XCTAssertEqual(waits, 3);
}

- (void)testStopsWaitingForAPauseThatNeverComes
{
  __block int waits = 0;
  const Core::State state = DOLCoreStateAfterPauseSettles(
      ^{
        return Core::State::Running;
      },
      ^{
        ++waits;
      },
      5);
  XCTAssertTrue(state == Core::State::Running);
  XCTAssertEqual(waits, 5);
}

- (void)testAStateOtherThanRunningIsNotWaitedOn
{
  for (const auto settled : {Core::State::Paused, Core::State::Stopping, Core::State::Uninitialized,
                             Core::State::Starting})
  {
    __block int waits = 0;
    const Core::State state = DOLCoreStateAfterPauseSettles(
        ^{
          return settled;
        },
        ^{
          ++waits;
        });
    XCTAssertTrue(state == settled);
    XCTAssertEqual(waits, 0);
  }
}

@end
