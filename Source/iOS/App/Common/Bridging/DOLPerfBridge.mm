// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

// TARGET PATH (when integrated):
//   Source/iOS/App/Common/Bridging/DOLPerfBridge.mm

#import "DOLPerfBridge.h"

#import <Foundation/Foundation.h>

// C++ includes
#include <cmath>
#include <string>

#include "Common/Config/Config.h"
#include "Core/Config/GraphicsSettings.h"
#include "Core/Config/MainSettings.h"
#include "Core/Core.h"
#include "Core/PowerPC/PowerPC.h"
#include "Core/System.h"  // 2606: PerformanceMetrics lives on Core::System
#include "VideoCommon/PerformanceMetrics.h"
#include "VideoCommon/VideoConfig.h"

static NSString* ICubePerfFlag(bool value)
{
  return value ? @"on" : @"off";
}

static NSString* ICubePerfShaderModeLabel(ShaderCompilationMode mode)
{
  switch (mode)
  {
  case ShaderCompilationMode::Synchronous:
    return @"sync";
  case ShaderCompilationMode::SynchronousUberShaders:
    return @"sync_uber";
  case ShaderCompilationMode::AsynchronousUberShaders:
    return @"async_uber";
  case ShaderCompilationMode::AsynchronousSkipRendering:
    return @"async_skip";
  }
  return @"unknown";
}

// The configured backend is free text in the user's config file, so only Dolphin's own backend
// names are reported; anything else becomes one fixed label.
static NSString* ICubePerfBackendLabel(const std::string& name)
{
  if (name.empty())
    return @"default";
  if (name == "Metal")
    return @"Metal";
  if (name == "Vulkan")
    return @"Vulkan";
  if (name == "OGL")
    return @"OGL";
  if (name == "Software Renderer")
    return @"Software Renderer";
  if (name == "Null")
    return @"Null";
  return @"other";
}

// The setting stores an exponent (Force4x is 2); the label is the factor the user picked.
static NSString* ICubePerfAnisotropyLabel(AnisotropicFilteringMode mode)
{
  switch (mode)
  {
  case AnisotropicFilteringMode::Default:
    return @"default";
  case AnisotropicFilteringMode::Force1x:
    return @"1x";
  case AnisotropicFilteringMode::Force2x:
    return @"2x";
  case AnisotropicFilteringMode::Force4x:
    return @"4x";
  case AnisotropicFilteringMode::Force8x:
    return @"8x";
  case AnisotropicFilteringMode::Force16x:
    return @"16x";
  }
  return @"unknown";
}

// A clock or speed multiplier as a whole percent in steps of 10, so the label set stays small.
static NSString* ICubePerfPercentLabel(float ratio)
{
  const long percent = std::lround(static_cast<double>(ratio) * 10.0) * 10;
  return [NSString stringWithFormat:@"%ld", percent];
}

@implementation DOLPerfBridge

+ (NSDictionary<NSString*, NSNumber*>*)snapshot
{
  // System::GetPerfMetrics() is the global instance declared at the bottom of
  // PerformanceMetrics.h. Its getters are atomic / any-thread-safe, so no
  // locking or main-thread hop is needed here.
  const double fps = Core::System::GetInstance().GetPerfMetrics().GetFPS();
  const double vps = Core::System::GetInstance().GetPerfMetrics().GetVPS();
  const double speed = Core::System::GetInstance().GetPerfMetrics().GetSpeed();
  const double maxSpeed = Core::System::GetInstance().GetPerfMetrics().GetMaxSpeed();

  // frameTimeMs is *derived* from the smoothed FPS — average frame time, not a
  // per-frame dt. Kept for backwards compatibility / a quick smoothed read.
  const double frameTimeMs = (fps > 0.0) ? (1000.0 / fps) : 0.0;

  // rawFrameTimeMs is the last raw per-frame delta (PerformanceMetrics core
  // accessor added for this bench). The benchmark samples THIS at display rate
  // and de-dups on change to build a true frame-time distribution / 1%-low.
  const double rawFrameTimeMs =
      Core::System::GetInstance().GetPerfMetrics().GetLastRawFrameTimeMs();

  // GPU time per presented frame summed over the Metal command buffers, and the MetalFX share.
  const double gpuFrameMs = Core::System::GetInstance().GetPerfMetrics().GetGPUFrameMs();
  const double gpuUpscaleMs = Core::System::GetInstance().GetPerfMetrics().GetGPUUpscaleMs();

  return @{
    @"fps" : @(fps),
    @"vps" : @(vps),
    @"speed" : @(speed),
    @"maxSpeed" : @(maxSpeed),
    @"frameTimeMs" : @(frameTimeMs),
    @"rawFrameTimeMs" : @(rawFrameTimeMs),
    @"gpuFrameMs" : @(gpuFrameMs),
    @"gpuUpscaleMs" : @(gpuUpscaleMs),
  };
}

+ (NSDictionary<NSString*, NSString*>*)settingsSnapshot
{
  const bool overclocked = Config::Get(Config::MAIN_OVERCLOCK_ENABLE);
  const bool viOverclocked = Config::Get(Config::MAIN_VI_OVERCLOCK_ENABLE);
  const float speedLimit = Config::Get(Config::MAIN_EMULATION_SPEED);

  return @{
    @"gfx_backend" : ICubePerfBackendLabel(Config::Get(Config::MAIN_GFX_BACKEND)),
    @"cpu_core" :
        [NSString stringWithFormat:@"%d", static_cast<int>(Config::Get(Config::MAIN_CPU_CORE))],
    @"dual_core" : ICubePerfFlag(Config::Get(Config::MAIN_CPU_THREAD)),
    @"efb_scale" : [NSString stringWithFormat:@"%d", Config::Get(Config::GFX_EFB_SCALE)],
    @"shader_mode" : ICubePerfShaderModeLabel(Config::Get(Config::GFX_SHADER_COMPILATION_MODE)),
    @"msaa" :
        [NSString stringWithFormat:@"%u", static_cast<unsigned>(Config::Get(Config::GFX_MSAA))],
    @"ssaa" : ICubePerfFlag(Config::Get(Config::GFX_SSAA)),
    @"anisotropy" : ICubePerfAnisotropyLabel(Config::Get(Config::GFX_ENHANCE_MAX_ANISOTROPY)),
    // Only whether one is set: a post-processing shader's name can be a user's own file.
    @"post_shader" : ICubePerfFlag(!Config::Get(Config::GFX_ENHANCE_POST_SHADER).empty()),
    @"metalfx" : ICubePerfFlag(Config::Get(Config::GFX_MTL_METALFX_SPATIAL_UPSCALE)),
    @"vsync" : ICubePerfFlag(Config::Get(Config::GFX_VSYNC)),
    @"skip_efb_to_ram" : ICubePerfFlag(Config::Get(Config::GFX_HACK_SKIP_EFB_COPY_TO_RAM)),
    @"overclock" : overclocked ? ICubePerfPercentLabel(Config::Get(Config::MAIN_OVERCLOCK)) :
                                 @"off",
    @"vi_overclock" :
            viOverclocked ? ICubePerfPercentLabel(Config::Get(Config::MAIN_VI_OVERCLOCK)) : @"off",
    // 0 is Dolphin's "unlimited".
    @"speed_limit" : speedLimit <= 0.0f ? @"unlimited" : ICubePerfPercentLabel(speedLimit),
  };
}

+ (BOOL)isCoreRunning
{
  return Core::IsRunning(Core::System::GetInstance());
}

@end
