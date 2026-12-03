// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import <Foundation/Foundation.h>
#if TARGET_OS_MACCATALYST
#import <GameController/GCController.h>
#import <GameController/GCDeviceHaptics.h>
#import <GameController/GCDualSenseGamepad.h>
#import <GameController/GCDualShockGamepad.h>
#import <GameController/GCExtendedGamepad.h>
#import <GameController/GCKeyboard.h>
#import <GameController/GCMicroGamepad.h>
#import <GameController/GCXboxGamepad.h>
#else
#import <GameController/GameController.h>
#endif

NS_ASSUME_NONNULL_BEGIN

extern NSString* const TVControllerDevicesChangedNotification;

/// Which Wii Remote extension a `wiimoteExtensionControl*` call reaches.
/// Raw values match `WiimoteEmu::ExtensionNumber`
/// (`Core/HW/WiimoteEmu/ExtensionPort.h`), the same convention
/// `selectedWiimoteAttachmentForIndex:` returns.
typedef NS_ENUM(NSInteger, DOLWiimoteExtensionKind) {
  DOLWiimoteExtensionKindNunchuk = 1,
  DOLWiimoteExtensionKindClassic = 2,
} NS_SWIFT_NAME(WiimoteExtensionKind);

/// What a profile key's value is (`DOLProfileKey.kind`).
typedef NS_ENUM(NSInteger, DOLProfileKeyKind) {
  /// `Device = MFi/0/…`.
  DOLProfileKeyKindDevice = 0,
  /// A control's binding: an expression.
  DOLProfileKeyKindControl,
  /// A number (or an expression that yields one).
  DOLProfileKeyKindNumber,
  /// `True` / `False` (or an expression).
  DOLProfileKeyKindToggle,
  /// One of `choices` (the Wii Remote's `Extension`).
  DOLProfileKeyKindChoice,
  /// An output's binding (`Rumble/Motor`): an expression over the device's outputs, not its inputs.
  DOLProfileKeyKindOutput,
} NS_SWIFT_NAME(ProfileKeyKind);

/// One key a port's controller reads from a profile's `[Profile]` section.
NS_SWIFT_NAME(ProfileKeyInfo)
@interface DOLProfileKey : NSObject
@property(nonatomic, readonly, copy) NSString* name;
@property(nonatomic, readonly) DOLProfileKeyKind kind;
/// The names a choice accepts; empty for the other kinds.
@property(nonatomic, readonly, copy) NSArray<NSString*>* choices;
@end

@interface TVControllerMappingBridge : NSObject

+ (NSString*)qualifiedNameForController:(GCController*)controller
    NS_SWIFT_NAME(qualifiedName(for:));
+ (NSString*)defaultDeviceForGCPort:(NSInteger)portOneBased
    NS_SWIFT_NAME(defaultDevice(forGCPort:));
+ (void)clearDefaultDeviceForGCPort:(NSInteger)portOneBased
    NS_SWIFT_NAME(clearDefaultDevice(forGCPort:));

/// True when the GC pad slot's emulated controller has at least one non-empty
/// control expression bound — i.e. it has a real mapping, not just an
/// activated-but-unconfigured default. A device that disconnects keeps its
/// binding and these expressions, so this stays true across a reconnect. It says nothing about
/// whether the mapping works on the device now bound; `padMappingBindsDevice:`
/// answers that.
+ (BOOL)padHasAnyBinding:(NSInteger)portOneBased NS_SWIFT_NAME(padHasAnyBinding(forGCPort:));

/// Wiimote counterpart of `padHasAnyBinding:`.
+ (BOOL)wiimoteHasAnyBinding:(NSInteger)indexOneBased
    NS_SWIFT_NAME(wiimoteHasAnyBinding(forWiimote:));

/// True when at least one control of the GC pad slot's mapping resolves to an
/// input or output of the slot's current default device. A mapping loaded for
/// another kind of device has expressions but binds nothing: the Touchscreen
/// profile's `Button 0` / `Axis 11` do not exist on a physical pad, whose
/// inputs are `Button A`, `Left Stick X-` and so on. Call it after
/// `setDefaultDevice:forGCPort:`, which re-resolves the references.
/// `ControllerAssignmentService.assign` uses it to decide whether binding a
/// device keeps the existing mapping or loads the device-default profile.
+ (BOOL)padMappingBindsDevice:(NSInteger)portOneBased
    NS_SWIFT_NAME(padMappingBindsDevice(forGCPort:));

