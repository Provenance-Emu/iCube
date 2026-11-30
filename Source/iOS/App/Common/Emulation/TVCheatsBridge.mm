// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#include <bit>
#include <string_view>

#import "TVCheatsBridge.h"

#include <fmt/format.h>
#include <fmt/ranges.h>

#import "Common/FileUtil.h"
#import "Common/IniFile.h"
#import "Common/StringUtil.h"

#import "Core/ARDecrypt.h"
#import "Core/ActionReplay.h"
#import "Core/ConfigManager.h"
#import "Core/GeckoCode.h"
#import "Core/GeckoCodeConfig.h"
#import "FoundationStringUtil.h"

@implementation TVGeckoCodeInfo
- (instancetype)initWithName:(NSString*)name
                     creator:(NSString*)creator
                       notes:(NSString*)notes
                     enabled:(BOOL)enabled
              defaultEnabled:(BOOL)defaultEnabled
                 userDefined:(BOOL)userDefined
                   lineCount:(NSInteger)lineCount
{
  if (self = [super init])
  {
    _name = name;
    _creator = creator;
    _notes = notes;
    _enabled = enabled;
    _defaultEnabled = defaultEnabled;
    _userDefined = userDefined;
    _lineCount = lineCount;
  }
  return self;
}
@end

@implementation TVActionReplayCodeInfo
- (instancetype)initWithName:(NSString*)name
                     enabled:(BOOL)enabled
              defaultEnabled:(BOOL)defaultEnabled
                 userDefined:(BOOL)userDefined
                   lineCount:(NSInteger)lineCount
{
  if (self = [super init])
  {
    _name = name;
    _enabled = enabled;
    _defaultEnabled = defaultEnabled;
    _userDefined = userDefined;
    _lineCount = lineCount;
  }
  return self;
}
@end

static TVGeckoCodeInfo* MakeGeckoInfo(const Gecko::GeckoCode& c)
{
  const std::string notes = fmt::format("{}", fmt::join(c.notes, "\n"));
  return [[TVGeckoCodeInfo alloc] initWithName:CppToFoundationString(c.name)
                                       creator:CppToFoundationString(c.creator)
                                         notes:CppToFoundationString(notes)
                                       enabled:c.enabled
                                defaultEnabled:c.default_enabled
                                   userDefined:c.user_defined
                                     lineCount:(NSInteger)c.codes.size()];
}

static TVActionReplayCodeInfo* MakeARInfo(const ActionReplay::ARCode& c)
{
  return [[TVActionReplayCodeInfo alloc] initWithName:CppToFoundationString(c.name)
                                              enabled:c.enabled
                                       defaultEnabled:c.default_enabled
                                          userDefined:c.user_defined
                                            lineCount:(NSInteger)c.ops.size()];
}

@implementation TVCheatsBridge

+ (void)downloadGeckoCodesForGameId:(NSString*)gameId
                           revision:(NSInteger)revision
                          gametdbId:(NSString*)gametdbId
                         completion:(void (^)(BOOL success, NSInteger downloadedCount,
                                              NSInteger addedCount))completion
{
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    Common::IniFile gameIniLocal;
    const std::string iniPath = std::string(File::GetUserPath(D_GAMESETTINGS_IDX))
                                    .append([gameId UTF8String])
                                    .append(".ini");
    gameIniLocal.Load(iniPath);
    const Common::IniFile gameIniDefault =
        SConfig::LoadDefaultGameIni([gameId UTF8String], (int)revision);
    std::vector<Gecko::GeckoCode> existing = Gecko::LoadCodes(gameIniDefault, gameIniLocal);
    // 2606: DownloadCodes returns std::expected<codes, http status>.
    auto downloadResult = Gecko::DownloadCodes([gametdbId UTF8String]);
    const bool ok = downloadResult.has_value();
    std::vector<Gecko::GeckoCode> downloaded =
        ok ? std::move(*downloadResult) : std::vector<Gecko::GeckoCode>{};
    if (!ok)
    {
      dispatch_async(dispatch_get_main_queue(), ^{
        completion(NO, 0, 0);
      });
      return;
    }
    std::size_t added = 0;
    for (const auto& code : downloaded)
    {
      auto it = std::find(existing.begin(), existing.end(), code);
      if (it == existing.end())
      {
        existing.push_back(code);
        ++added;
      }
    }
    Gecko::SaveCodes(gameIniLocal, existing);
    gameIniLocal.Save(iniPath);
    dispatch_async(dispatch_get_main_queue(), ^{
      completion(YES, (NSInteger)downloaded.size(), (NSInteger)added);
    });
  });
}

