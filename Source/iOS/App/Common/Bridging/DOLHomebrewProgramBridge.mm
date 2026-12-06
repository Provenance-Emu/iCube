// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import "DOLHomebrewProgramBridge.h"

#include <string>

#include "Common/CommonTypes.h"
#include "Common/FileUtil.h"
#include "Common/StringUtil.h"
#include "Core/Boot/DolReader.h"
#include "Core/Boot/ElfReader.h"

// More than a Wii's memory holds, with room to spare. A reader takes the whole file into memory,
// and an archive can unpack to far more than it weighed as a download.
static constexpr u64 MAX_PROGRAM_SIZE = 128ull * 1024 * 1024;

extern "C" bool DOLHomebrewProgramIsLoadable(const char* path)
{
  if (!path)
    return false;
  const std::string file(path);
  if (File::GetSize(file) > MAX_PROGRAM_SIZE)
    return false;
  std::string extension;
  SplitPath(file, nullptr, nullptr, &extension);
  Common::ToLower(&extension);
  if (extension == ".dol")
    return DolReader(file).IsValid();
  if (extension == ".elf")
  {
    // A boot loads only an executable ELF; one that needs relocating is turned away there.
    const ElfReader reader(file);
    return reader.IsValid() && reader.GetType() == ET_EXEC;
  }
  return false;
}
