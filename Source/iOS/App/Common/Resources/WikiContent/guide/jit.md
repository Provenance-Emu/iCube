# JIT & Performance (iOS 26)

## What JIT does

iCube emulates a GameCube/Wii PowerPC CPU. The fastest way to do that is a
**JIT (Just-In-Time) recompiler**, which translates PowerPC code into native
ARM64 instructions on the fly. Without JIT, iCube falls back to a **Cached
Interpreter** — still fully playable, but noticeably slower on demanding games.

## iCube for Mac

The Mac app (the Mac Catalyst build) needs no StikDebug and no debugger. How
the app is signed decides whether it can use JIT:

* **App Store and TestFlight** builds are signed with Apple's hardened-runtime
  JIT entitlements, so they are set up to turn JIT on by themselves.
* **Sideload and developer builds** carry the same entitlements. A local build
  without the hardened runtime needs none.

To check your copy, open **Settings → Debug → Environment**. If **JIT** reads
"Not Acquired", games use the Cached Interpreter, and **JIT Error** shows any
reason iCube recorded. "Debugger: Not Attached" is normal on a Mac.

The rest of this page, apart from the status table, is about iPhone, iPad and
Apple TV.

## Why iOS 26 needs a debugger

Starting with iOS 26, Apple's **Trusted Execution Monitor (TXM)** will not
execute a freshly written code page until a debugger has written to that page
at least once. iCube works around this by asking an attached debugger
("broker") to touch every page of its JIT code region (about 160 MB) when you
boot the first game after a launch. After that one-time pass, the broker can
detach and the region stays usable for the rest of the process's life. This is
a one-time cost per launch, not a permanent tether: iCube does not need to stay
attached to a debugger while you play.

You do **not** need a jailbreak for this. Any of the brokers below work on a
stock, non-jailbroken device.

## Turning JIT on

You need one of the following each time iCube is launched, before you boot the
first game:

* **StikDebug** (recommended for most users) — a free, App Store–adjacent
  sideloading tool that can also act as a JIT broker. In iCube, go to
  **Settings → Debug → Environment** and tap **"Enable JIT via StikDebug"**.
  iCube asks standalone StikDebug to attach to the running app using
  StikDebug’s universal.js. Return to iCube and check the JIT row.
* **Xcode** — build and run iCube from Xcode with a device attached. Xcode's
  LLDB automatically installs the JIT bless hook the first time it launches
  the app, no extra setup required.
* **Command-line `lldb`** — same mechanism as Xcode, useful for CI or
  scripted testing.

If none of these are attached at boot, iCube automatically falls back to the
Cached Interpreter. It never *requires* JIT to run — you'll just get lower
performance in CPU-bound games.

## Checking status

**Settings → Debug → Environment** shows live status:

| Row | Meaning |
| --- | --- |
| JIT | Current JIT readiness for the next game |
| Debugger | Whether a debugger is currently attached |
| TXM JIT Region | (iOS 26+ devices only) Whether the JIT code region has been authorized |
| JIT Error | The last JIT-related error, if any |
| Fastmem | Whether fast memory access is available (improves performance further) |

**Needs Debugger** means the process received JIT permission but the debugger
has detached before authorization. **Pending Boot** means a debugger is
attached and iCube will request authorization when you start a game.
**Retry Required** means the previous authorization was interrupted.
Use **Retry JIT Authorization** after checking your setup. **Acquired**
indicates readiness, even if you have selected the interpreter for a game.

## Running iCube in LiveContainer

Use the regular **Non-Jailbroken.ipa**. A detected host appears as
**Launch Host → LiveContainer** in the Environment section. JIT depends
on the running host and its settings.

If iCube closes on launch, update LiveContainer and try opening iCube with
**Launch with JIT** off. Test a game with the Cached Interpreter first.
If that works, check the JIT setup before changing your game files.

* **Opening files** — Import Game requests a copy in LiveContainer and leaves the original in Files.
  If Open does nothing,
  long-press iCube in LiveContainer, open its settings and enable **Fix File Picker**.
  You can also share a game from Files to LiveContainer and choose iCube.
  Choose **Copy** to keep the original in place.
* **JIT** — Configure StikDebug in LiveContainer's JIT settings. If StikDebug
  itself runs in a separate LiveContainer, choose **StikDebug (Another LiveContainer)**.
  Enable **Launch with JIT** in iCube's per-app settings in LiveContainer.
  On devices that require a JIT launch script, select a compatible script
  there before starting iCube. Check **Settings → Debug → Environment** in
  iCube after launching. Opening StikDebug alone doesn't confirm JIT is active.
  If it reports an expired pairing, follow the [StikDebug pairing guide](https://github.com/StikDebug/StikDebug-Guide/blob/main/pairing_file.md)
  for this device before retrying.

See LiveContainer's [file picker guide](https://livecontainer.github.io/docs/guides/app-settings)
and [JIT guide](https://livecontainer.github.io/docs/guides/jit-support).
If the app still closes, report the iCube build, LiveContainer version, device,
iOS version, whether JIT was off or on, and whether it closed before the library,
when opening Files, or when starting a game.

## Troubleshooting StikDebug

If StikDebug doesn't attach after tapping "Enable JIT via StikDebug", try
these three checks — they resolve most failures:

1. In StikDebug, run **"Reset Developer Disk Image"**.
2. Confirm StikDebug's VPN is connected (it uses a local VPN to talk to the
   device).
3. Re-import your pairing file if it was removed or expired.

A Mac connected to your device also works: Xcode or `lldb` is an alternative
broker with none of the above steps.

### "Retry JIT Authorization" button

If a previous attempt to authorize the JIT region never finished — for
example, the app was killed mid-handshake — iCube deliberately won't retry
on its own, to avoid repeating a crash. A **"Retry JIT Authorization"**
button appears in Settings when this happens; tapping it re-arms JIT for the
next time you open a game with a debugger attached.

## App Store note

On iPhone, iPad and Apple TV, an unmodified App Store or TestFlight install of
iCube can't use JIT, because Apple does not grant the `get-task-allow` entitlement to those builds. A
development-signed install can use JIT if the running process has that
entitlement and JIT activation succeeds.
