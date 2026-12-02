// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

/// Posted when a hardware Menu button press should open the pause menu.
/// Deliberately a *request*, not `DOLShowPauseMenu`: the Swift side
/// (`PauseGestureTracker.requestPauseMenu`) is the single sink that gates on
/// emulation actually running, coalesces duplicate routes for one physical
/// press, and pauses the core before showing the overlay.
FOUNDATION_EXPORT NSNotificationName const DOLRequestPauseMenuNotification;
FOUNDATION_EXPORT NSNotificationName const DOLMenuPressChangedNotification;
FOUNDATION_EXPORT NSNotificationName const DOLGameplayInputBeganNotification;

/// Posted when the user asks to recenter the Wii pointer (pause menu / top bar action). The touch
/// IR pads observe it to drop their drag state; the gyro pointer is recentered directly through
/// `TCDeviceMotion.recenterPointer`.
FOUNDATION_EXPORT NSNotificationName const DOLRecenterPointerNotification;

/// Posted by `PointerModeController` after the Wii pointer mode (`MAIN_TOUCH_PAD_IR_MODE`) changes,
/// so the emulation screen can update the live touch IR pad in place.
FOUNDATION_EXPORT NSNotificationName const DOLPointerModeDidChangeNotification;

/// Posted by the Controllers hub BEFORE it changes on-screen controls' visibility or style, so the
/// emulation screen stops re-deriving visibility from the touchscreen assignment, as it does for
/// the top bar's own buttons. It must precede the change: `overlayMode = .wii` posts
/// `ControllerAssignmentsChanged` synchronously.
FOUNDATION_EXPORT NSNotificationName const DOLOnScreenControlsChosenNotification;

/// Posted to edit the on-screen controls' layout in the running game (the Controllers hub's Edit
/// Layout…, a long-press on the overlay). The emulation screen closes whatever covers the game and
/// edits on the canvas the controls are played on, so a layout cannot move when play resumes.
FOUNDATION_EXPORT NSNotificationName const DOLEditTouchLayoutNotification;

/// Posted after a motion setting changes that decides whether the motion system runs (shake
/// detection), so the running emulation restarts it (`EmulationScreen`'s observer). Older posters
/// still use the literal string; this declares the same name for new code.
FOUNDATION_EXPORT NSNotificationName const DOLMotionSettingsChangedNotification;

/// How long Menu must be held to open the quit options. A release before this is a
/// short press and opens the pause menu instead. Exported so the GCController
/// Menu handlers use the same threshold as the UIPress path.
FOUNDATION_EXPORT const NSTimeInterval DOLMenuLongPressDuration;

#if TARGET_OS_MACCATALYST
@interface EmuEventVC : UIViewController
#else
#import <GameController/GameController.h>

@interface EmuEventVC : GCEventViewController
#endif
@property(nonatomic, copy, nullable) void (^showQuitMenu)(void);
+ (BOOL)isPauseOverlayVisible;
+ (BOOL)gameplayTouchIsActive;
+ (BOOL)menuPressIsActive;
@end
