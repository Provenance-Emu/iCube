// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import <Foundation/Foundation.h>
#import <TargetConditionals.h>

#if TARGET_OS_MACCATALYST

NS_ASSUME_NONNULL_BEGIN

/// One row of the menu-bar menu.
@interface ICMacMenuEntry : NSObject
@property(nonatomic, copy, readonly) NSString* title;
@property(nonatomic, readonly) BOOL checked;
@property(nonatomic, readonly, getter=isSeparator) BOOL separator;
/// Nil for a row that only shows text.
@property(nonatomic, copy, readonly, nullable) void (^handler)(void);

+ (instancetype)separatorEntry NS_SWIFT_NAME(separator());
+ (instancetype)entryWithTitle:(NSString*)title
                       checked:(BOOL)checked
                       handler:(nullable void (^)(void))handler
    NS_SWIFT_NAME(init(title:checked:handler:));
@end

typedef NS_ENUM(NSInteger, ICMacFirstCloseResult) {
  /// AppKit's alert could not be shown.
  ICMacFirstCloseResultUnavailable = 0,
  ICMacFirstCloseResultKeepInMenuBar = 1,
  ICMacFirstCloseResultQuit = 2,
};

/// The few things the Mac build needs from AppKit that UIKit has no equivalent for: an item in the
/// menu bar, the Dock icon, the first-close alert, and activating, reopening or quitting the app.
/// Main thread only. Ported from Provenance's MacDesktopKit (MDKAppKitBridge); keep them in step.
@interface ICMacAppKitBridge : NSObject
/// False when AppKit's status bar could not be reached; the app then behaves as it does without
/// one.
+ (BOOL)installStatusItemWithSymbolName:(NSString*)symbolName toolTip:(NSString*)toolTip;

/// Replace the installed image, keeping the current one if decoding fails.
+ (void)updateStatusIcon:(NSData*)data
           templateImage:(BOOL)templateImage NS_SWIFT_NAME(updateStatusIcon(_:templateImage:));
+ (void)setStatusMenuEntries:(NSArray<ICMacMenuEntry*>*)entries;
/// YES uses the regular activation policy (Dock and Command-Tab), NO the accessory policy (menu
/// bar only).
+ (void)setShowsDockIcon:(BOOL)showsDockIcon;
+ (void)activateApp;
/// Asks the system to reopen this app, which makes UIKit create a window when it has none.
+ (void)reopenApp;
+ (void)terminateApp;

/// Shows the first-close alert as a modal panel: two buttons (keep, quit) and a checkbox for the
/// Dock icon. `hideDockIcon` is set to the checkbox's state when the result is KeepInMenuBar.
+ (ICMacFirstCloseResult)runFirstClosePromptWithMessage:(NSString*)message
                                        informativeText:(NSString*)informativeText
                                        keepButtonTitle:(NSString*)keepButtonTitle
                                        quitButtonTitle:(NSString*)quitButtonTitle
                                      hideDockIconTitle:(NSString*)hideDockIconTitle
                                    hideDockIconDefault:(BOOL)hideDockIconDefault
                                           hideDockIcon:(nullable BOOL*)hideDockIcon;
@end

NS_ASSUME_NONNULL_END

#endif