+ (BOOL)addGeckoCodeForGameId:(NSString*)gameId
                     revision:(NSInteger)revision
                         name:(NSString*)name
                      creator:(NSString*)creator
                     codeText:(NSString*)codeText
                    notesText:(NSString*)notesText
                      enabled:(BOOL)enabled
{
  std::vector<Gecko::GeckoCode::Code> entries;
  std::vector<std::string> notes;
  if (notesText)
  {
    notes = SplitString([notesText UTF8String], '\n');
  }
  NSArray<NSString*>* lines = [codeText componentsSeparatedByString:@"\n"];
  for (NSString* line in lines)
  {
    if (line.length == 0)
      continue;
    if (std::optional<Gecko::GeckoCode::Code> c = Gecko::DeserializeLine([line UTF8String]))
    {
      entries.push_back(*c);
    }
    else
    {
      return NO;
    }
  }
  if (entries.empty())
  {
    return NO;
  }
  Common::IniFile gameIniLocal;
  const std::string iniPath =
      std::string(File::GetUserPath(D_GAMESETTINGS_IDX)).append([gameId UTF8String]).append(".ini");
  gameIniLocal.Load(iniPath);
  const Common::IniFile gameIniDefault =
      SConfig::LoadDefaultGameIni([gameId UTF8String], (int)revision);
  std::vector<Gecko::GeckoCode> codes = Gecko::LoadCodes(gameIniDefault, gameIniLocal);
  Gecko::GeckoCode g;
  g.name = [name UTF8String];
  g.creator = [creator UTF8String];
  g.codes = std::move(entries);
  g.notes = std::move(notes);
  g.user_defined = true;
  g.enabled = enabled;
  codes.push_back(std::move(g));
  Gecko::SaveCodes(gameIniLocal, codes);
  return gameIniLocal.Save(iniPath);
}

+ (BOOL)addActionReplayCodeForGameId:(NSString*)gameId
                            revision:(NSInteger)revision
                                name:(NSString*)name
                            codeText:(NSString*)codeText
                             enabled:(BOOL)enabled
{
  NSArray<NSString*>* lines = [codeText componentsSeparatedByString:@"\n"];
  std::vector<ActionReplay::AREntry> entries;
  std::vector<std::string> encrypted;
  const auto flushEncrypted = [&]() {
    if (encrypted.empty())
      return true;
    const auto before = entries.size();
    const auto verification = ActionReplay::DecryptARCode(encrypted, &entries);
    encrypted.clear();
    return verification.has_value() || entries.size() > before;
  };
  for (NSString* line in lines)
  {
    if (line.length == 0)
      continue;
    const auto parsed = ActionReplay::DeserializeLine([line UTF8String]);
    if (std::holds_alternative<ActionReplay::AREntry>(parsed))
    {
      if (!flushEncrypted())
        return NO;
      entries.push_back(std::get<ActionReplay::AREntry>(parsed));
    }
    else if (std::holds_alternative<ActionReplay::EncryptedLine>(parsed))
    {
      const auto& block = std::get<ActionReplay::EncryptedLine>(parsed);
      // A line encodes 64 data bits plus one even-parity bit. Check it here so a
      // bad downloaded code returns NO before the core opens its parity-error dialog.
      constexpr std::string_view alphabet = "0123456789ABCDEFGHJKMNPQRTUVWXYZ";
      unsigned parity = 0;
      for (char c : block)
      {
        if (c >= 'a' && c <= 'z')
          c -= 'a' - 'A';
        if (c == 'I' || c == 'L')
          c = '1';
        else if (c == 'O')
          c = '0';
        else if (c == 'S')
          c = '5';
        const auto value = alphabet.find(c);
        if (value == std::string_view::npos)
          return NO;
        parity ^= std::popcount(static_cast<unsigned>(value)) & 1;
      }
      if (parity != 0)
        return NO;
      encrypted.emplace_back(block);
    }
    else
    {
      return NO;
    }
  }
  if (!flushEncrypted() || entries.empty())
  {
    return NO;
  }
  Common::IniFile gameIniLocal;
  const std::string iniPath =
      std::string(File::GetUserPath(D_GAMESETTINGS_IDX)).append([gameId UTF8String]).append(".ini");
  gameIniLocal.Load(iniPath);
  const Common::IniFile gameIniDefault =
      SConfig::LoadDefaultGameIni([gameId UTF8String], (int)revision);
  std::vector<ActionReplay::ARCode> codes = ActionReplay::LoadCodes(gameIniDefault, gameIniLocal);
  ActionReplay::ARCode ar;
  ar.name = [name UTF8String];
  ar.ops = std::move(entries);
  ar.user_defined = true;
  ar.enabled = enabled;
  codes.push_back(std::move(ar));
  ActionReplay::SaveCodes(&gameIniLocal, codes);
  return gameIniLocal.Save(iniPath);
}

