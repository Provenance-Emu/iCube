// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What one connected pad reports, as the source model needs it.
struct PadSensors: Equatable {
  /// The core qualifier.
  let qualifier: String
  let name: String
  var hasGyro = false
  var hasAccelerometer = false
  var hasTouchpad = false
}

/// Turns what is connected into `SourceDevice`s. Pure.
///
/// **Adding a source kind**: give it a `SourceDevice.Kind`, build it here with what it can do, and
/// give the planner its inputs (`SourceBindingPlan.pointerExpressions` / `motionInputs`). Project 3's
/// Siri Remote touch and tilt flips the remote's `accelerometer` and `touchSurface` here.
enum SourceDeviceCatalog {
  struct Input: Equatable {
    var pads: [PadSensors] = []
    /// Every device the core enumerates, menu remotes excluded.
    var connected: [String] = []
    var phones: [PhoneDevice] = []
    /// Phones whose core device has the `Touch Abs …` inputs (a core built since project 1).
    var absoluteTouchPhones: Set<String> = []
    /// A Siri Remote is connected, and whether it reports rotation.
    var hasSiriRemote = false
    var siriRemoteHasGyro = false
    var platform: PlatformKind
    /// "iPhone" / "iPad", what the on-screen controls' device is called.
    var deviceModel = ""
    var usesMouse = false
  }

  static let touchscreenSuffix = "/Touchscreen"
  /// The DSU client's input a core built since project 1 exposes.
  static let absoluteTouchInput = "Touch Abs X-"

  static func devices(_ input: Input) -> [SourceDevice] {
    var out: [SourceDevice] = []
    let phones = Dictionary(input.phones.map { ($0.qualifier, $0) }) { first, _ in first }
    var seen: Set<String> = []
    for qualifier in input.connected where seen.insert(qualifier).inserted {
      if qualifier.hasSuffix(touchscreenSuffix) {
        // tvOS enumerates the device but nothing drives it.
        let capabilities: SourceDevice.Capabilities = input.platform == .ios
          ? .init(buttons: true, gyro: !input.usesMouse, accelerometer: !input.usesMouse, touchSurface: .absolute) : .plainPad
        out.append(SourceDevice(id: qualifier, kind: .touchscreen, name: input.deviceModel, capabilities: capabilities))
      } else if let phone = phones[qualifier] {
        // Without the absolute touch inputs the phone still aims with its gyro, as before.
        let surface: SourceDevice.TouchSurface = input.absoluteTouchPhones.contains(qualifier) ? .absolute : .relative
        out.append(SourceDevice(
          id: qualifier, kind: .phone, name: phone.name,
          capabilities: .init(buttons: true, gyro: true, accelerometer: true, touchSurface: surface)))
      } else if qualifier.hasPrefix(SourceDevice.dsuClientPrefix) {
        // A DSU server the TV does not know as a phone: a pad with motion, as before.
        out.append(SourceDevice(
          id: qualifier, kind: .pad, name: SourceDevice.name(fromQualifier: qualifier), capabilities: .motionPad))
      } else if let pad = input.pads.first(where: { $0.qualifier == qualifier }) {
        out.append(SourceDevice(
          id: qualifier, kind: .pad, name: pad.name,
          capabilities: .init(
            buttons: true, gyro: pad.hasGyro, accelerometer: pad.hasAccelerometer || pad.hasGyro,
            touchSurface: pad.hasTouchpad ? .relative : .none)))
      }
    }
    if input.hasSiriRemote, input.platform == .tvos {
      out.append(SourceDevice(
        id: SourceDevice.siriRemoteID, kind: .siriRemote, name: L("Siri Remote"),
        capabilities: .init(buttons: true, gyro: input.siriRemoteHasGyro)))
    }
    return out
  }
}

/// Every Wii Remote's sources as they stand now, and what is needed to write them. A value: built
/// by `PlayerSourcesLive.snapshot()` and read by the hub, the player screen and the reconciler.
struct PlayerSourcesSnapshot: Equatable {
  var input: PlayerSourcesResolver.Input
  /// One per Wii Remote, in order.
  var sources: [PlayerSources]
  var phones: [PhoneDevice]
  var phoneRoles: [String: PhoneRole]
  /// Pids of phones whose Mirror buttons is off.
  var unmirroredPhones: Set<String> = []
  /// What the last write could not do.
  var report = SourceBindingReport()

  static let empty = PlayerSourcesSnapshot(
    input: .init(slotDevices: [:], devices: [], platform: .ios), sources: [], phones: [], phoneRoles: [:])

  init(
    input: PlayerSourcesResolver.Input, phones: [PhoneDevice], phoneRoles: [String: PhoneRole],
    unmirroredPhones: Set<String> = [], report: SourceBindingReport = SourceBindingReport()
  ) {
    self.init(input: input, sources: PlayerSourcesResolver.resolve(input), phones: phones, phoneRoles: phoneRoles)
    self.unmirroredPhones = unmirroredPhones
    self.report = report
  }

  private init(
    input: PlayerSourcesResolver.Input, sources: [PlayerSources], phones: [PhoneDevice], phoneRoles: [String: PhoneRole]
  ) {
    self.input = input
    self.sources = sources
    self.phones = phones
    self.phoneRoles = phoneRoles
  }

  func sources(forWiimote wiimote: Int) -> PlayerSources {
    sources.first { $0.slot == wiimote } ?? .empty(slot: wiimote)
  }

  func device(_ id: String?) -> SourceDevice? {
    id.flatMap { id in input.devices.first { $0.id == id } }
  }

  /// The phones attached to a Wii Remote, by name.
  func attachedPhones(toWiimote wiimote: Int) -> [PhoneDevice] {
    phones.filter { input.attachedPhones[$0.qualifier] == wiimote }.sorted { $0.name < $1.name }
  }

  /// What `SourceBindingReconciler` writes for each Wii Remote.
  func plans() -> [Int: SlotBindingPlan] {
    var out: [Int: SlotBindingPlan] = [:]
    for slot in sources {
      let mirrored = attachedPhones(toWiimote: slot.slot).filter { !unmirroredPhones.contains($0.pid) }.map(\.qualifier)
      out[slot.slot] = SourceBindingPlan.plan(
        sources: slot, devices: input.devices, choices: input.choices[slot.slot] ?? [:], mirroredPhones: mirrored)
    }
    return out
  }

  /// Some Wii Remote aims with the Siri Remote's gyro: the app integrates its rotation into the
  /// pointer (`RemotePointerBinding`).
  var siriRemoteAimsByGyro: Bool {
    sources.contains { $0[.pointer].source == SourceDevice.siriRemoteID && $0[.pointer].pointerStyle == .gyro }
  }
}
