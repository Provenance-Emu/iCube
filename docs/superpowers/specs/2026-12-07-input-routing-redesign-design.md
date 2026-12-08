# Input routing redesign

Date: 2026-12-07. Status: approved to build (owner: "write the spec and send out the work").
Earlier design this builds on: `2026-10-22-iphone-as-wii-remote-design.md`.

## Why

Wii games need a pointer, tilt and shake, and often a Nunchuk. Today the app assumes one device
per player and treats "has gyro" as a property of a game controller. So a player on an Xbox pad
(no motion sensors) cannot aim, even with a paired iPhone or a Siri Remote in the room. The
owner's report, from an Apple TV with an Xbox Elite Series 2, an iPhone and a Siri Remote:

- the pad has no gyro, so player 1's pointer row is dead, while the phone can only be player 2;
- the phone's pointer mode (gyro, touch follow, touch drag) changes on the phone and nothing
  changes on the TV;
- the phone and TV do not agree on the phone's role, and the phone cannot change TV settings;
- the Siri Remote's touch surface is unused, and nothing says what each remote can do;
- every pad gets one generic profile, and motion cannot be bound from the binding screen.

The owner's words: "we need to make this super easy to do all the ir/gyro wii stuff on tvos and
ios", and "should be easy to set which controller is mapped to which player and which input sub
type (nunchuck, remote gyro/accel, pointer, etc)".

## Goals

1. Each Wii player has **roles**, and each role picks a **source**: Buttons, Pointer, Remote
   motion (tilt, shake, MotionPlus), Nunchuk motion.
2. With no setup, the obvious thing happens. A phone that pairs while a player's pad has no
   motion **attaches to that player** as pointer and motion (owner decision, 2026-12-07). It
   becomes its own player only if chosen on the phone or the TV.
3. The phone's pointer mode works on the TV in all three modes.
4. Phone and TV show the same role, and the phone can change the settings that concern it.
5. The Siri Remote's touch surface can aim; a remote with motion can also tilt and shake; the UI
   says what the connected remote supports.
6. Common pads get a fitting default profile, and motion can be bound without typing an
   expression, on Apple TV too.

## Non-goals

- Real Bluetooth Wii Remotes, GameCube pad motion, netplay input.
- Changing the DSU wire format. Third-party DSU apps must keep working as plain DSU servers.
- A redesign of the touchscreen overlay or its layout editor.

## Anti-goals

- A player with one gyro pad must not see any new step or prompt.
- Never rewrite a binding the user wrote. The app only removes bindings it wrote itself (exact
  match), as `RemotePointerBinding` does today, and refuses to bind over a user's own.
- No setting whose effect is invisible. (Two were removed in PR 270 for this reason.)

## How it works today (verified in code, 2026-12-07)

Paths are under `Source/iOS/App/Common` unless noted.

- One device per slot: `TVControllerMappingBridge.setDefaultDevice(...forWiimote:)`.
- Pointer source: `Swift/Controllers/PointerSource.swift` (`PointerSourceResolver`), Wii Remote 1
  only. Capability is `PadCapabilities{hasGyro, hasTouchpad}` from `GCController.motion`.
- The core can mix devices in one slot with qualified expressions. `RemotePointerBinding` binds
  Wii Remote 1's IR rows to `iOS/4/Touchscreen` axes 112-115 for the Siri Remote gyro
  (`Emulation/TVControllerMappingBridge.mm:189-204, 418-440`).
- Phone: a DSU server (`Bridging/DSUServerBridge.mm`), Bonjour `_dolphin-dsu._udp`, TXT keys
  `v pid name dt role layout ext sideways`. The TV reads only `v pid name dt role`
  (`Swift/DSU/DSUAdvert.swift`). `PhoneControllerService` adds the phone as a DSU server; the core
  enumerates `DSUClient/0/<description>`; `AssignmentEngine` gives it the first free slot.