+ (NSArray<TVGeckoCodeInfo*>*)geckoCodesForGameId:(NSString*)gameId revision:(NSInteger)revision
{
  Common::IniFile gameIniLocal;
  const std::string iniPath =
      std::string(File::GetUserPath(D_GAMESETTINGS_IDX)).append([gameId UTF8String]).append(".ini");
  gameIniLocal.Load(iniPath);
  const Common::IniFile gameIniDefault =
      SConfig::LoadDefaultGameIni([gameId UTF8String], (int)revision);
  std::vector<Gecko::GeckoCode> codes = Gecko::LoadCodes(gameIniDefault, gameIniLocal);
  NSMutableArray<TVGeckoCodeInfo*>* out = [NSMutableArray arrayWithCapacity:codes.size()];
  for (const auto& c : codes)
  {
    [out addObject:MakeGeckoInfo(c)];
  }
  return out;
}

+ (BOOL)setGeckoCodeEnabled:(BOOL)enabled
                    atIndex:(NSInteger)index
                  forGameId:(NSString*)gameId
                   revision:(NSInteger)revision
{
  Common::IniFile gameIniLocal;
  const std::string iniPath =
      std::string(File::GetUserPath(D_GAMESETTINGS_IDX)).append([gameId UTF8String]).append(".ini");
  gameIniLocal.Load(iniPath);
  const Common::IniFile gameIniDefault =
      SConfig::LoadDefaultGameIni([gameId UTF8String], (int)revision);
  std::vector<Gecko::GeckoCode> codes = Gecko::LoadCodes(gameIniDefault, gameIniLocal);
  if (index < 0 || (size_t)index >= codes.size())
    return NO;
  codes[(size_t)index].enabled = enabled;
  Gecko::SaveCodes(gameIniLocal, codes);
  return gameIniLocal.Save(iniPath);
}

+ (NSArray<TVActionReplayCodeInfo*>*)actionReplayCodesForGameId:(NSString*)gameId
                                                       revision:(NSInteger)revision
{
  Common::IniFile gameIniLocal;
  const std::string iniPath =
      std::string(File::GetUserPath(D_GAMESETTINGS_IDX)).append([gameId UTF8String]).append(".ini");
  gameIniLocal.Load(iniPath);
  const Common::IniFile gameIniDefault =
      SConfig::LoadDefaultGameIni([gameId UTF8String], (int)revision);
  std::vector<ActionReplay::ARCode> codes = ActionReplay::LoadCodes(gameIniDefault, gameIniLocal);
  NSMutableArray<TVActionReplayCodeInfo*>* out = [NSMutableArray arrayWithCapacity:codes.size()];
  for (const auto& c : codes)
  {
    [out addObject:MakeARInfo(c)];
  }
  return out;
}

+ (BOOL)setActionReplayCodeEnabled:(BOOL)enabled
                           atIndex:(NSInteger)index
                         forGameId:(NSString*)gameId
                          revision:(NSInteger)revision
{
  Common::IniFile gameIniLocal;
  const std::string iniPath =
      std::string(File::GetUserPath(D_GAMESETTINGS_IDX)).append([gameId UTF8String]).append(".ini");
  gameIniLocal.Load(iniPath);
  const Common::IniFile gameIniDefault =
      SConfig::LoadDefaultGameIni([gameId UTF8String], (int)revision);
  std::vector<ActionReplay::ARCode> codes = ActionReplay::LoadCodes(gameIniDefault, gameIniLocal);
  if (index < 0 || (size_t)index >= codes.size())
    return NO;
  codes[(size_t)index].enabled = enabled;
  ActionReplay::SaveCodes(&gameIniLocal, codes);
  return gameIniLocal.Save(iniPath);
}

@end
