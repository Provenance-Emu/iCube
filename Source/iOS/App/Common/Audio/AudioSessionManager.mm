// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import "AudioSessionManager.h"

#import <AVFoundation/AVFoundation.h>

#ifndef IPHONEOS
#define IPHONEOS 1
#endif
#include "AudioCommon/IOSAudioSession.h"
#import "Core/Config/iOSSettings.h"

#import "ICubeLog.h"
#import "Swift.h"

/// 10.7 ms at 48 kHz: half the callbacks of the old 5 ms request for a difference the game's own
/// 80 ms mixer buffer makes inaudible.
static const NSTimeInterval kPreferredIOBufferDuration = 512.0 / 48000.0;
static const double kPreferredSampleRate = 48000.0;

@implementation AudioSessionManager
{
  id _routeChangeObserver;
  BOOL _hookRegistered;
  BOOL _microphoneActive;
}

/// "HDMI:Living Room TV, BluetoothA2DP:AirPods Pro" — the output ports the session is actually
/// using. Logged at activation and on every route change so an "I hear it on the TV, not the
/// AirPods" report can be read straight from the console.
+ (NSString*)describeRoute:(AVAudioSessionRouteDescription*)route
{
  NSMutableArray<NSString*>* parts = [NSMutableArray array];
  for (AVAudioSessionPortDescription* out in route.outputs)
  {
    [parts addObject:[NSString stringWithFormat:@"%@:%@", out.portType, out.portName]];
  }
  return parts.count > 0 ? [parts componentsJoinedByString:@", "] : @"(none)";
}

- (void)observeRouteChangesOnce
{
  if (_routeChangeObserver != nil)
  {
    return;
  }
  _routeChangeObserver = [[NSNotificationCenter defaultCenter]
      addObserverForName:AVAudioSessionRouteChangeNotification
                  object:[AVAudioSession sharedInstance]
                   queue:[NSOperationQueue mainQueue]
              usingBlock:^(NSNotification* note) {
                NSNumber* reason = note.userInfo[AVAudioSessionRouteChangeReasonKey];
                DOLDebugLog(@"[Audio] route changed (reason %@) -> %@", reason,
                            [AudioSessionManager
                                describeRoute:[AVAudioSession sharedInstance].currentRoute]);
              }];
}

- (void)registerMicrophoneHookOnce
{
  if (_hookRegistered)
  {
    return;
  }
  _hookRegistered = YES;
  __weak AudioSessionManager* weakSelf = self;
  AudioCommon::IOSAudioSession::SetMicrophoneSessionHook([weakSelf](bool active) {
    AudioSessionManager* strongSelf = weakSelf;
    if (!strongSelf)
    {
      return;
    }
    strongSelf->_microphoneActive = active ? YES : NO;
    DOLDebugLog(@"[Audio] microphone %@", active ? @"opened" : @"closed");
    [strongSelf setSessionCategory];
  });
}

+ (AudioSessionManager*)shared
{
  static AudioSessionManager* sharedInstance = nil;
  static dispatch_once_t onceToken;

  dispatch_once(&onceToken, ^{
    sharedInstance = [[self alloc] init];
  });

  return sharedInstance;
}

- (BOOL)microphoneActive
{
  return _microphoneActive;
}

/// Serial: activation is a blocking IPC to the audio server, so the main thread never waits on it.
+ (dispatch_queue_t)sessionQueue
{
  static dispatch_queue_t queue;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    queue = dispatch_queue_create("org.dolphin-emu.ios.audio-session", DISPATCH_QUEUE_SERIAL);
  });
  return queue;
}

- (void)setSessionCategory
{
  [self registerMicrophoneHookOnce];
  // Every caller is on the main thread (launch, the mute-switch setting, and the core's microphone
  // hook, which IOSAudioSession already posts to main asynchronously), and none waits on the
  // result.
  dispatch_async([AudioSessionManager sessionQueue], ^{
    [self applySessionCategory];
  });
}

- (BOOL)configureCategoryForSession:(AVAudioSession*)session
{
  AVAudioSessionCategory category = AVAudioSessionCategoryPlayback;
  AVAudioSessionMode mode = AVAudioSessionModeMoviePlayback;
  AVAudioSessionCategoryOptions options = 0;
#if !TARGET_OS_TV
  if (_microphoneActive)
  {
    // Keep Bluetooth output on A2DP while recording through the built-in microphone.
    category = AVAudioSessionCategoryPlayAndRecord;
    mode = AVAudioSessionModeDefault;
    options = AVAudioSessionCategoryOptionAllowBluetoothA2DP |
              AVAudioSessionCategoryOptionDefaultToSpeaker |
              AVAudioSessionCategoryOptionAllowAirPlay;
  }
  else if (Config::Get(Config::MAIN_MUTE_SWITCH_MODE) == AudioMuteSwitchModeObey)
  {
    // MoviePlayback is valid only with Playback. SoloAmbient rejects it with OSStatus -50.
    category = AVAudioSessionCategorySoloAmbient;
    mode = AVAudioSessionModeDefault;
  }
#endif

  NSError* error = nil;
  if (![session setCategory:category mode:mode options:options error:&error])
  {
    NSLog(@"[Audio] setCategory(%@, %@) failed: %@", category, mode, error);
    return NO;
  }
  return YES;
}

- (void)applySessionCategory
{
  AVAudioSession* session = [AVAudioSession sharedInstance];
  [self configureCategoryForSession:session];
  [session setPreferredSampleRate:kPreferredSampleRate error:nil];
  [session setPreferredIOBufferDuration:kPreferredIOBufferDuration error:nil];
  NSError* activateError = nil;
  if (![session setActive:YES error:&activateError])
  {
    NSLog(@"[Audio] setActive failed: %@", activateError);
  }
  DOLDebugLog(@"[Audio] session category=%@ mode=%@ options=0x%lx mic=%d route=%@",
              session.category, session.mode, (unsigned long)session.categoryOptions,
              (int)_microphoneActive, [AudioSessionManager describeRoute:session.currentRoute]);
  [self observeRouteChangesOnce];
}

@end