- TV profile for a phone: `Data/Sys/Profiles/Wiimote/DSU.ini`. Accel and gyro bound,
  `IMUIR/Enabled = True`, no `IR/*` binding. So the pointer is always gyro-derived on the TV.
- The phone already sends its computed cursor as DSU touch point 0 in every pointer mode
  (`TCManagerInterface.mm:382-399`: `x = (irX+1)/2*1920`, `y = (irY+1)/2*1080`). The core's DSU
  client exposes touch only as relative accumulators (`Source/Core/InputCommon/ControllerInterface/
  DualShockUDPClient/DualShockUDPClient.cpp:660-671`), so nothing can read that cursor as a position.
- Siri Remote: gyro can drive Wii Remote 1's pointer when `motion.hasRotationRate` (first
  generation; unverified on hardware). Touch surface: four digital D-pad buttons only. Tilt and
  shake: not mapped. It never takes a slot.
- Profiles: `BridgeControllerConfigWriter.defaultProfileName(forQualifier:)` returns "DSU",
  "Touchscreen" or "Physical Controller". `DeviceFamily` (`BindingDisplay.swift`) only relabels.
  `RemapExpression.isCapturable` rejects every `Accel ` and `Gyro ` input.

## Approaches

**A. Roles written as qualified expressions (chosen).** Keep one "buttons" device per slot. The
other roles are written into the slot's mapping as expressions that name another device, the way
`RemotePointerBinding` already does. A small store records who owns which role; a reconciler
rewrites the app-owned bindings when devices or choices change.
Trade-off: the app must track which bindings it wrote. Benefit: no new input path, it is what the
core is built for, and a hand-edited mapping keeps working.

**B. A virtual merged device.** The app builds one synthetic controller per player from several
real ones and the core binds only to that. Trade-off: a new device backend, every input copied
through the app each frame, and the raw-expression editor stops matching reality. Rejected.

**C. Keep one device per slot and make the phone smarter.** The phone would relay the pad.
Trade-off: does nothing for the Siri Remote or for iPhone-only play, and adds latency. Rejected.

## Design

Four projects. 1 is the base; 2 and 4 can be built beside it; 3 follows 1.

### Project 1: per-player sources

**Model** (new, `Swift/Controllers/Sources/`):

```swift
enum InputRole { case buttons, pointer, remoteMotion, nunchukMotion }
struct SourceDevice {            // one per thing that can feed a role
  let id: String                 // core qualifier, e.g. "MFi/0/Xbox Wireless Controller", "DSUClient/0/…"
  let kind: Kind                 // .pad, .phone, .siriRemote, .touchscreen
  let capabilities: Capabilities // buttons, gyro, accelerometer, touchSurface (.none/.relative/.absolute)
}
enum PointerStyle { case gyro, touchFollow, touchDrag }
struct RoleAssignment { let role: InputRole; let source: String?; let pointerStyle: PointerStyle? }
struct PlayerSources { var slot: Int; var assignments: [InputRole: RoleAssignment] }
```

- `Capabilities` replaces `PadCapabilities`. A phone has gyro, accelerometer and an absolute
  touch surface. A DualSense has all three plus buttons. An Xbox pad has buttons only.
- Stored choice per slot and role in `UserDefaults` (`wii_sources_v1`); a missing entry means
  Automatic. The old `wii_pointer_source_override` is read once and migrated.
- `PlayerSourcesResolver` (pure, tested) turns stored choices plus connected devices into the
  resolved assignment. `PointerSourceResolver` becomes a thin caller of it and then goes away.
  It covers all four Wii Remotes, not only the first.

**Automatic order** per role, for the slot's player:

| Role | Order |
|---|---|
| Buttons | the slot's own device |
| Pointer | own pad gyro, own pad touchpad, attached phone, Siri Remote (gyro if it has it, else touch), none |
| Remote motion | own pad, attached phone, Siri Remote with motion, none |
| Nunchuk motion | none unless chosen (one phone has one set of sensors; default is Remote motion) |

A source feeds at most one player. The Siri Remote goes to the lowest player that needs it.