/// Wiimote counterpart of `padMappingBindsDevice:`.
+ (BOOL)wiimoteMappingBindsDevice:(NSInteger)indexOneBased
    NS_SWIFT_NAME(wiimoteMappingBindsDevice(forWiimote:));

/// True when the Wii Remote slot's default device is an on-screen `iOS/<id>/Touchscreen`.
+ (BOOL)wiimoteUsesTouchscreen:(NSInteger)indexOneBased
    NS_SWIFT_NAME(wiimoteUsesTouchscreen(forWiimote:));

/// True when the Wii Remote's four IR direction controls (`IR/Up`, `Down`, `Left`, `Right`) all
/// have an expression and, when the slot's device is currently enumerated, each binds an input on
/// it. A profile without `IR/` keys leaves them empty; the core's defaults (`Cursor Y-`, ...) name
/// no input on iOS.
+ (BOOL)wiimoteHasIRPointerBinding:(NSInteger)indexOneBased
    NS_SWIFT_NAME(wiimoteHasIRPointerBinding(forWiimote:));

/// Puts a touchscreen Wii Remote slot's pointer back into the shape the app drives: the core's
/// motion pointer (`IMUIR/Enabled`) off, since the app writes IR itself, and, when
/// `wiimoteHasIRPointerBinding:` fails, the IR block of the bundled Touchscreen profile
/// (`IR/Up..Right = Axis 112..115`, `IR/Auto-Hide = False`) re-applied without touching any other
/// binding. Saves when it changed anything and returns whether it did; a no-op for a slot not
/// bound to the Touchscreen.
/// `loadProfile:forWiimote:restoreDevice:` and the coordinator's touchscreen binding already
/// apply it; call it after any other write that can replace a touchscreen slot's mapping.
+ (BOOL)enforceTouchscreenPointerForWiimote:(NSInteger)indexOneBased
    NS_SWIFT_NAME(enforceTouchscreenPointer(forWiimote:));

/// The Siri Remote pointer (tvOS): Wii Remote `indexOneBased`'s `IR/Up, Down, Left, Right` become
/// `` `iOS/4/Touchscreen:Axis 112` `` … `115`, fully qualified so they read the idle touchscreen
/// device's IR axes (which the app writes from the remote's motion) whatever the slot's own device
/// is. Persisted on purpose (bindings are INI expressions; there is no per-run layer): the app
/// removes it with `unbindRemotePointerForWiimote:`. Leaves alone IR rows that already bind an
/// input of their own (the user's pointer on a stick; the tvOS touchscreen's `Axis 112`, which
/// reads the same axes). Saves only when it changed something, and returns whether it did.
+ (BOOL)bindRemotePointerForWiimote:(NSInteger)indexOneBased
    NS_SWIFT_NAME(bindRemotePointer(forWiimote:));

/// Clears the four IR directions, but only when they are exactly the expressions
/// `bindRemotePointerForWiimote:` writes: a user's own IR binding is never touched. Saves only when
/// it changed something, and returns whether it did.
+ (BOOL)unbindRemotePointerForWiimote:(NSInteger)indexOneBased
    NS_SWIFT_NAME(unbindRemotePointer(forWiimote:));

/// True when the Wii Remote's IR directions are exactly the remote pointer's expressions.
+ (BOOL)wiimoteHasRemotePointerBinding:(NSInteger)indexOneBased
    NS_SWIFT_NAME(wiimoteHasRemotePointerBinding(forWiimote:));

/// Assign the iOS Touchscreen virtual device as the default device for a GC port. The Touchscreen
/// profile is loaded when the port changes device or has no mapping; the port's device is the
/// Touchscreen afterwards whatever that profile's `Device =` line names.
+ (void)assignTouchscreenToGCPort:(NSInteger)portOneBased
    NS_SWIFT_NAME(assignTouchscreen(toGCPort:));

