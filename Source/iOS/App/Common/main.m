// Copyright 2023 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import <UIKit/UIKit.h>

#import "JitManager+PTrace.h"
#import "Swift.h"

int main(int argc, char* argv[])
{
  // First, and in the ptrace child too: a write to a closed socket must return EPIPE, not end the
  // process (ICUBE-19G, ICUBE-17N). See DOLBrokenPipeSignal.
  [DOLBrokenPipeSignal ignore];

  NSString* appDelegateClassName;
  @autoreleasepool
  {
    // Setup code that might create autoreleased objects goes here.
    appDelegateClassName = NSStringFromClass([AppDelegate class]);

    // If this is a child process spawned by us, run ptrace now.
    if (argc >= 2 && strncmp(argv[1], DOLJitPTraceChildProcessArgument,
                             strlen(DOLJitPTraceChildProcessArgument)) == 0)
    {
      [[JitManager shared] runPTraceStartupTasks];

      return 0;
    }
  }

  return UIApplicationMain(argc, argv, nil, appDelegateClassName);
}
