// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import <XCTest/XCTest.h>

#include <array>
#include <memory>
#include <optional>
#include <string>

#include "Common/CommonTypes.h"
#include "Common/Config/Config.h"
#include "Common/Config/Layer.h"
#include "Common/FatFsUtil.h"
#include "Core/Config/MainSettings.h"
#include "Core/HW/EXI/EXI_DeviceSD.h"
#include "Core/System.h"

namespace
{
constexpr size_t kBlockSize = 512;
constexpr u8 kGoIdleState = 0;
constexpr u8 kReadSingleBlock = 17;
constexpr u8 kWriteSingleBlock = 24;
// The one command whose CRC a card checks before CRCs are switched off.
constexpr u8 kGoIdleStateCRC = 0x95;
// What a host that sends no CRC puts in its place.
constexpr u8 kNoCRC = 0xff;
constexpr u8 kInIdleState = 0x01;
constexpr u8 kStartBlock = 0xfe;
constexpr u8 kDataAccepted = 0x05;

using Block = std::array<u8, kBlockSize>;

/// The host's side of the adapter: one byte at a time, as a program's SD driver sends them.
struct Host
{
  ExpansionInterface::CEXISD& card;

  void Send(u8 byte) { card.ImmWrite(u32{byte} << 24, 1); }
  u8 Receive() { return static_cast<u8>(card.ImmRead(1) >> 24); }

  void Command(u8 command, u32 argument, u8 crc)
  {
    Send(0x40 | command);
    for (int shift = 24; shift >= 0; shift -= 8)
      Send(static_cast<u8>(argument >> shift));
    Send(crc);
  }
};

/// The adapter reads the image named for the run when it is created, as it is at boot. The app
/// running the tests gets back whatever it had there.
std::unique_ptr<ExpansionInterface::CEXISD> AdapterForImage(const std::string& image)
{
  const auto layer = Config::GetLayer(Config::LayerType::CurrentRun);
  const auto& location = Config::MAIN_GC_SD_CARD_PATH.GetLocation();
  const std::optional<std::string> saved = layer->Get<std::string>(location);
  Config::SetCurrent(Config::MAIN_GC_SD_CARD_PATH, image);
  auto card = std::make_unique<ExpansionInterface::CEXISD>(Core::System::GetInstance());
  if (saved)
    Config::SetCurrent(Config::MAIN_GC_SD_CARD_PATH, *saved);
  else
    Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_GC_SD_CARD_PATH);
  return card;
}

bool NeverCancelled()
{
  return false;
}
}  // namespace

/// The SD adapter the emulator core puts in slot B, against a card the core packed itself: what
/// an installed homebrew program meets when it mounts its card.
@interface HomebrewSDAdapterTests : XCTestCase
@end

@implementation HomebrewSDAdapterTests
{
  NSURL* _scratch;
}

- (void)setUp
{
  _scratch = [[NSFileManager.defaultManager.temporaryDirectory
      URLByAppendingPathComponent:[@"homebrew-adapter-"
                                      stringByAppendingString:NSUUID.UUID.UUIDString]
                      isDirectory:YES] URLByResolvingSymlinksInPath];
  [NSFileManager.defaultManager createDirectoryAtURL:_scratch
                         withIntermediateDirectories:YES
                                          attributes:nil
                                               error:nil];
}

- (void)tearDown
{
  [NSFileManager.defaultManager removeItemAtURL:_scratch error:nil];
}

- (NSData*)blockOfImage:(NSURL*)image atOffset:(unsigned long long)offset
{
  NSFileHandle* handle = [NSFileHandle fileHandleForReadingFromURL:image error:nil];
  [handle seekToOffset:offset error:nil];
  NSData* block = [handle readDataUpToLength:kBlockSize error:nil];
  [handle closeAndReturnError:nil];
  return block;
}

- (NSDate*)modificationDateOf:(NSURL*)file
{
  return [NSFileManager.defaultManager attributesOfItemAtPath:file.path
                                                        error:nil][NSFileModificationDate];
}

