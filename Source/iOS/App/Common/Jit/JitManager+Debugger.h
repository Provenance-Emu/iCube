// Copyright 2022 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import "JitManager.h"

NS_ASSUME_NONNULL_BEGIN

@interface JitManager (Debugger)

- (bool)checkIfProcessIsDebugged;
- (bool)checkIfProcessIsJitCapable;
- (bool)checkIfDebuggerAttachedNow;
- (bool)checkIfRunningUnderXcode;
- (bool)checkIfDeviceUsesTXM;
/// Mac Catalyst only: true when this process may run Dolphin's JIT. That is the case without
/// the hardened runtime, or with com.apple.security.cs.allow-unsigned-executable-memory, which
/// the dual-mapped (LuckNoTXM) JIT region needs. Sets *reason when it returns false.
- (bool)checkIfMacProcessCanJit:(NSString* _Nullable* _Nullable)reason;

@end

NS_ASSUME_NONNULL_END
