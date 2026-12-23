// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later
#import <XCTest/XCTest.h>
#import "HostQueue.h"

#include <atomic>
#include <cstdint>
#include <memory>

namespace
{
// A value shaped like the heap pointer ICUBE-19V lost: the session wait in EmulationCoordinator
// faulted on 0x10132801e90, its `signal` pointer with 0x100 added to the upper word.
constexpr uint64_t kPattern = 0x0000000132801e18ull;
constexpr int kSlots = 96;

// Stands in for the frames a caller pushes straight after DOLHostQueueRunSync returns: fills the
// stack that call just left and counts the slots another thread changes.
__attribute__((noinline)) int ChangedSlotsInReusedStack(uint64_t* firstChange)
{
  volatile uint64_t slots[kSlots];
  for (int i = 0; i < kSlots; i++)
    slots[i] = kPattern;
  for (volatile int spin = 0; spin < 2000; spin = spin + 1)
  {
  }
  int changed = 0;
  for (int i = 0; i < kSlots; i++)
  {
    const uint64_t value = slots[i];
    if (value == kPattern)
      continue;
    if (changed++ == 0)
      *firstChange = value;
  }
  return changed;
}

struct StressRun
{
  dispatch_group_t workers = dispatch_group_create();
  std::atomic<bool> cancelled{false};
  std::atomic<int> completed{0};
  uint64_t firstChange = 0;
};

std::shared_ptr<StressRun> StartRun(int calls, void (^call)())
{
  auto run = std::make_shared<StressRun>();
  // Run off the main (host) thread so every call takes the cross-thread path.
  dispatch_group_async(run->workers, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    for (int i = 0; i < calls && !run->cancelled.load(); ++i)
    {
      call();
      if (ChangedSlotsInReusedStack(&run->firstChange) > 0)
        break;
      ++run->completed;
    }
  });
  return run;
}

bool FinishRun(const std::shared_ptr<StressRun>& run, dispatch_time_t deadline)
{
  if (dispatch_group_wait(run->workers, deadline) == 0)
    return true;

  // A lost wakeup is one of the regressions under test. An in-flight RunSync cannot be
  // interrupted. Let a slow call drain, but never wait forever or touch XCTest from the worker.
  run->cancelled.store(true);
  dispatch_group_wait(run->workers, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
  return false;
}
}  // namespace

@interface HostQueueRunSyncTests : XCTestCase
@end

@implementation HostQueueRunSyncTests

// DOLHostQueueRunSync waited on a Common::Event in its own stack frame. Event::Set() sets the flag
// before it locks the mutex and signals, so the waiter could return, and its caller reuse that
// stack, while the host queue was still inside Set(). On macOS the old code changed a slot to
// 0x0000010132801e18 or lost a wakeup within about 6,000 calls in 8 of 8 runs.
- (void)testRunSyncDoesNotTouchTheCallersStackAfterItReturns
{
  static const int kCalls = 20000;
  auto run = StartRun(kCalls, ^{
    DOLHostQueueRunSync(^{
    });
  });
  if (!FinishRun(run, dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC)))
  {
    XCTFail(@"DOLHostQueueRunSync timed out after %d calls", run->completed.load());
    return;
  }
  XCTAssertEqual(run->completed.load(), kCalls,
                 @"the host queue wrote into the caller's stack: 0x%016llx became 0x%016llx",
                 (unsigned long long)kPattern, (unsigned long long)run->firstChange);
}

- (void)testTimeoutStopsTheLoopAfterTheInFlightCall
{
  dispatch_semaphore_t entered = dispatch_semaphore_create(0);
  dispatch_semaphore_t resume = dispatch_semaphore_create(0);
  auto run = StartRun(2, ^{
    dispatch_semaphore_signal(entered);
    dispatch_semaphore_wait(resume, DISPATCH_TIME_FOREVER);
  });
  XCTAssertEqual(
      dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
  XCTAssertFalse(FinishRun(run, DISPATCH_TIME_NOW));
  // Release both potential calls so even a regression cannot strand the test worker.
  dispatch_semaphore_signal(resume);
  dispatch_semaphore_signal(resume);
  XCTAssertEqual(
      dispatch_group_wait(run->workers, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
  XCTAssertEqual(run->completed.load(), 1);
}

@end
