// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later
#import <XCTest/XCTest.h>
#import "HostQueue.h"

#include <atomic>
#include <cstdint>
#include <memory>
#include <thread>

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
  auto changedSlots = std::make_shared<std::atomic<int>>(0);
  auto firstChange = std::make_shared<std::atomic<uint64_t>>(0);
  auto completedCalls = std::make_shared<std::atomic<int>>(0);
  XCTestExpectation* finished = [self expectationWithDescription:@"every call returned"];

  // A plain thread: never the host thread, so every call takes the cross-thread path.
  std::thread([=] {
    for (int i = 0; i < kCalls; i++)
    {
      DOLHostQueueRunSync(^{
      });
      uint64_t value = 0;
      if (ChangedSlotsInReusedStack(&value) > 0 && changedSlots->fetch_add(1) == 0)
        firstChange->store(value);
      completedCalls->fetch_add(1);
    }
    [finished fulfill];
  }).detach();

  const XCTWaiterResult result = [XCTWaiter waitForExpectations:@[ finished ] timeout:120.0];
  XCTAssertEqual(result, XCTWaiterResultCompleted,
                 @"DOLHostQueueRunSync stopped returning after %d calls", completedCalls->load());
  XCTAssertEqual(changedSlots->load(), 0,
                 @"the host queue wrote into the caller's stack: 0x%016llx became 0x%016llx",
                 (unsigned long long)kPattern, (unsigned long long)firstChange->load());
}

@end
