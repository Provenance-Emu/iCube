// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import <QuartzCore/CAMetalLayer.h>
#import <XCTest/XCTest.h>

@interface CAMetalLayer (ICubeDrawableTests)
- (void)configureDrawables:(BOOL)triple managed:(BOOL)managed;
@end

@interface MetalDrawablePolicyTests : XCTestCase
@end

@implementation MetalDrawablePolicyTests
- (CAMetalLayer*)layerForPolicy
{
  CAMetalLayer* layer = [NSClassFromString(@"SafeMainThreadMetalLayer") layer];
  XCTAssertNotNil(layer);
  return layer;
}

- (void)testRendererCannotOverrideManagedDoubleBuffering
{
  CAMetalLayer* layer = [self layerForPolicy];
  [layer configureDrawables:NO managed:YES];
  layer.maximumDrawableCount = 3;
  layer.allowsNextDrawableTimeout = NO;
  XCTAssertEqual(layer.maximumDrawableCount, 2u);
  XCTAssertTrue(layer.allowsNextDrawableTimeout);
  [layer configureDrawables:YES managed:YES];
  XCTAssertEqual(layer.maximumDrawableCount, 3u);
  [layer configureDrawables:NO managed:NO];
  XCTAssertEqual(layer.maximumDrawableCount, 2u);
  layer.maximumDrawableCount = 3;
  XCTAssertEqual(layer.maximumDrawableCount, 3u);
  XCTAssertFalse(layer.allowsNextDrawableTimeout);
}

// Measure a render worker issuing one hundred frames of the actual setter pair and drain main.
- (void)benchmarkManaged:(BOOL)managed
{
  CAMetalLayer* layer = [self layerForPolicy];
  [layer configureDrawables:NO managed:managed];
  [self measureBlock:^{
    XCTestExpectation* drained = [self expectationWithDescription:@"Layer updates drained"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      for (int frame = 0; frame < 100; ++frame)
      {
        layer.maximumDrawableCount = 3;
        layer.allowsNextDrawableTimeout = NO;
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        [drained fulfill];
      });
    });
    [self waitForExpectationsWithTimeout:5 handler:nil];
    XCTAssertEqual(layer.maximumDrawableCount, managed ? 2u : 3u);
    XCTAssertEqual(layer.allowsNextDrawableTimeout, managed);
  }];
}

- (void)testManagedRenderWorkerCost
{
  [self benchmarkManaged:YES];
}

- (void)testLegacyRenderWorkerCost
{
  [self benchmarkManaged:NO];
}
@end