/// Fill missing arcade bindings on existing touchscreen slots after boot assignments settle.
+ (void)repairSavedTouchscreenTriforceBindings;

/// Writes the live GameCube pad / Wii Remote mappings to GCPadNew.ini / WiimoteNew.ini.
+ (void)saveGCPadConfig;
+ (void)saveWiimoteConfig;

/// Enumerate all input devices' qualified names that are valid for mapping (iOS, MFi, DSU)
+ (NSArray<NSString*>*)allQualifiedDevices;

/// Get/set default device for GC Pad (1-based port)
+ (void)setDefaultDevice:(NSString*)qualified forGCPort:(NSInteger)portOneBased;

/// Get/set default device for Wiimote (1-based index)
+ (NSString*)defaultDeviceForWiimote:(NSInteger)indexOneBased
    NS_SWIFT_NAME(defaultDevice(forWiimote:));
+ (void)setDefaultDevice:(NSString*)qualified
              forWiimote:(NSInteger)indexOneBased NS_SWIFT_NAME(setDefaultDevice(_:forWiimote:));

/// Input display: names and states for a qualified device
+ (NSArray<NSString*>*)inputsForQualifiedDevice:(NSString*)qualified;
+ (NSArray<NSNumber*>*)inputStatesForQualifiedDevice:(NSString*)qualified;

/// Wiimote attachments (extension) API for a Wiimote index (1-based)
+ (NSArray<NSString*>*)wiimoteAttachmentDisplayNamesForIndex:(NSInteger)indexOneBased;
+ (NSInteger)selectedWiimoteAttachmentForIndex:(NSInteger)indexOneBased;
+ (void)setSelectedWiimoteAttachment:(NSInteger)attachmentIndex forWiimote:(NSInteger)indexOneBased;

/// Profiles (enumeration and loading). The lists name the profiles that can work on the slot's
/// current device: never the bundled `Wii Remote with MotionPlus Pointing` / `SDL Gamepad` (no
/// Bluetooth or SDL backend on iOS/tvOS), and on a slot bound to the Touchscreen only
/// `Touchscreen` plus profiles whose `Device =` line is an `iOS/<id>/Touchscreen`. Loading still
/// accepts any name.
+ (NSArray<NSString*>*)profilesForGCPort:(NSInteger)portOneBased;
+ (NSArray<NSString*>*)profilesForWiimote:(NSInteger)indexOneBased;
/// Every profile name on disk for the slot's controller type (user and bundled), unfiltered: what
/// a save could collide with.
+ (NSArray<NSString*>*)allProfilesForGCPort:(NSInteger)portOneBased
    NS_SWIFT_NAME(allProfiles(forGCPort:));
+ (NSArray<NSString*>*)allProfilesForWiimote:(NSInteger)indexOneBased
    NS_SWIFT_NAME(allProfiles(forWiimote:));
/// Loads the profile into the slot. With `restore`, the slot keeps its device, and a profile that
/// binds the Main Stick to the left stick is adapted to a pad that has only a D-pad
/// (`mainStickFromDPadFallbackForProfile:inputNames:`).
+ (BOOL)loadProfile:(NSString*)name forGCPort:(NSInteger)portOneBased restoreDevice:(BOOL)restore;
/// The profile keys rewritten when a GameCube profile is loaded for a device with these inputs, or
/// none: on a pad with a D-pad and no left stick, a Main Stick bound to `L Stick` moves to the
/// D-pad, and a `D-Pad/` key bound to that same D-pad input is cleared. `entries` is key -> value.
+ (NSDictionary<NSString*, NSString*>*)
    mainStickFromDPadFallbackForProfile:(NSDictionary<NSString*, NSString*>*)entries
                             inputNames:(NSArray<NSString*>*)inputNames
    NS_SWIFT_NAME(mainStickFromDPadFallback(forProfile:inputNames:));
+ (BOOL)loadProfile:(NSString*)name forWiimote:(NSInteger)indexOneBased restoreDevice:(BOOL)restore;