- (void)testAdapterReadsAndWritesTheCardTheCorePacked
{
  NSFileManager* files = NSFileManager.defaultManager;
  NSURL* folder = [_scratch URLByAppendingPathComponent:@"card" isDirectory:YES];
  NSURL* program = [folder URLByAppendingPathComponent:@"apps/quest/quest.dol"];
  NSData* contents = [@"the program's own bytes" dataUsingEncoding:NSUTF8StringEncoding];
  XCTAssertTrue([files createDirectoryAtURL:program.URLByDeletingLastPathComponent
                withIntermediateDirectories:YES
                                 attributes:nil
                                      error:nil]);
  XCTAssertTrue([contents writeToURL:program atomically:YES]);

  NSURL* image = [_scratch URLByAppendingPathComponent:@"card.img"];
  XCTAssertTrue(
      Common::PackFolderToGCSDImage(folder.path.UTF8String, image.path.UTF8String, NeverCancelled));
  NSNumber* size = [files attributesOfItemAtPath:image.path error:nil][NSFileSize];
  XCTAssertEqual(size.unsignedLongLongValue, Common::GC_SD_IMAGE_MIN_SIZE);
  NSDate* packed = [self modificationDateOf:image];
  NSData* firstBlock = [self blockOfImage:image atOffset:0];
  XCTAssertEqual(firstBlock.length, kBlockSize);

  auto card = AdapterForImage(image.path.UTF8String);
  XCTAssertTrue(card->IsPresent());
  Host host{*card};

  host.Command(kGoIdleState, 0, kGoIdleStateCRC);
  XCTAssertEqual(host.Receive(), kInIdleState);

  // The first block of the card: the FAT boot sector a program's libfat mounts from.
  host.Command(kReadSingleBlock, 0, kNoCRC);
  XCTAssertEqual(host.Receive(), 0);
  XCTAssertEqual(host.Receive(), kStartBlock);
  Block block;
  for (u8& byte : block)
    byte = host.Receive();
  const u8 crcHigh = host.Receive();
  const u8 crcLow = host.Receive();
  XCTAssertEqualObjects([NSData dataWithBytes:block.data() length:block.size()], firstBlock);
  XCTAssertEqual(block[510], 0x55);
  XCTAssertEqual(block[511], 0xaa);

  // Write the same block, with the checksum the card gave for it, to the card's last block.
  const u32 lastBlock = static_cast<u32>(Common::GC_SD_IMAGE_MIN_SIZE - kBlockSize);
  host.Command(kWriteSingleBlock, lastBlock, kNoCRC);
  XCTAssertEqual(host.Receive(), 0);
  host.Send(kStartBlock);
  for (const u8 byte : block)
    host.Send(byte);
  host.Send(crcHigh);
  host.Send(crcLow);
  XCTAssertEqual(host.Receive(), kDataAccepted);

  // The core has shut down: the image is complete on disk, and newer than when it was packed,
  // which is how the app knows to copy the program's files back.
  card.reset();
  XCTAssertEqualObjects([self blockOfImage:image atOffset:lastBlock], firstBlock);
  XCTAssertNotEqualObjects([self modificationDateOf:image], packed);

  // Still a card the core can read: the program comes back out of it unchanged.
  NSURL* unpacked = [_scratch URLByAppendingPathComponent:@"unpacked" isDirectory:YES];
  XCTAssertTrue(Common::UnpackGCSDImageToFolder(image.path.UTF8String, unpacked.path.UTF8String,
                                                NeverCancelled));
  NSData* read =
      [NSData dataWithContentsOfURL:[unpacked URLByAppendingPathComponent:@"apps/quest/quest.dol"]];
  XCTAssertEqualObjects(read, contents);
}

- (void)testAdapterWithNoImageIsAnEmptySlot
{
  auto card = AdapterForImage("");
  XCTAssertFalse(card->IsPresent());
}
@end
