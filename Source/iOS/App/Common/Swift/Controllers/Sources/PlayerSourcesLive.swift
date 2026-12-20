// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import GameController
import UIKit

/// The live inputs of the source model: connected pads and phones, the Siri Remote's motion, the
/// stored choices. With `LiveControllerHubReader` (which supplies the bound devices and the pads),
/// the only source code that reads `GCController`.
///
/// **For the phone link (project 2):**
/// - `ControllerManager.setPhoneRole(_:pid:)` makes a phone a player or attaches it to one.
/// - `setSourceChoice(_:role:wiimote:)` picks which roles it feeds: `.source(id: phone.qualifier,
///   style: nil)`, `.off`, or `.automatic` (an attached phone is the automatic pointer and Remote
///   motion of a pad without them).
/// - `setMirrorsButtons(_:pid:)` is Mirror buttons.
/// - `setPhonePointerStyle(_:pid:)` records the style the phone reports, for the Pointer row's label.
/// - `snapshot()` is what the TV shows: every Wii Remote's sources, the phones and their roles.
@MainActor
enum PlayerSourcesLive {
  /// What the last `refresh()` could not write: rows holding the user's own binding.
  private(set) static var lastReport = SourceBindingReport()
  #if targetEnvironment(macCatalyst)
  private(set) static var mouseControllerID: Int?
  #endif
  /// The pointer style each phone reports, by `pid`. Not persisted: the phone says it again.
  private static var phonePointerStyles: [String: PointerStyle] = [:]

  /// A connected menu remote (the Siri Remote) reports a gyroscope. Unverified on hardware: the
  /// second-generation Siri Remote is expected to report none, so its gyro is offered only when
  /// this is true at runtime.
  static func remoteHasMotion() -> Bool {
    #if DEBUG
    if let fake = FakePointerCapabilities.current { return fake.siriRemoteHasMotion }
    #endif
    return GCController.controllers().contains { $0.isMenuRemote && $0.motion?.hasRotationRate == true }
  }

  /// "iPhone" / "iPad" / "Apple TV".
  static var deviceModel: String { PointerMode.usesMouse ? PlayerScreenModelBuilder.localDeviceTitle : UIDevice.current.model }

  /// Everything read now.
  static func snapshot() -> PlayerSourcesSnapshot {
    let reader = LiveControllerHubReader()
    var slotDevices: [Int: String] = [:]
    for wiimote in PlayerSourcesResolver.slots { slotDevices[wiimote] = reader.boundQualifier(forWiimote: wiimote) }
    return snapshot(slotDevices: slotDevices, pads: reader.connectedPads())
  }

  /// `slotDevices`: 1-based Wii Remote to its bound device ("" while off), as the hub's reader
  /// reports it.
  static func snapshot(slotDevices: [Int: String], pads: [ConnectedPadState]) -> PlayerSourcesSnapshot {
    let remotes = Set(pads.filter(\.isMenuRemote).map(\.qualifier))
    // The stand-in devices of the debug fake are not in the core's list.
    let standIn = standInDevices(pads: pads)
    let real = (TVControllerMappingBridge.allQualifiedDevices() as [String]).filter { !remotes.contains($0) }
    let connected = real + standIn.qualifiers.filter { !real.contains($0) }
    let realPhones = ControllerStateStore.phoneDevices(connected: real)
    let phones = realPhones + (standIn.phone.map { [$0.device] } ?? [])
    var roles = PhoneRoleStore().roles()
    if let phone = standIn.phone { roles[phone.device.pid] = phone.role }
    let absoluteTouch = Set(realPhones.map(\.qualifier).filter(hasAbsoluteTouch)).union(standIn.phone.map { [$0.device.qualifier] } ?? [])
    let gamePads = pads.filter { !$0.isMenuRemote }.map {
      PadSensors(
        qualifier: $0.qualifier, name: $0.name, hasGyro: $0.hasGyro, hasAccelerometer: $0.hasAccelerometer,
        hasTouchpad: $0.hasTouchpad)
    }
    let usesMouse = PointerMode.usesMouse
    let devices = SourceDeviceCatalog.devices(.init(
      pads: gamePads, connected: connected, phones: phones, absoluteTouchPhones: absoluteTouch,
      hasSiriRemote: !remotes.isEmpty, siriRemoteHasGyro: remoteHasMotion(), platform: .current, deviceModel: deviceModel, usesMouse: usesMouse))
    let roleStore = PhoneRoleStore()
    let styles = Dictionary(
      phones.compactMap { phone in phonePointerStyles[phone.pid].map { (phone.qualifier, $0) } }) { first, _ in first }
    var input = PlayerSourcesResolver.Input(
      slotDevices: slotDevices, devices: devices,
      attachedPhones: PhoneAttachments.effective(
        phones: phones, roles: roles, slotDevices: slotDevices, connected: Set(connected), usesDesktopInput: usesMouse),
      choices: SourceChoiceStore().choices(), platform: .current,
      touchscreenStyle: PointerStyle(PointerModeController.shared.gameplayMode), phoneStyles: styles)
    if usesMouse {
      input.mouseDeviceID = PlayerSourcesResolver.slots.compactMap { slotDevices[$0] }
        .first { $0.hasSuffix(SourceDeviceCatalog.touchscreenSuffix) }
        ?? "iOS/\(ControllerManager.touchscreenWiimoteIdBase)/Touchscreen"
    }
    return PlayerSourcesSnapshot(
      input: input, phones: phones, phoneRoles: roles,
      unmirroredPhones: Set(phones.map(\.pid).filter { !roleStore.mirrorsButtons(pid: $0) }), report: lastReport)
  }

