// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import "DOLSDCardBridge.h"

#include "Common/Config/Config.h"
#include "Common/FatFsUtil.h"
#include "Core/Config/GraphicsSettings.h"
#include "Core/Config/MainSettings.h"
#include "Core/HW/EXI/EXI_Device.h"

static bool NeverCancelled()
{
  return false;
}

extern "C" bool DOLSDCardPackFolder(const char* folder, const char* imagePath)
{
  return Common::PackFolderToGCSDImage(folder, imagePath, NeverCancelled);
}

extern "C" bool DOLSDCardUnpackImage(const char* imagePath, const char* folder)
{
  return Common::UnpackGCSDImageToFolder(imagePath, folder, NeverCancelled);
}

extern "C" void DOLSDCardInsertForThisRun(const char* imagePath, const char* programPath)
{
  Config::SetCurrent(Config::MAIN_GC_SD_CARD_PATH, std::string(imagePath));
  Config::SetCurrent(Config::MAIN_GC_EXECUTABLE_PATH_ARGUMENT, std::string(programPath));
  Config::SetCurrent(Config::MAIN_SLOT_B, ExpansionInterface::EXIDeviceType::SD);

  // Most homebrew draws straight into the framebuffer in memory and never issues the EFB copy
  // that Immediate XFB presents on, so with the app's default (Immediate XFB on) the program runs
  // behind a black picture. Present on scanout for this run.
  Config::SetCurrent(Config::GFX_HACK_IMMEDIATE_XFB, false);

  // libogc's network start-up never returns when Serial Port 1 is empty, which leaves a program
  // that brings the network up first (ClassiCube) on a black screen for good. Give the run the
  // built-in adapter unless the user has chosen a device for the port.
  if (Config::Get(Config::MAIN_SERIAL_PORT_1) == ExpansionInterface::EXIDeviceType::None)
  {
    Config::SetCurrent(Config::MAIN_SERIAL_PORT_1,
                       ExpansionInterface::EXIDeviceType::EthernetBuiltIn);
  }
}

extern "C" void DOLSDCardRemoveForThisRun(void)
{
  if (!Config::GetLayer(Config::LayerType::CurrentRun))
    return;
  Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_SLOT_B);
  Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_GC_SD_CARD_PATH);
  Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_GC_EXECUTABLE_PATH_ARGUMENT);
  Config::DeleteKey(Config::LayerType::CurrentRun, Config::GFX_HACK_IMMEDIATE_XFB);
  Config::DeleteKey(Config::LayerType::CurrentRun, Config::MAIN_SERIAL_PORT_1);
}