/// Profiles (saving). Writes the live pad/Wiimote config to
/// `<user profile dir>/<name>.ini` — always the user directory, never the sys
/// directory, so the bundled profiles are never overwritten in place. Returns
/// NO when the controller does not exist or the file could not be written.
+ (BOOL)saveProfile:(NSString*)name forGCPort:(NSInteger)portOneBased;
+ (BOOL)saveProfile:(NSString*)name forWiimote:(NSInteger)indexOneBased;

/// Profiles (deleting). The names in the user profile directory only (what Save Profile As…
/// wrote), unfiltered: the profiles `deleteProfile:` can remove.
+ (NSArray<NSString*>*)userProfilesForGCPort:(NSInteger)portOneBased
    NS_SWIFT_NAME(userProfiles(forGCPort:));
+ (NSArray<NSString*>*)userProfilesForWiimote:(NSInteger)indexOneBased
    NS_SWIFT_NAME(userProfiles(forWiimote:));
/// Deletes `<user profile dir>/<name>.ini`. Never touches the sys directory, so a bundled profile
/// is never deleted (one the user's file shadowed is listed again). NO when there is no such user
/// profile or it could not be deleted. The live mapping is not changed.
+ (BOOL)deleteProfile:(NSString*)name
            forGCPort:(NSInteger)portOneBased NS_SWIFT_NAME(deleteProfile(_:forGCPort:));
+ (BOOL)deleteProfile:(NSString*)name
           forWiimote:(NSInteger)indexOneBased NS_SWIFT_NAME(deleteProfile(_:forWiimote:));

/// Profile text (the profile text editor). The slot's LIVE mapping as the text of a profile file:
/// a `[Profile]` header and the `Key = Value` lines `saveProfile:` would write. Empty when the
/// slot has no controller.
+ (NSString*)profileTextForGCPort:(NSInteger)portOneBased NS_SWIFT_NAME(profileText(forGCPort:));
+ (NSString*)profileTextForWiimote:(NSInteger)indexOneBased NS_SWIFT_NAME(profileText(forWiimote:));
/// Every key the slot's controller reads, in the controller's own order: `Device`, then per group
/// its settings, its controls and each control's `/Range`, and for a Wii Remote `Extension` and
/// every extension's groups. A key missing from a profile takes its default; a key not in this
/// list is ignored by the core.
+ (NSArray<DOLProfileKey*>*)profileKeysForGCPort:(NSInteger)portOneBased
    NS_SWIFT_NAME(profileKeys(forGCPort:));
+ (NSArray<DOLProfileKey*>*)profileKeysForWiimote:(NSInteger)indexOneBased
    NS_SWIFT_NAME(profileKeys(forWiimote:));
/// Loads `text` (a profile file's content) into the slot's live mapping and saves it, exactly as
/// `loadProfile:` does with a file. With `restore`, the slot keeps its device whatever the text's
/// `Device =` line names. NO when the slot has no controller or the text could not be read.
+ (BOOL)applyProfileText:(NSString*)text
               forGCPort:(NSInteger)portOneBased
           restoreDevice:(BOOL)restore NS_SWIFT_NAME(applyProfileText(_:forGCPort:restoreDevice:));
+ (BOOL)applyProfileText:(NSString*)text
              forWiimote:(NSInteger)indexOneBased
           restoreDevice:(BOOL)restore NS_SWIFT_NAME(applyProfileText(_:forWiimote:restoreDevice:));

/// Mapping stash: the mapping a controller had on a slot, kept while the slot goes to another
/// device (the Touchscreen when a pad disconnects, another pad, No Device), so the controller gets
/// it back when it is assigned again. One profile-shaped file per controller type and device,
/// `<User>/Config/MappingStash/<GCPad|Wiimote>/<qualifier>.ini` with every character but letters,
/// digits, space, `-` and `_` written as `_`. Beside `Config/Profiles`, not inside it: no profile
/// list or profile hotkey may offer a stash.
/// Saves the slot's live mapping as `qualifier`'s stash, its `Device =` line set to `qualifier`.
+ (BOOL)stashMappingForGCPort:(NSInteger)portOneBased
                    qualifier:(NSString*)qualifier
    NS_SWIFT_NAME(stashMapping(forGCPort:qualifier:));
