# Sentry triage ledger

What is already known about each Sentry issue in the `icube` project. The weekly triage routine
reads this file before it writes anything, so that a cause someone has verified is not guessed at
again and a known issue is not reported as a new finding every Monday.

Whoever handles a triage report updates this file in the same change as the fix (or the decision
not to fix). A row needs evidence: a commit, a symbolicated frame, or the build an event came from.
A hypothesis that nobody has checked does not belong here.

Last reviewed: 2026-12-06.

## Reading a build

An event's `release` is `<bundle id>@<version>+<dist>`. The `dist` says which build it is.

| `dist` | Build | Date |
|---|---|---|
| A 10-digit number (`1795417420`) | TestFlight / App Store. The number is the Unix time of the build. | `date -u -r <dist>` |
| A small number from `build.yml` (`549`) | Sideload build of `develop`; the number is the workflow run number. | `gh run list --workflow build.yml` |
| `13` | The public `release.yml` build of 2026-09-13. Older than every fix in this file and built without core debug info. It is still installed widely and is the build most repackagers ship. | 2026-09-13 |

Rules that follow from this:

- **An event proves a regression only if its build is at or after the "fixed in" build of the row.**
  For a `MetricKit crash` event the crashed build is the `crash.build` tag; `dist` there is the
  build that delivered the report a day later.
- **Bundle ids.** `com.joemattiello.iCube` is TestFlight, the App Store and the plain sideload
  IPA. `com.joemattiello.iCube-ts` is TrollStore. `com.joemattiello.iCube.<10 characters>` is the
  same IPA re-signed by AltStore or SideStore. Anything else (`com.kdt.livecontainer.*`,
  `com.sonicheroes.appletv`, `local.shirahane.*`, `dev.daveroberts.iCube` and so on) is somebody
  else's repackage or a container host: count its users in one line and do not rank a finding on it.
- **The name in `MetricKit crash: ... in <name>`** is the innermost frame in the app's own code
  (`MetricKitCrashReport.culprit`: a binary whose name starts with `iCube`, `PV` or `Skin`), else
  the innermost frame of any binary. So `in PVlibDolphin-ios` or `in SkinKit` is ours and gets a
  full look, and `in unknown` only means the frames could not be parsed. Set a crash aside as a
  container host's only when it is positively one: the `crash.binary` is a known host (`SideStore`,
  `LiveContainer`) or the `crash.build` is not an iCube build number (`3.8.11` is LiveContainer's
  version). Check `crash.build` on each event, not on the issue: one issue can hold both.

## Dispositions

`fixed`: a fix is merged; report again only from a build at or after "fixed in".
`expected`: the event is working as designed; one line with a count.
`not ours`: caused outside the app's code; one line with a count.
`tracked`: a real open problem with a GitHub issue; report a change in numbers, not the analysis.
`watching`: too little evidence to act on; report only when the listed condition is met.

### Fixed

