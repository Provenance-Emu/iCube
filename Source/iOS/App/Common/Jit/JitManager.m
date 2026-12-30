// Copyright 2022 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import "JitManager.h"

#import "JitManager+Debugger.h"

// Sticky "the TXM handshake did not come back last time" flag. The brk is only safe when the
// attached debugger is a broker that answers it; any other attached debugger turns it into an
// uncatchable EXC_BREAKPOINT, which the in-process SIGTRAP net cannot help with because the
// debugger owns the exception. Without this, such a device would crash on every single boot.
static NSString* const kTXMHandshakeInFlightKey = @"ICubeTXMHandshakeInFlight";

typedef NS_ENUM(NSInteger, DOLJitType) {
  DOLJitTypeDebugger,
  DOLJitTypeUnrestricted
};

@interface JitManager ()

@property(readwrite, assign) bool acquiredJit;
@property(readwrite, assign) bool deviceHasTxm;
@property(readwrite, assign) bool jitSupported;
@property(readwrite, assign) bool debuggerAttached;
@property(readwrite, assign) bool txmAuthorized;

@end

@implementation JitManager
{
  DOLJitType _jitType;
}

+ (JitManager*)shared
{
  static JitManager* sharedInstance = nil;
  static dispatch_once_t onceToken;

  dispatch_once(&onceToken, ^{
    sharedInstance = [[self alloc] init];
  });

  return sharedInstance;
}

- (id)init
{
  if (self = [super init])
  {
#if TARGET_OS_SIMULATOR || TARGET_OS_MACCATALYST
    _jitType = DOLJitTypeUnrestricted;
#else
    _jitType = DOLJitTypeDebugger;
#endif

    self.acquiredJit = false;

#if TARGET_OS_MACCATALYST
    // macOS needs no debugger: a process may make its own executable memory, and under the
    // hardened runtime (every App Store / TestFlight Mac build) the code-signing entitlements
    // decide. No TXM on a Mac, so an acquired JIT boots on the dual-mapped LuckNoTXM path on
    // macOS 26 and the mprotect path before it.
    NSString* macReason = nil;
    self.jitSupported = [self checkIfMacProcessCanJit:&macReason];
    self.acquisitionError = macReason;
    self.deviceHasTxm = false;
#else

    // JIT is supported iff the process is debuggable (carries get-task-allow): that
    // is the universal precondition for enabling JIT on iOS. Determined at runtime
    // so it adapts to how the binary is actually run —
    // sideload / jailbreak / TrollStore / dev builds are debuggable (flag present
    // → true), normal App Store / TestFlight installs are jitless (flag stripped).
    //
    // Every configuration, the App Store one included: the same IPA can be re-signed with
    // get-task-allow (sideload, LiveContainer, Xcode) and must get JIT then. A store install has no
    // get-task-allow, so this is false there and every JIT surface (boot prompt, Debug leaf,
    // StikDebug) stays hidden.
    self.jitSupported = [self checkIfProcessIsJitCapable];

    if (@available(iOS 26, tvOS 26, *))
    {
      self.deviceHasTxm = [self checkIfDeviceUsesTXM];
    }
    else
    {
      // This is technically untrue on some devices, but it only matters on iOS 26 or above.
      self.deviceHasTxm = false;
    }
#endif
  }

  return self;
}