**Attach.** A phone is either a player (holds a slot, as today) or **attached** to a player
(holds no slot). `AssignmentEngine` decides when a phone appears: if some bound Wii player has no
pointer or motion source of their own, attach to the lowest such player; otherwise take the first
free slot. The choice is remembered per phone `pid`. The TV's player screen and the phone (project
2) can both switch it. On iPhone-only play (the phone is the console), nothing changes.

**Writing the config.** One `SourceBindingReconciler` replaces `RemotePointerBinding`'s apply and
remove logic and is called from the same places (`ControllerManager.reconcile`, `prepareForBoot`).
For each slot it writes only these groups, with expressions qualified by device:

- Remote motion: `IMUAccelerometer/*`, `IMUGyroscope/*`.
- Nunchuk motion: the Nunchuk's accelerometer group.
- Pointer, gyro style from a pad or Siri Remote: as today.
- Pointer from a phone, any style: `IR/Up|Down|Left|Right` bound to the phone's **absolute**
  touch, `IMUIR/Enabled = False`. The phone already computes the cursor for all three styles, so
  the phone's pointer mode simply works and the TV needs no mode switch. This is the fix for the
  reported bug.
- Buttons from an attached phone, when "Mirror buttons" is on (project 2): each Wii button
  becomes `` `pad:X` | `phone:Y` ``.

It records every expression it wrote (per slot, per row) and only ever removes an exact match.
A row holding anything else is the user's and is left alone; the UI then shows that role as
"Custom binding".

**Core change** (the only one): `DualShockUDPClient.cpp` gains four inputs, `Touch Abs X-`,
`Touch Abs X+`, `Touch Abs Y-`, `Touch Abs Y+`, the active touch point 0 mapped from 0..1919 by
0..1079 to -1..1, and 0 when no touch is active. Existing inputs are unchanged. The prebuilt core
slices must be rebuilt for all four platforms after this lands (`BuildiOSXCFramework.py`).

**UI.** The per-player screen gets one "Inputs" section, the same on iOS and tvOS, replacing the
Pointer Source row and the Wii Remote 2-4 toggle:

```
PLAYER 1 · Wii Remote + Nunchuk
  Buttons          Xbox Wireless Controller
  Pointer          Joe's iPhone · Touch (follow)      ›
  Remote motion    Joe's iPhone                        ›
  Nunchuk motion   Off                                 ›
```

Each row is a picker listing only sources that can do that role, plus Automatic and Off. A role
nothing can fill says what would ("Pair an iPhone or connect a controller with motion"). The hub
lists an attached phone under its player, not as a player. tvOS rules apply: each row is one
focus target, pickers use the menu engine's own picker role (no SwiftUI `Menu`).

### Project 2: phone and TV link

**Channel.** The phone hosts a TCP listener (Network.framework) and adds `ctl=<port>` to its
Bonjour TXT. The TV connects after the existing approval. Messages are newline-delimited JSON
with a `v` field; unknown types are ignored. Third-party DSU servers have no `ctl` and behave as
today. Nothing is sent before approval, and the channel accepts only the approved peer.

| Message | Direction | Carries |
|---|---|---|
| `hello` | both | app version, device name, phone capabilities |
| `phoneState` | phone to TV | layout, extension, sideways, pointer style, mirror buttons |
| `role` | TV to phone | player number, attached or player, which roles the phone feeds |
| `setPhone` | TV to phone | any `phoneState` field |
| `setRole` | phone to TV | attach to player N, be player N, which of pointer / remote motion / Nunchuk motion |
| `tvSettings`, `setTV` | TV to phone, phone to TV | pointer sensitivity, invert X/Y, recenter, the game's title |

The TV side lives in a new `PhoneLinkClient` beside `PhoneControllerService`; the phone side in a
new `PhoneLinkServer` beside `PhoneControllerSession`. Role changes go through project 1's store.
Until project 1 merges, `PhoneLinkClient` only keeps the received state and exposes it.

**Phone remote screen** (`Swift/Widgets/DSUControllerView.swift`):

