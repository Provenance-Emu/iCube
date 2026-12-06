// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import "DOLHomebrewProgramBridge.h"

#include <string>

#include "Common/StringUtil.h"
#include "Core/Boot/DolReader.h"
#include "Core/Boot/ElfReader.h"

extern "C" bool DOLHomebrewProgramIsLoadable(const char* path)
{
  if (!path)
    return false;
  const std::string file(path);
  std::string extension;
  SplitPath(file, nullptr, nullptr, &extension);
  Common::ToLower(&extension);
  if (extension == ".dol")
    return DolReader(file).IsValid();
  if (extension == ".elf")
    return ElfReader(file).IsValid();
  return false;
}
