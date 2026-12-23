// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import <XCTest/XCTest.h>
#import "TerminationDrain.h"

using Clock = std::chrono::steady_clock;

@interface TerminationDrainTests : XCTestCase
@end

@implementation TerminationDrainTests

- (void)testRendererCanFinishOnHostQueueBeforeConfigSave
{
  XCTestExpectation* finished = [self expectationWithDescription:@"teardown drained"];
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    __block auto state = Core::State::Paused;
    __block int stops = 0;
    __block int saves = 0;
    const bool drained = DOLDrainForTermination(
        Clock::now() + std::chrono::seconds(2),
        ^{
          return state;
        },
        ^{
          ++stops;
          state = Core::State::Stopping;
          // Simulate teardown that must re-enter the host queue before reporting completion.
          dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            DOLHostQueueRunSync(^{
              state = Core::State::Uninitialized;
            });
          });
        },
        ^{
          XCTAssertTrue(state == Core::State::Uninitialized);
          ++saves;
        });
    XCTAssertTrue(drained);
    XCTAssertEqual(stops, 1);
    XCTAssertEqual(saves, 1);
    [finished fulfill];
  });
  [self waitForExpectationsWithTimeout:5 handler:nil];
}

- (void)testStalledTeardownDoesNotSaveLiveConfig
{
  const bool drained = DOLDrainForTermination(
      Clock::now() + std::chrono::milliseconds(25),
      ^{
        return Core::State::Stopping;
      },
      ^{
        XCTFail(@"Stop already in progress");
      },
      ^{
        XCTFail(@"Renderer still live");
      });
  XCTAssertFalse(drained);
}

@end