- A status line: "Player 1 · pointer and motion" or "Player 2 · Wii Remote".
- The touch area is resized by dragging its edge, per layout and orientation, with a reset. No
  separate editor.
- Layouts gain **Pointer only**: the whole screen is the touch area, with A and B along one edge.
- **Mirror buttons** (on by default when attached): the on-screen buttons act for the player the
  phone is attached to. Off: the phone sends motion and pointer only.
- Motion target: Remote or Nunchuk (sends `setRole`).
- A TV section, shown while linked: pointer sensitivity, invert, recenter.

### Project 3: Siri Remote

- New sources `siriRemote` pointer by touch (`reportsAbsoluteDpadValues` gives -1..1; styles
  follow and drag) and by gyro (existing), written through project 1's reconciler into the same
  `iOS/4/Touchscreen` axes.
- A remote with motion can also fill Remote motion (tilt and shake). The early return in the
  motion handler (`ControllerExtensions.swift:256-261`) becomes role-driven.
- Optional "Remote buttons": touch-surface click is Wii A, Play/Pause is Wii B. Menu keeps its
  setting. Off by default.
- The hub's Siri Remote line states capability from what the connected remote reports: "Touch
  pointer" or "Touch pointer, motion". No generation table; `hasRotationRate` decides.
- Device check owed before shipping: which `rotationRate` axes are yaw and pitch, and whether a
  second-generation remote reports any.

### Project 4: profiles and binding

- Bundled default profiles per pad family for GameCube and Wii: Xbox, PlayStation, Nintendo,
  generic. Wii profiles come with and without motion; a pad without motion gets no IMU bindings.
  `defaultProfileName(forQualifier:)` takes the device's `DeviceFamily` and capabilities.
  Fixes for all: "-" and "+" on the pad's two centre buttons where the pad has both, not on R3.
- Motion rows (Shake, Tilt, Swing) get a **gesture picker** instead of capture: "Shake the
  controller", "Tilt the controller", or "Press a button", per row, writing the expression. The
  capture machine stays button and axis only.
- Rows that cannot be filled by the current device say why.
- Apple TV: profiles import and export through the existing Wi-Fi upload page (a Profiles
  folder), and the profile text view opens read-only with Load, Save and Reset. No on-TV text
  editing.

## Order and overlap

- Project 1 owns `PointerSource*.swift`, `AssignmentEngine.swift`, `RemotePointerBinding.swift`,
  the pointer rows of the hub and player builders, `TVControllerMappingBridge.mm`, `DSU.ini` and
  the core file.
- Project 2 owns `DSUControllerView.swift`, `DSUServerBridge.mm`, `DSUAdvert.swift`,
  `PhoneControllerService/Session` and its new files. It does not edit project 1's files.
- Project 4 owns `Data/Sys/Profiles`, `BridgeControllerConfigWriter.swift`, `Remap/`,
  `CaptureRowView`, `ExpressionEditorView`, `ProfileText/`. In the player builder it touches only
  the capture rows.
- Project 3 starts after project 1 merges. Wiring project 2's `setRole` into project 1's store is
  the last step, in whichever lands second.

## Testing

Pure logic gets unit tests: the resolver (every row of the automatic table, one source feeding
one player, stale choices), the attach decision, the reconciler's ownership rule (never removes a
non-matching row), link message coding and version tolerance, profile selection per family. The
debug fake `-ICubeFakePointerCapabilities` grows to fake a phone and a remote for simulator runs.

Device checks owed (cannot be simulated): Xbox pad plus attached phone on Apple TV in all three
pointer styles; phone as its own player; Siri Remote touch pointer on both remote generations;
DualSense alone (must look unchanged); iPhone-only play (must look unchanged).

## Left to the builder

File layout inside the named folders, exact strings, the JSON field names, default touch-area
sizes, dead-zone and smoothing constants for the Siri Remote touch pointer.

## Calls made by the author, not the owner