+ (BOOL)stashMappingForWiimote:(NSInteger)indexOneBased
                     qualifier:(NSString*)qualifier
    NS_SWIFT_NAME(stashMapping(forWiimote:qualifier:));
/// Loads `qualifier`'s stash into the slot, keeping the slot's bound device, saves, and deletes
/// the stash. NO, changing nothing, when there is none.
+ (BOOL)restoreStashedMappingForGCPort:(NSInteger)portOneBased
                             qualifier:(NSString*)qualifier
    NS_SWIFT_NAME(restoreStashedMapping(forGCPort:qualifier:));
+ (BOOL)restoreStashedMappingForWiimote:(NSInteger)indexOneBased
                              qualifier:(NSString*)qualifier
    NS_SWIFT_NAME(restoreStashedMapping(forWiimote:qualifier:));

/// Device hotplug notifications
+ (void)beginPostingDevicesChangedNotifications;
+ (void)endPostingDevicesChangedNotifications;
+ (void)refreshDevices;

/// Control group editing (Pad)
+ (NSArray<NSString*>*)padControlNamesForGroup:(NSInteger)portOneBased
                                         group:(NSInteger)groupId
    NS_SWIFT_NAME(padControlNames(forGroup:group:));
+ (NSArray<NSString*>*)padControlExpressionsForGroup:(NSInteger)portOneBased
                                               group:(NSInteger)groupId
    NS_SWIFT_NAME(padControlExpressions(forGroup:group:));
+ (void)setPadControlExpressionForPort:(NSInteger)portOneBased
                                 group:(NSInteger)groupId
                                 index:(NSInteger)controlIndex
                            expression:(NSString*)expression;

/// Control group editing (Wiimote)
+ (NSArray<NSString*>*)wiimoteControlNamesForGroup:(NSInteger)indexOneBased
                                             group:(NSInteger)groupId
    NS_SWIFT_NAME(wiimoteControlNames(forGroup:group:));
+ (NSArray<NSString*>*)wiimoteControlExpressionsForGroup:(NSInteger)indexOneBased
                                                   group:(NSInteger)groupId
    NS_SWIFT_NAME(wiimoteControlExpressions(forGroup:group:));
+ (void)setWiimoteControlExpressionForIndex:(NSInteger)indexOneBased
                                      group:(NSInteger)groupId
                                      index:(NSInteger)controlIndex
                                 expression:(NSString*)expression
    NS_SWIFT_NAME(setWiimoteControlExpressionFor(_:group:index:expression:));

/// Control group editing (Wiimote extension: Nunchuk / Classic Controller).
/// `groupId` is `WiimoteEmu::NunchukGroup` (`Nunchuk.h`) or
/// `WiimoteEmu::ClassicGroup` (`Classic.h`) depending on `kind`, going through
/// `Wiimote::GetNunchukGroup` / `Wiimote::GetClassicGroup`
/// (`Core/HW/Wiimote.h`) rather than `Wiimote::GetWiimoteGroup` — the Wii
/// Remote's own groups don't reach the attached extension's controls.
+ (NSArray<NSString*>*)wiimoteExtensionControlNamesForIndex:(NSInteger)indexOneBased
                                                       kind:(DOLWiimoteExtensionKind)kind
                                                      group:(NSInteger)groupId
    NS_SWIFT_NAME(wiimoteExtensionControlNames(forIndex:kind:group:));
+ (NSArray<NSString*>*)wiimoteExtensionControlExpressionsForIndex:(NSInteger)indexOneBased
                                                             kind:(DOLWiimoteExtensionKind)kind
                                                            group:(NSInteger)groupId
    NS_SWIFT_NAME(wiimoteExtensionControlExpressions(forIndex:kind:group:));
+ (void)setWiimoteExtensionControlExpressionForIndex:(NSInteger)indexOneBased
                                                kind:(DOLWiimoteExtensionKind)kind
                                               group:(NSInteger)groupId
                                               index:(NSInteger)controlIndex
                                          expression:(NSString*)expression
    NS_SWIFT_NAME(setWiimoteExtensionControlExpressionFor(_:kind:group:index:expression:));

@end

NS_ASSUME_NONNULL_END
