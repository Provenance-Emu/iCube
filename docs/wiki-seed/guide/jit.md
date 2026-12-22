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
  iCube hands StikDebug its bundled broker script and StikDebug relaunches
  the app; reopen a game afterward to run with JIT.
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
| JIT | Whether the runtime acquired a JIT entitlement this launch |
| Debugger | Whether a debugger is currently attached |
| TXM JIT Region | (iOS 26+ devices only) Whether the JIT code region has been authorized |
| JIT Error | The last JIT-related error, if any |
| Fastmem | Whether fast memory access is available (improves performance further) |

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
re-signed install (sideloading with StikDebug, LiveContainer or a similar
tool, or Xcode) carries it and can use JIT. If you want JIT, install iCube
that way rather than through TestFlight or the App Store.
