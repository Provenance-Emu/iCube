// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import <XCTest/XCTest.h>

#import "../Common/Jit/JitManager.h"

// Exercise the decision without attaching a debugger or requesting executable memory.
@interface TXMTestManager : JitManager
@property(nonatomic) bool attached;
@end

@implementation TXMTestManager
- (bool)deviceHasTxm
{
  return true;
}

- (bool)acquiredJit
{
  return true;
}

- (bool)checkIfDebuggerAttachedNow
{
  return self.attached;
}
@end

@interface TXMHandshakeTests : XCTestCase
@end

@implementation TXMHandshakeTests

- (void)testInterruptedBootBlocksRetryAndFailedResultClearsCookie
{
  TXMTestManager* first = [TXMTestManager new];
  const bool wasBlocked = first.txmHandshakeBlocked;
  [self addTeardownBlock:^{
    if (wasBlocked)
      [first beginTXMHandshake];
    else
      [first clearTXMHandshakeCookie];
  }];

  [first clearTXMHandshakeCookie];
  XCTAssertFalse([first shouldAttemptTXMHandshake]);
  first.attached = true;
  XCTAssertTrue([first shouldAttemptTXMHandshake]);
  [first beginTXMHandshake];

  TXMTestManager* recovery = [TXMTestManager new];
  recovery.attached = true;
  XCTAssertTrue(recovery.txmHandshakeBlocked);
  XCTAssertFalse([recovery shouldAttemptTXMHandshake]);
  [recovery noteTXMHandshakeResult:false];
  XCTAssertFalse(recovery.txmAuthorized);
  XCTAssertFalse(recovery.txmHandshakeBlocked);

  TXMTestManager* repeat = [TXMTestManager new];
  XCTAssertFalse(repeat.txmHandshakeBlocked);
  XCTAssertFalse(repeat.txmAuthorized);
  repeat.attached = true;
  XCTAssertTrue([repeat shouldAttemptTXMHandshake]);
  [repeat beginTXMHandshake];
  [repeat noteTXMHandshakeResult:false];
  XCTAssertFalse(repeat.txmAuthorized);
  XCTAssertFalse(repeat.txmHandshakeBlocked);
}
@end