- (void)recheckIfJitIsAcquired
{
  // Without get-task-allow (an unmodified App Store / TestFlight install) JIT can never be
  // acquired, even with a debugger attached: Xcode sets CS_DEBUGGED on any attached process,
  // which would otherwise flip acquiredJit true and drive the boot path into the JIT/LuckTXM
  // handshake. Hard-stop here keeps such installs jitless and crash-free.
  if (!self.jitSupported)
  {
    self.acquiredJit = false;
    return;
  }

  // Live P_TRACED read: StikDebug may attach AFTER launch (URL hand-off), and it
  // detaches again once the TXM handshake is answered.
  self.debuggerAttached = [self checkIfDebuggerAttachedNow];

  if (_jitType == DOLJitTypeDebugger)
  {
    self.acquiredJit = [self checkIfProcessIsDebugged];

    if (self.deviceHasTxm && self.acquiredJit && !self.txmAuthorized)
    {
      if ([self checkIfRunningUnderXcode])
      {
        // Xcode's LLDB answers the handshake when the repo's .lldbinit (the
        // dolphin_jit_lldb.py bless hook) is the scheme's LLDB Init File; without
        // it LLDB simply stops at the brk and the developer sees EXC_BREAKPOINT.
        self.acquisitionError = @"Running under Xcode on an iOS 26 TXM device. The JIT region is "
                                @"authorized by the LLDB bless hook (dolphin_jit_lldb.py via the "
                                @"scheme's LLDB Init File) when a game boots.";
      }
      else
      {
        self.acquisitionError =
            self.debuggerAttached ?
                @"A debugger is attached. On iOS 26 TXM devices the JIT region is authorized by "
                @"the attached broker (StikDebug's script or an lldb running dolphin_jit_lldb.py) "
                @"when a game boots; other debuggers fall back to Cached Interpreter." :
                @"JIT was acquired but no debugger is attached now. On iOS 26 TXM devices, launch "
                @"iCube through StikDebug (Enable JIT via StikDebug) or attach lldb with "
                @"dolphin_jit_lldb.py so the JIT region can be authorized; otherwise games use the "
                @"Cached Interpreter.";
      }
    }
  }
  else if (_jitType == DOLJitTypeUnrestricted)
  {
    self.acquiredJit = true;
  }
}

- (bool)jitReady
{
  return self.jitSupported && self.acquiredJit && (!self.deviceHasTxm || self.txmAuthorized);
}

- (bool)shouldAttemptTXMHandshake
{
  if (!self.deviceHasTxm || !self.acquiredJit)
  {
    return false;
  }

  // Test/debug override. "1" forces the handshake even without a live debugger
  // (the SIGTRAP net in AllocateExecutableMemoryRegion_LuckTXM then turns an
  // unanswered brk into a clean interpreter fallback); "0" disables it outright.
  NSString* override = [[NSProcessInfo processInfo] environment][@"DOL_JIT_TXM"];
  if ([override isEqualToString:@"1"])
  {
    return true;
  }
  if ([override isEqualToString:@"0"])
  {
    return false;
  }

  // A previous launch issued the handshake and never got to clear the cookie, i.e. the brk
  // killed us. Whatever is attached is not a broker, so do not try again; the user gets the
  // Cached Interpreter, and "Retry JIT Authorization" re-arms it explicitly.
  if (self.txmHandshakeBlocked)
  {
    self.acquisitionError =
        @"A previous attempt to authorize the JIT region did not complete, so "
         "JIT is off for safety. Use \"Retry JIT Authorization\" in Debug settings.";
    return false;
  }

  // Auto-detect: a broker can only answer the brk if a debugger is attached right
  // now. CS_DEBUGGED alone is not enough — old-style JIT enablers set it and detach
  // immediately. Xcode counts: its LLDB answers the brk through the bless hook in
  // dolphin_jit_lldb.py (the repo .lldbinit), and without that hook it just stops
  // at the brk (EXC_BREAKPOINT in the debugger, no crash), which is a developer's
  // problem to notice, not a user's.
  return [self checkIfDebuggerAttachedNow];
}

- (bool)txmHandshakeBlocked
{
  return [[NSUserDefaults standardUserDefaults] boolForKey:kTXMHandshakeInFlightKey];
}

- (void)beginTXMHandshake
{
  NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
  [defaults setBool:YES forKey:kTXMHandshakeInFlightKey];
  [defaults synchronize];  // must reach disk before the brk, which may never return
}

- (void)clearTXMHandshakeCookie
{
  NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
  [defaults removeObjectForKey:kTXMHandshakeInFlightKey];
  [defaults synchronize];
}

- (void)noteTXMHandshakeResult:(bool)authorized
{
  // We came back from the brk at all, so it was not fatal: retire the cookie either way.
  [self clearTXMHandshakeCookie];
  self.txmAuthorized = authorized;
  if (authorized)
  {
    self.acquisitionError = nil;
  }
}

@end
