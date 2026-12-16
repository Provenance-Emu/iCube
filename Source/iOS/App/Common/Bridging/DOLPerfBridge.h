// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

// TARGET PATH (when integrated):
//   Source/iOS/App/Common/Bridging/DOLPerfBridge.h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Read-only bridge surfacing Dolphin's global `System::GetPerfMetrics()`
/// (`VideoCommon/PerformanceMetrics.h`) to Swift/ObjC.
///
/// All underlying getters are documented as callable from any thread
/// (PerformanceMetrics.h:40 — "Getter Functions. May be called from any
/// thread."), so `+snapshot` is safe to call off the main thread. No
/// `@MainActor` hop is required for reads.
@interface DOLPerfBridge : NSObject

/// A point-in-time snapshot of the emulator's performance counters.
///
/// Keys (all `NSNumber`, never nil):
///  - `fps`            : rendered frames per second (`GetFPS`)
///  - `vps`            : vblanks per second (`GetVPS`)
///  - `speed`          : emulation speed as a ratio, 1.0 == 100% (`GetSpeed`)
///  - `maxSpeed`       : achievable speed ratio w/o throttle (`GetMaxSpeed`)
///  - `frameTimeMs`    : derived as `1000.0 / fps` (0 when fps == 0).
///                       Average frame time implied by the *smoothed* FPS.
///  - `rawFrameTimeMs` : last raw per-frame dt in ms
///                       (`GetLastRawFrameTimeMs`, atomic, any thread). This is
///                       the per-frame value the benchmark samples to compute a
///                       genuine 1%-low (vs the smoothed `frameTimeMs`).
+ (NSDictionary<NSString*, NSNumber*>*)snapshot;

/// The emulation settings that change how fast a game runs, as short labels.
///
/// Reads the merged `Config` layers, so call it once the game has booted to see per-game
/// overrides. Every value comes from a fixed set (numbers, on/off, backend and mode names):
/// nothing here names a game, a file or a user-supplied shader. `Config::Get` takes the config
/// read lock, so this is safe off the main thread.
///
/// Keys: `gfx_backend`, `cpu_core`, `dual_core`, `efb_scale`, `shader_mode`, `msaa`, `ssaa`,
/// `anisotropy`, `post_shader`, `metalfx`, `vsync`, `skip_efb_to_ram`, `overclock`, `vi_overclock`,
/// `speed_limit`.
+ (NSDictionary<NSString*, NSString*>*)settingsSnapshot;

/// Whether the core is in its running state (a paused game counts). The core leaves this state
/// before it removes a game's own config layers, so a `settingsSnapshot` that is followed by
/// `YES` here was read while those layers were still in place. Safe to call from any thread.
+ (BOOL)isCoreRunning;

@end

NS_ASSUME_NONNULL_END
