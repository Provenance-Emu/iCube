// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import <XCTest/XCTest.h>
#import "ResumeStateStaging.h"

@interface ResumeStateStagingTests : XCTestCase
@end

@implementation ResumeStateStagingTests
{
  NSString* _folder;
  NSString* _slot;
  NSString* _temporary;
  NSString* _resume;
}

- (void)setUp
{
  [super setUp];
  _folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
  XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtPath:_folder
                                        withIntermediateDirectories:NO
                                                         attributes:nil
                                                              error:nil]);
  _slot = [_folder stringByAppendingPathComponent:@"game.s01"];
  _temporary = [_folder stringByAppendingPathComponent:@"resume.tmp"];
  _resume = [_folder stringByAppendingPathComponent:@"resume.sav"];
  XCTAssertTrue([[@"snapshot" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:_slot
                                                                       atomically:NO]);
  XCTAssertTrue([[@"previous" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:_resume
                                                                       atomically:NO]);
}

- (void)tearDown
{
  [NSFileManager.defaultManager removeItemAtPath:_folder error:nil];
  [super tearDown];
}

- (void)checkIndependentSnapshot
{
  XCTAssertEqualObjects([NSData dataWithContentsOfFile:_resume],
                        [@"previous" dataUsingEncoding:NSUTF8StringEncoding]);
  XCTAssertEqualObjects([NSData dataWithContentsOfFile:_temporary],
                        [NSData dataWithContentsOfFile:_slot]);
  // Write in place so a hard link cannot pass this test via an atomic file replacement.
  XCTAssertTrue([[@"changed" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:_slot
                                                                      atomically:NO]);
  XCTAssertEqualObjects([NSData dataWithContentsOfFile:_temporary],
                        [@"snapshot" dataUsingEncoding:NSUTF8StringEncoding]);
}

- (void)testStagesIndependentSnapshot
{
  XCTAssertTrue(
      DOLStageResumeState(_slot.fileSystemRepresentation, _temporary.fileSystemRepresentation));
  [self checkIndependentSnapshot];
}

- (void)testUnsupportedCloningFallsBackToCopy
{
  auto unsupported = [](const char*, const char*, uint32_t) {
    errno = ENOTSUP;
    return -1;
  };
  XCTAssertTrue(DOLStageResumeState(_slot.fileSystemRepresentation,
                                    _temporary.fileSystemRepresentation, unsupported));
  [self checkIndependentSnapshot];
  XCTAssertFalse(DOLStageResumeState(_slot.fileSystemRepresentation,
                                     _resume.fileSystemRepresentation, unsupported));
  XCTAssertEqualObjects([NSData dataWithContentsOfFile:_resume],
                        [@"previous" dataUsingEncoding:NSUTF8StringEncoding]);
}

- (void)testCloneIOErrorDoesNotAttemptASecondWrite
{
  auto fail = [](const char*, const char*, uint32_t) {
    errno = EIO;
    return -1;
  };
  XCTAssertFalse(DOLStageResumeState(_slot.fileSystemRepresentation,
                                     _temporary.fileSystemRepresentation, fail));
  XCTAssertFalse([NSFileManager.defaultManager fileExistsAtPath:_temporary]);
  XCTAssertEqualObjects([NSData dataWithContentsOfFile:_resume],
                        [@"previous" dataUsingEncoding:NSUTF8StringEncoding]);
}

- (void)testMissingSourceAndExistingDestinationFailWithoutReplacingResume
{
  XCTAssertFalse(
      DOLStageResumeState(_temporary.fileSystemRepresentation, _resume.fileSystemRepresentation));
  XCTAssertFalse(
      DOLStageResumeState(_slot.fileSystemRepresentation, _resume.fileSystemRepresentation));
  XCTAssertEqualObjects([NSData dataWithContentsOfFile:_resume],
                        [@"previous" dataUsingEncoding:NSUTF8StringEncoding]);
}
@end