| Issues | Cause, as verified | Fix | Fixed in |
|---|---|---|---|
| [ICUBE-15P](https://provenance-emu.sentry.io/issues/ICUBE-15P) `GameFileCacheManager rescanLocalAndFetchMetadata` | Jump to address 0 on the first HTTP request of a library rescan. Event `375b84173dfe4f2aa6ea30ffb67fa1f2` (sideload 1287, iOS 17.1; 15 events, 3 users, all iOS 17.1 in the first half hour): `GameFile::DownloadDefaultCover`, `HttpRequest::Impl::Fetch`, `curl_easy_perform`, `Curl_multi_handle` (multi.c:286, the wake-up pipe), then a frame with no image. The Apple 27 SDKs declare `pipe2()`, new in iOS 27; curl's `check_function_exists(pipe2)` only links against the SDK, so `Curl_pipe` called it. `nm -m -u` on every slice of the pinned core `dolphin-core-eda0a2cf4a` (the first pin built with Xcode 27) shows `weak external _pipe2 (from libSystem)`: null below iOS/tvOS 27. Any curl request crashes there, so other callers of `HttpRequest` may sit in other issues. | `HAVE_PIPE2` is forced off for Apple in `Externals/curl` and `Externals/libusb`, and `check_device_core.py` now rejects a core with any weak import but `__availability_version_check` ([#292](https://github.com/Provenance-Emu/iCube/pull/292)). | The first sideload build whose core is built from the merged sources; TestFlight builds after the merge. Earlier cores: sideload 1266 to the merge. |
| [ICUBE-19V](https://provenance-emu.sentry.io/issues/ICUBE-19V), 19T, 14R, 17V boot wait in `emulationLoopWithBootParameter` | `DOLHostQueueRunSync` (`Source/iOS/Library/HostQueue.mm`, part of the core) waited on a `Common::Event` in its own stack frame. `Event::Set()` sets the flag and only then locks the event's mutex and signals, so the waiter can return while the host queue is still inside `Set()`, which then writes into whatever the caller pushes next. `emulationLoop` calls it for the boot and goes straight on to the session wait. Event `a3a8cbaf77ff4bfb99ba2c265ab675d2` (TestFlight 1797789816, which has #339; 19T is its MetricKit copy): the fault is the read of `signal->ended` at `EmulationCoordinator.mm:2614`, `x24` (the `SessionSignal`) is `0x10132801e18` beside heap pointers `0x124944a50` to `0x132b7a8a0`, and the emu thread is at `Core.cpp:622`, just past its `Starting` notification. A macOS program with the same wait (2026-12-21) turned a stack slot holding `0x0000000132801e18` into `0x0000010132801e18`, the upper word plus 0x100, or lost the wakeup, within about 6,000 calls in 8 of 8 runs; with the event owned by both sides 300,000 calls were clean. 14R (`6927d2d1f2a142658ad149f3e23c89ee`, TestFlight 1797044878) faults at `0x10122315200` under `dispatch_semaphore_wait`, the same signature on the semaphore the wait used before #339, so #339 did not address it. 17V (`52f767afaedd410a8a9897cd89833be8`, sideload 1451) is the same call site with a fault address inside a mapped heap region: same cause not shown. Not run on a device. | The event is a `shared_ptr` held by the waiter and the block, in `DOLHostQueueRunSync` and in the Gecko code editor's parse alert (same pattern). `HostQueueRunSyncTests` makes 20,000 calls and checks the stack they leave. | The first sideload build whose core is built from the merged sources; TestFlight builds after the merge that do not ship an older pinned core (`Tools/core/core-pin.json` must name a core built after the merge). |
| ICUBE-NV `Painter.drawSingle` (MXCPUException) | SkinKit re-rendered the full skin on the main thread during touch changes and press animations. | SkinKit 0.9.0 caches the resting skin and repaints affected regions ([SkinKit #169](https://github.com/Provenance-Emu/SkinKit/pull/169), adopted in [iCube #148](https://github.com/Provenance-Emu/iCube/pull/148)). | sideload 631. For TestFlight, verify the build contains `dc1063726d` before treating recurrence as a regression. |
| ICUBE-Q4, Q5, Q0 | Launch watchdog kill (`0x8BADF00D`, scene-create). Symbolicated with `atos`: `PVWebServer.init(configuration:)` called `ProcessInfo.hostName` on the main thread, which can block on DNS for the whole launch allowance. It is **not** the background resume save of `c6ea204a59`. | PVWebServer 1.3.3 (PVWebServer PR 10), pinned by `6645414db8` | sideload 549, TestFlight 1795417420 |
| ICUBE-BF, 2Y, PT, B1, GV, N7, P1, CZ, D7, 9W, NH, MK, MP | The 2026-11-19 crash sweep: FIFO and shader asserts on guest data, shader and DSU races, Wii Remote null, Apple TV HD launch, Skylander "Clear All". | `471f5ae425` | sideload 539, TestFlight 1795149298 |
| ICUBE-AW | `Interpreter::unknown_instruction` trapped the app when a game ran an invalid opcode. It now raises a guest program exception. | `3f6040f888` | sideload 452, TestFlight 1793831631 |
| ICUBE-KJ, KK, HY, GY, J5 | `CKContainer` raised on a re-signed install whose iCloud entitlement is a wildcard. CloudKit is now probed before a container is built. | `080df117d4`, `cb7d1d0c12` (PR 73) | sideload 416, TestFlight 1793493165 |
| ICUBE-G, FJ | Crash while the process was exiting (`willTerminate` and the `SIGTERM` path): core teardown raced threads still using Config and logging. | `7c6663a6e0`, `9e56197285` | sideload 336, TestFlight 1792039866 |
| ICUBE-FS | `Config::Layer::Set` crash at launch: the audio effects migration ran before the Config layers existed. | `a39f62a8a8` | sideload 327, TestFlight 1791925912 |

A sideload "fixed in" is the first `build.yml` run on `develop` that contains the commit. A
TestFlight "fixed in" is the commit's Unix time: any TestFlight build numbered above it has the fix.

### Expected

| Issues | What it is |
|---|---|
| ICUBE-BM "Previous TXM JIT handshake never returned" | Sent on purpose by `SentryTelemetryService.reportStuckTXMHandshakeIfNeeded` when the previous launch died inside the TXM JIT handshake. Sideload only. |
| ICUBE-6S, events whose last breadcrumb is `[jit] TXM handshake begin` | The other half of ICUBE-BM: the handshake's `brk` with a debugger attached that is not a JIT broker. The process dies once, the cookie stops the next launch from trying again (`EmulationCoordinator.mm`, "Persist a crash cookie first"). Sideload only, `jit:pending`. Older ICUBE-6S events are a core assert dialog answered "No"; read the `dolphin.msgalert` breadcrumbs. |
| MXCPUException / MXDiskWriteException in interpreter, video, hashing or import frames | Normal load for an emulator with no JIT. See the routine's prompt. |

### Not ours

| Issues | Why |
|---|---|
| ICUBE-QJ | SideStore's own process crashing (`crash.binary` SideStore, `crash.build` 3.8.0), reported through iCube's MetricKit payload. |
| ICUBE-P4 `-[UIWindow avDisplayManager]` | Every event is `com.sonicheroes.appletv` build 13, a third-party repackage for Apple TV. |
| ICUBE-2H, events with no app frames | ICUBE-2H groups unrelated hangs by duration; read each event's own stack before blaming app code. 2026-11-21: the system's accessibility bundle load (`AXSpringBoardUIServicesGlue`) at launch. 2026-11-30, event `067511657911442ab66fbae138af6f74` (TestFlight 1795890646, iPhone11,8 on iOS 18.7.12, transaction `TouchControllerHostViewController`): `UISheetPresentationController` resolving a trait collection, as read in #198; the same device hung for about 10 seconds 81 seconds earlier. 2026-12-04, event `fd0ad9e95af5446298f7d5c9cfe1ef4c` (TestFlight 1796198794, not emulating): `UIContextMenuInteraction` preparing its highlight effect on touch-down (`+[_UINullClickHighlightEffect effectWithPreview:continuingFromPreview:]`). Hangs with app frames stay under #45. |
| [ICUBE-VV](https://provenance-emu.sentry.io/issues/ICUBE-VV/) | One user, 15 events on 2026-11-28. `crash.build` 3.8.14, `crash.binary` `??`, termination `Namespace CODESIGNING, Code 0x2`, and the faulting region is `App.app/LiveContainer`: a LiveContainer code-signing kill, reported through iCube's MetricKit payload. |
| [ICUBE-RD](https://provenance-emu.sentry.io/issues/ICUBE-RD/) | 32 events, 12 users by 2026-12-06. The frames belong to another app running in a container host: `Discord` under `LiveContainerShared` in event `3e5edb6682e14a978f8094404e08620e` (2026-12-05, `crash.build` 3.8.0), `Ryujinx.Library.dylib` / `MeloNX` in the events read for #198 (`crash.build` 3.8.14). No iCube binary is on the stack. |

### Tracked

| Issues | Tracker | Standing facts |
|---|---|---|
| ICUBE-3 WatchdogTermination | #56 | A Sentry heuristic (the app ended in the foreground with no crash and no clean exit), not a measured memory kill. It has no stack. An earlier pass found most events were JIT or debugger kills on sideload installs, with real memory kills on devices with 4 GB or less. Do not repeat Seer's Fastmem and texture-cache hypothesis. The `MetricKit app exits` events are the measured counts: quote those. |
| ICUBE-2D, 6H and other main-thread hangs | #45 | See below for single-sample hangs. |
| ICUBE-AA, 60 legacy-JIT write fault | #46 | Sideload legacy JIT only. Recent ICUBE-60 events are build 13. |

### Watching

| Issues | Evidence so far | Report again when |
|---|---|---|
| [ICUBE-W0](https://provenance-emu.sentry.io/issues/7873243383/) | TestFlight crash build 1795890646, event `dc5c3042ac9a4a108acf4c8139302b45`: scene-create watchdog after 19.08 seconds. A UUID-matched dSYM resolves the app frames to `BackgroundGameDownloader.activate()` creating a background URLSession from `AppDelegate.application(_:didFinishLaunchingWithOptions:)`. | Verify app launch and download reconciliation on a build with off-main session creation. |
| [ICUBE-X0](https://provenance-emu.sentry.io/issues/7875439381/), XG, XD, XB, X1, XY, X7, X6, X4, XC | dyld aborted loading LiveActivityExtension because `@rpath/PVWidgetsLayout.framework/PVWidgetsLayout` was missing; first seen in event `756009156cf34b14ac53718dd225a87d` on sideload 809 (`8b2c979597`). The extension linked both PVWidgets frameworks and the IPA shipped neither. #202 (merged 2026-12-01 03:18 UTC) embeds them in the iOS host. Dec 6 sweep: about 2,700 reports, and every `crash.build` checked on X0, XG, XD and XB is TestFlight 1796083663 (built 00:07 UTC that day) or sideload 809 or 837, all older than #202. Reports dated after Dec 1 are a newer build delivering the old build's crashes. | A `crash.build` after TestFlight 1796083663 or sideload 837. |
| [ICUBE-XF](https://provenance-emu.sentry.io/issues/ICUBE-XF), [XK](https://provenance-emu.sentry.io/issues/ICUBE-XK), Y1, YT | `-[_MTLBinaryArchive serializeToURL:]` faults in `MTLMetalScriptBuilderImpl::initFromData` under `SavePipelineArchive`, from the background flush (XF, event `7b95b84aef294cd085d274718a702e36`, TestFlight 1796319214; Y1 is its MetricKit copy) and from `~Internal` at shutdown (XK and YT, sideload 958). In Y1 and YT, two devices, the fault address is exactly 4 GiB + 0x33E0 below the end of a 3.1 GB `Malloc Large` region, next to a second one of 2.3 to 2.5 GB: a 32-bit offset wrapped on serialization data past 2 GiB. Nothing bounded the archive. The fix discards an archive file over 256 MiB at open and stops harvesting once a save exceeds that. Unproven: no archive file has been measured and the fix has not run on a device. The size limit (#249, in core `dolphin-core-eda0a2cf4a`, pinned 2026-12-11) did not end it: TestFlight 1797044878 is numbered after that pin, and XF has three events on it from one iPhone 16 Pro Max on 2026-12-14 (`9310383b104d43c9bf7108c22b0dd074`, `8dda31c47a7c410c966a7209a779f314`, `df9925eb535241b3b219570df42b3ef9`), two of them a minute apart. The same device has seven more on 1796863104 and 1796958469, and a second device one on 1796958469; which core those two builds carried was not checked. Sessions that short reload the same file, so that file fails to serialize at under 256 MiB, or the size is not the cause. Either way a crashed save left the file in place and the next session repeated it. Now a save that never returns is counted on the next launch and the file is discarded; after two for one game the archive stays off for that game. A save cut off when the app quits leaves the same mark as a fault, so the count is cleared once a file has been saved, loaded by a later launch and saved again; only lost saves with no such round trip between them add up. That bounds the crash and does not explain it. Not built or run on a device. | An XF or XK event from a build with the lost-save guard, or the size of a real `pipelines-v1` file. |
| [ICUBE-NQ](https://provenance-emu.sentry.io/issues/7843828975/) | TestFlight 1794333480, event `1c02a5e136f44de287b7212edf6ad2a2`: Metal rejected the post-process texture descriptor under `BindBackbuffer`. #114 removed an undefined usage bit. A separate reachable path passed zero dimensions and an invalid format when `nextDrawable` returned nil with async presentation off. The report does not identify which descriptor check failed. | Verify frame recovery after a missing drawable with async presentation off and post-processing enabled. |
| [ICUBE-K9](https://provenance-emu.sentry.io/issues/7810887675/) | TestFlight 1795200341, event `c5048a93864f4b9a9d6d1b819c76a830`: `CFRelease.cold.2` trapped under `HttpRequest::Impl::Fetch`. The matching core dSYM resolves the function without line information. The CFNetwork fallback could call `CFRelease(nullptr)` if URL creation failed. | Check for recurrence in a build with guarded fallback cleanup. |
| [ICUBE-DP](https://provenance-emu.sentry.io/issues/7773047621/) | TestFlight 1795553907, event `3c0e8345d55f450f880200fbe7f3ddb7`: after FIFO desync warnings, `PrepareForAdditionalData` asserted that 46,003 vertices exceeded its 16,383 remaining index values. The alert was answered No and the process trapped. | Verify that a build with the capacity guard skips the draw and continues reading the FIFO. |
| ICUBE-QD `MetricKit crash: SIGKILL / EXC_CRASH in unknown` | 28 events whose frames did not parse, 14 users by 2026-12-06. By `crash.build`: 18 are container hosts (3.8.0, 3.8.11, 3.8.14) and do not count. Seven are iCube builds 546, 1795200341 and 1795282609, all older than the ICUBE-Q4 launch-watchdog fix, so probably that kill; unproven without frames. Three are sideload 1063 (`9d92bc2e4c`), one user within 16 minutes on 2026-12-03. Event `4e8752edeae94479bd990361b60219e7` has no frames; its termination reason is the process-exit watchdog (`0x8BADF00D`, "Failed to terminate gracefully after 5.0s", `WatchdogVisibility: Background`), the same watchdog as ICUBE-Q2, on a build that contains the bounded termination wait of #197. Which call outlasted the five seconds is unknown. | A second user with an iCube `crash.build` of sideload 901 or later, or TestFlight above 1796095057, or one such event with frames. Read `crash.build` on each event. |
| [ICUBE-W4](https://provenance-emu.sentry.io/issues/7873399542/) | Sideload 676 (`08ff46b`, re-signed, TXM) faulted in `ARM64CodeBlock::PoisonMemory` during vertex-loader construction. The TXM allocator can return null, and the loader previously attempted to write code after failed allocation. The stack does not establish why the target address was unmapped. | Check for recurrence on a build with the NEON fallback. |
| [ICUBE-Q2](https://provenance-emu.sentry.io/issues/7858172096/) | Six events in the Nov 30 48-hour sweep. Latest crash build 1795777570 records a five-second process-exit watchdog (0x8BADF00D) with a core frame under UIKit. The synchronous termination path could exceed its budget in Core::Stop itself, before the old deadline started. The core offset remains unsymbolicated. The bounded wait (`bc60ea6d06`, #197) is in sideload 901 and in TestFlight builds above 1796095057. As of 2026-12-06 no ICUBE-Q2 event has such a `crash.build` (the newest are 1796083663, 1795890646, 696 and 657, plus LiveContainer 3.8.14). The same watchdog did fire on sideload 1063 without frames: see ICUBE-QD. | An event whose `crash.build` is sideload 901 or later, or TestFlight above 1796095057. |
| [ICUBE-TC](https://provenance-emu.sentry.io/issues/ICUBE-TC/) `keypath_set.90Tm` (MXCPUException) | 12 events, 10 users by 2026-12-06, not fatal. The main thread is under SwiftUI `CanvasDisplayList.updateValue`, `GraphicsContext.withCGContext` and `CGContextDrawImage`: the shape of ICUBE-NV, on builds that have its fix. TestFlight 1795890646 resolved SkinKit 0.11.0 and the sampled image UUID matches the published 0.11.0 SkinKitUI binary (#198). The latest event, `45e76ff3b8e8485ab7c5d2de553b65fe` (2026-12-04), is sideload 958 (`e7b46b22d9`, SkinKit 0.12) during emulation. The symbols name the framework, not the drawing function or the cache behavior. | A symbolicated SkinKitUI frame, or a profile of the canvas path on a device. |
| ICUBE-R9 hang, `PlayerScreenModelBuilder.buttonSections` | One event, iPad on iOS 17.2. The frame is a single `String(format:)`; `PlayerScreenView.body` rebuilds the whole menu model on every state change, which is the suspect, unproven. | A second user, or an event with a different top frame under the same `body`. |
| ICUBE-R5 hang, `EmulationScreen.body` | One event, seconds after a cold launch of TestFlight 1794551144, a build that still had the ICUBE-Q4 launch block. Probably the same block seen by the hang detector. | An event from TestFlight 1795417420 or later. |
| ICUBE-MC `ServiceManager.applicationWillTerminate` | Two events in three weeks, both TrollStore with legacy JIT, both while the app was being terminated: `objc_msgSend` jumped to a garbage address during a `respondsToSelector:` check. The user saw nothing. | An event from a build that is not TrollStore, or more than five users. |
| ICUBE-PG, P8, MT, MR, M5, K8 single-user hangs | One event each, none repeated since. ICUBE-M5 was investigated in #69 without a reproduction. | Any of them gains a second user. |
| [ICUBE-CB](https://provenance-emu.sentry.io/issues/7765730589/), J2 SwiftUI abort | CB recurred on Nov 29 in build 1792472425 (Oct 20). The saved event shows a Swift symbolic-reference lookup abort. | A newer build with a symbolicated app frame. |
| [ICUBE-WF](https://provenance-emu.sentry.io/issues/7874011356/) | The latest of three events is public release build 13 on iPad. The Swift runtime overflowed its stack during generic metadata resolution under library navigation. Type erasure reduces nesting between library content, destinations and sheets. | Verify on a build containing the change. |
| ICUBE-WB, VR | SIGPIPE on builds 1795890646 and 1795777570. The interrupted frames leave the pipe unidentified. [PR #176](https://github.com/Provenance-Emu/iCube/pull/176) covers a verified debugger log pipe failure. | A post-fix event with evidence identifying the descriptor. |
| ICUBE-9P, WE, VG | Saved samples are public release build 13. 9P and WE are fatal hang reports. VG is in CoreAudioSound::SetRunning. | A newer build with an actionable stack. |
| ICUBE-G1 `ValueStepper` "max stride must be positive" | No event since 2026-10-19. | Any new event. |
| [ICUBE-Z5](https://provenance-emu.sentry.io/issues/ICUBE-Z5) SIGTRAP in iCube at launch | All 16 reports have `crash.build` `1.0.0-beta9-ios`: the website's hand-added Beta 9 IPA (`CFBundleVersion` 1, stamped by `generate-versioned-ipas.js`), delivered by sideload 978 and 1095 installed over it. No dSYM exists for that IPA. | A numeric `crash.build`. |
| [ICUBE-XE](https://provenance-emu.sentry.io/issues/ICUBE-XE) fault under `FlushPipelineArchive` | 33 reports, two users, all `crash.build` TestFlight 1796083663 (run 46534329389, `acc206f381`). Symbolicated 2026-12-06 with the app dSYM `5641B419` and the core dSYM `A9A12449-5451-33BE-83B2-DB23102CC9D7`: `-[DolphinCoreService applicationDidEnterBackground:]` (DolphinCoreService.mm:333), `Metal::FlushPipelineArchive() + 44`, `ObjectCache::Internal::SavePipelineArchive() + 152`; some events reach the same call from `ObjectCache::Shutdown`, `~ObjectCache`, `~Internal`. On the iPhone events the fault address is exactly 4 GiB + 0x33E0 below the end of a 3.1 GB `Malloc Large` region beside a 2.2 GB one, the signature of ICUBE-XF: XE is the same serialize fault on an older build, and the archive size limit is its fix. The iPad event `e1a19cf2` faults in `objc_msgSend` on a garbage pointer one Metal frame below the same call site; same cause not proven. | A `crash.build` that has the archive size limit. |
| [ICUBE-7C](https://provenance-emu.sentry.io/issues/ICUBE-7C), [Z3](https://provenance-emu.sentry.io/issues/ICUBE-Z3) Metal abort in `MVKImageViewPlane::getMTLTexture` | Z3 is the MetricKit copy of 7C (40 events, 13 users since 2026-09-16, every one `gfx_backend: Vulkan`, on A12 to A18 and M-series devices, archived until escalating). Z3 symbolicated 2026-12-06 against the pinned core `dolphin-core-72c73dc67a` (dSYM `2556C8A8-FB93-35A5-98EA-904FDD5458C3`) and the vendored MoltenVK 1.2.8: `Vulkan::CommandBufferManager::SubmitCommandBuffer + 200` on the submit thread, `vkQueueSubmit`, `MVKCmdBeginRenderPass::encode`, `MVKRenderSubpass::populateMTLRenderPassDescriptor`, `MVKImageViewPlane::getMTLTexture + 152`, which calls `newTextureViewWithPixelFormat:textureType:levels:slices:`; 7C continues into `_mtlValidateArgumentsForTextureViewOnDevice` and `MTLReportFailure`. Every event is one or two seconds after a Vulkan boot. Cause, reproduced 2026-12-06 with the vendored MoltenVK in the iOS simulator: a small program that builds the EFB as `VKTexture::Create` does (multisampled image, `VK_IMAGE_VIEW_TYPE_2D_ARRAY` view) aborts at `vkQueueSubmit` with `_mtlValidateArgumentsForTextureViewOnDevice: source texture textureType (MTLTextureType2DMultisample) not compatible with texture view textureType (MTLTextureType2DArray)`; one sample passes. MoltenVK 1.2.8 maps that view to `MTLTextureType2DMultisampleArray` on macOS only (`mvkMTLTextureTypeFromVkImageViewTypeObj`), so Vulkan with MSAA aborts on every iOS device. The Vulkan backend now offers no MSAA off macOS and a stored sample count falls back to 1. Not shown: that the reporting users had MSAA on (no event records it), and the fix has not run on a device; it needs a new core build. | An event from a build whose core has the guard. |
| ICUBE-Z2, Z1 Metal abort in `Metal::Gfx::CreateTexture` | One user, iPhone XR (A12), TestFlight 1796319214, Metal backend: `-[MTLTextureDescriptorInternal validateWithDevice:]` aborted under `FramebufferManager::CreateEFBFramebuffer`, `RecreateEFBFramebuffer`, `CheckForConfigChanges`, straight after four selections in the in-game settings menu. Z1 is the MetricKit copy. 32 seconds later the same user booted with Vulkan and hit ICUBE-7C. A multisampled EFB texture is an `MTLTextureType2DMultisampleArray`; Apple's feature table gives layered rendering to multisample textures to Apple7 (A14) and later, and a descriptor of that type aborts in the iOS simulator in the same function with "MTLTextureType2DMultisampleArray is not supported on this device". The change now offers no MSAA below Apple7 or Mac2, so a stored sample count falls back to 1. Inferred: the report does not say which setting changed, the message was reproduced only on the simulator GPU, and the change needs a new core build to reach the app. | An event from a build whose core has the guard, or the abort message from an A12 or A13 device. |

## Symbolicating a `MetricKit crash`

Its frames are `binary +0xoffset`. Do not infer a cause from them or from what merged the same
week: ICUBE-Q4 was blamed on the wrong commit that way. On a Mac:

```bash
sentry api "/projects/provenance-emu/icube/files/dsyms/?debug_id=<uuid>"
sentry api "/projects/provenance-emu/icube/files/dsyms/?id=<file id>" > iCube.dwarf
xcrun atos -arch arm64 -o iCube.dwarf -l 0x100000000 <0x100000000 + offset>
```

A core frame (`PVlibDolphin-ios +0x...`) needs the core's dSYM, which Sentry stores under the
object name `libdolphin.dylib`. Take the core image's debug id from the event's `debug_meta`. A
TestFlight build that used the pinned core has its dSYMs in the `PVlibDolphin.dSYMs.zip` asset of
the `dolphin-core-<sha>` release instead. Check the id with `dwarfdump --uuid` before trusting a
name: a dSYM from another build of the core resolves the same offsets to plausible, wrong
functions. MoltenVK frames resolve against `Externals/MoltenVK-iOS`, which keeps its symbol table.

The weekly routine runs on Linux and cannot do this. It reports the offsets and the debug id and
says that the issue needs symbolicating.
