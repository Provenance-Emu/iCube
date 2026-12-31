// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@class AVAudioUnit, AVAudioEngine;

NS_ASSUME_NONNULL_BEGIN

/// Live backend state and the AVAudioEngine chain, including saved edits between games.
@interface AudioFXBridge : NSObject

/// YES while the AVAudioEngine backend is the running sound stream.
+ (BOOL)isEngineActive;
/// YES while the CoreAudio backend is the running sound stream.
+ (BOOL)isCoreAudioActive;
/// "stereo", "spatial" or "discrete" for the graph the running backend built; "" when no stream.
+ (NSString*)outputModeName;
/// "HDMI:Living Room TV, BluetoothA2DP:AirPods Pro" from the session's current route.
+ (NSString*)routeDescription;
+ (NSInteger)routeMaxOutputChannels;
+ (BOOL)routeIsHeadphones;

// AVAudioEngine plug-in chain.
+ (NSString*)savedChain;
+ (BOOL)storeChain:(NSString*)chain;
+ (NSArray<NSDictionary*>*)currentEffects;    /// { name, bypass, index }
+ (NSArray<NSDictionary*>*)availableEffects;  /// { name, identifier, component, ... }
+ (nullable AVAudioEngine*)effectEngine;
+ (BOOL)attachEffect:(AVAudioUnit*)unit
            toEngine:(AVAudioEngine*)engine NS_SWIFT_NAME(attachEffect(_:to:));
+ (void)removeEffectAt:(NSUInteger)index;
+ (void)moveEffectFrom:(NSUInteger)from to:(NSUInteger)to;
+ (void)setEffectAt:(NSUInteger)index bypassed:(BOOL)bypassed;
/// Persists the chain including each unit's parameters; call when a plug-in's view is dismissed.
+ (void)saveEffectChain;
/// The instance in the running graph. Editing a new instance would leave playback unchanged.
+ (nullable AVAudioUnit*)liveEffectAt:(NSUInteger)index NS_SWIFT_NAME(liveEffect(at:));

// Microphone (iOS only; tvOS reports unsupported).
+ (BOOL)microphoneSupported;
/// 0 undetermined, 1 denied, 2 granted.
+ (NSInteger)microphonePermission;
+ (void)requestMicrophonePermission:(void (^)(BOOL granted))completion;

@end

NS_ASSUME_NONNULL_END