  /// `-ICubeFakePointerCapabilities` (DEBUG): the stand-in pads' and phone's qualifiers, and the phone.
  private static func standInDevices(pads: [ConnectedPadState]) -> (qualifiers: [String], phone: (device: PhoneDevice, role: PhoneRole)?) {
    #if DEBUG
    if let fake = FakePointerCapabilities.current {
      let phone = fake.phone
      return (pads.filter { !$0.isMenuRemote }.map(\.qualifier) + (phone.map { [$0.device.qualifier] } ?? []), phone)
    }
    #endif
    return ([], nil)
  }

  /// The core's device for this phone has the absolute touch inputs (a core built since project 1).
  private static func hasAbsoluteTouch(_ qualifier: String) -> Bool {
    (TVControllerMappingBridge.inputs(forQualifiedDevice: qualifier) as [String])
      .contains(SourceDeviceCatalog.absoluteTouchInput)
  }

  // MARK: Apply

  /// Resolves every Wii Remote's sources and writes them into the mappings. Must run after
  /// anything that loads a Wii Remote's profile (a load puts the profile's own rows back):
  /// `ControllerManager.reconcile` (which every assign and profile load ends with) and
  /// `prepareForBoot` call it, as does every change made here.
  static func refresh() {
    let current = snapshot()
    #if DEBUG
    // The stand-in devices are in no mapping: nothing to write.
    let writes = FakePointerCapabilities.current == nil
    #else
    let writes = true
    #endif
    if writes {
      lastReport = SourceBindingReconciler(writer: LiveSourceBindingWriter())
        .reconcile(plans: current.plans(), slotDevices: current.input.slotDevices)
    }
    #if targetEnvironment(macCatalyst)
    let mouse = current.input.mouseDeviceID
    mouseControllerID = mouse.flatMap { id in
      current.sources.contains { $0[.pointer].source == id }
        ? ControllerManager.touchscreenDeviceId(fromQualifier: id) : nil
    }
    #endif
    RemotePointerBinding.shared.setActive(current.siriRemoteAimsByGyro)
  }

  /// `refresh()`, now when on the main thread, else queued there.
  nonisolated static func refreshOnMain() {
    if Thread.isMainThread {
      MainActor.assumeIsolated { refresh() }
    } else {
      DispatchQueue.main.async { MainActor.assumeIsolated { refresh() } }
    }
  }

  // MARK: Changes

  /// The user's (or a phone's) pick for one Wii Remote and role.
  static func setSourceChoice(_ choice: SourceChoice, role: InputRole, wiimote: Int) {
    SourceChoiceStore().set(choice, slot: wiimote, role: role)
    changed()
  }

  /// Mirror buttons: an attached phone's on-screen buttons act for its player.
  static func setMirrorsButtons(_ enabled: Bool, pid: String) {
    PhoneRoleStore().setMirrorsButtons(enabled, pid: pid)
    changed()
  }

  /// The pointer style a phone reports (project 2's `phoneState`); nil forgets it.
  static func setPhonePointerStyle(_ style: PointerStyle?, pid: String) {
    guard phonePointerStyles[pid] != style else { return }
    phonePointerStyles[pid] = style
    NotificationCenter.default.post(name: ControllerManager.assignmentsChanged, object: nil)
  }

  private static func changed() {
    refresh()
    NotificationCenter.default.post(name: ControllerManager.assignmentsChanged, object: nil)
  }
}

extension PointerStyle {
  init(_ mode: PointerMode) {
    switch mode {
    case .gyro: self = .gyro
    case .touchFollow: self = .touchFollow
    case .touchDrag: self = .touchDrag
    }
  }
}