- Approach A, the TCP link rather than new DSU message types, and the one core change.
- Nunchuk motion defaults to Off; Mirror buttons defaults to on when attached.
- No on-TV text editing of profiles.
- A source feeds one player at a time.

## Link protocol (project 2, as built)

Code: `Source/iOS/App/Common/Swift/DSU/PhoneLinkProtocol.swift` (messages and framing),
`PhoneLinkServer.swift` (phone), `PhoneLinkClient.swift` (TV).

**Transport.** TCP over IPv4. The phone listens on a port the system picks and publishes it as
`ctl=<port>` in its `_dolphin-dsu._udp` TXT record, beside the keys it already had. The TV
connects to that port at the phone's DSU address once the user has allowed the phone on the TV.
The phone keeps a connection only when it comes from the address its own user approved for DSU
input in this session; any other is closed with nothing sent, and the TV tries again every two
seconds. One TV is linked at a time.

**Framing.** One JSON object per line, UTF-8, ending in `\n`. A line longer than 16 KiB closes
the connection. Every object carries `v` (protocol version, now `1`) and `t` (type). All other
keys are optional. A reader ignores a type or key it does not know, and drops a value it cannot
read while keeping the rest of the message. A higher `v` is read the same way (later versions
only add); an object with no integer `v` of 1 or more is dropped.

**Order.** Each side sends `hello` first. The phone follows with `phoneState`; the TV, once it
has the phone's `hello`, with `tvSettings` and the phone's `role` if it has one. The TV closes
the connection unless the `hello` carries the `pid` of the Bonjour record; a `hello` with no
`pid` is refused too. The phone keeps the link for one TV, the one it approved last.

| `t` | Direction | Keys |
|---|---|---|
| `hello` | both | `app` (version string), `name` (device name), `pid` (phone only: its Bonjour `pid`), `caps` (phone only: array of `buttons`, `gyro`, `accel`, `touch`) |
| `phoneState` | phone to TV | `layout` (`appleVirtual`, `gc`, `wii`, `pointer`), `ext` (`classic` or empty), `sideways` (bool), `pointer` (`gyro`, `touchFollow`, `touchDrag`), `mirror` (bool) |
| `setPhone` | TV to phone | any `phoneState` key; only the keys to change |
| `role` | TV to phone | `player` (1 to 4), `mode` (`attached` or `player`), `feeds` (array of `buttons`, `pointer`, `remoteMotion`, `nunchukMotion`) |
| `setRole` | phone to TV | the `role` keys; a key left out leaves that part to the TV |
| `tvSettings` | TV to phone | `sens` (pointer sensitivity, a multiplier), `invertX`, `invertY` (bool), `game` (the running game's title, empty when none) |
| `setTV` | phone to TV | `sens`, `invertX`, `invertY`; `recenter` (`true` recenters the pointer now); only the keys to change |

`layout`, `ext` and `sideways` use the same values as the TXT record's keys of those names. The
TV answers every `setTV` with a fresh `tvSettings` to all linked phones. `sens` outside the TV's
own range (0.5 to 3) is brought into it.

**TV settings behind `setTV`.** `sens` is `motion_gyro_pointer_sensitivity`, `invertX` is
`motion_invert_roll`, `invertY` is `motion_invert_pitch` (`MotionSettings`), the same values the
player screen's Pointer & Motion rows edit. `recenter` posts `DOLRecenterPointer`.

**What project 1 calls.** `PhoneLinkClient.shared`:

- `phones` (published): the linked phones by `pid`, each with its name, capabilities and last
  `phoneState`. `mirror` there decides whether the reconciler writes the button expressions.
- `roleRequests` (a publisher) and `requestedRoles` (published, by `pid`): each `setRole`. The
  store applies it and answers with `sendRole(_:to:)`.
- `sendRole(_:to:)`: tells a phone what it is. Call it whenever a phone's assignment changes; it
  is kept and sent again when the phone links again.
- `changePhone(_:on:)`: sends `setPhone`.
- `broadcastSettings()`: call after the TV changes one of the three settings itself.
