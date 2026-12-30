// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import XCTest

@testable import iCube

/// Covers `ControllerHubModelBuilder` (controller hub spec, "Controllers hub"): rows per system,
/// "Show All Ports" collapsing, platform differences. Pure: every action is a recorded closure,
/// every destination an `EmptyView`, as in `PauseMenuModelBuilderTests`.
final class ControllerHubModelBuilderTests: XCTestCase {
  private static let xbox = "MFi/0/Xbox Wireless Controller"
  private static let touch = "iOS/4/Touchscreen"

  private func actions(
    toggleShowAllPorts: @escaping () -> Void = {},
    setOverlayVisible: @escaping (Bool) -> Void = { _ in },
    setOnScreenController: @escaping (OnScreenController) -> Void = { _ in },
    setOverlayOpacity: @escaping (Float) -> Void = { _ in },
    editLayout: @escaping () -> Void = {},
    editIRArea: @escaping () -> Void = {},
    identifyPad: @escaping (String) -> Void = { _ in },
    setDevice: @escaping (PlayerState, PlayerDeviceChoice) -> Void = { _, _ in },
    setPlaysAs: @escaping (PlayerState, PlaysAs) -> Void = { _, _ in },
    setPointerMode: @escaping (PointerMode) -> Void = { _ in },
    setMotionPointer: @escaping (PlayerState, Bool) -> Void = { _, _ in },
    setBackgroundInput: @escaping (Bool) -> Void = { _ in },
    setRumbleDestination: @escaping (RumbleDestination) -> Void = { _ in },
    setConnectTakesPlayer1: @escaping (Bool) -> Void = { _ in },
    testRumble: @escaping () -> Void = {},
    setTouchOverlayProgrammatic: @escaping (Bool) -> Void = { _ in },
    resetOverlayLayouts: @escaping () -> Void = {},
    setSourceChoice: @escaping (Int, InputRole, SourceChoice) -> Void = { _, _, _ in },
    setPhoneRole: @escaping (String, PhoneRole) -> Void = { _, _ in },
    connectPhone: @escaping (String) -> Void = { _ in }
  ) -> ControllerHubActions {
    ControllerHubActions(
      playerDestination: { _ in AnyView(EmptyView()) },
      toggleShowAllPorts: toggleShowAllPorts,
      setOverlayVisible: setOverlayVisible,
      setOnScreenController: setOnScreenController,
      setOverlayOpacity: setOverlayOpacity,
      editLayout: editLayout,
      editIRArea: editIRArea,
      skinsDestination: { AnyView(EmptyView()) },
      identifyPad: identifyPad,
      dsuDestination: { AnyView(EmptyView()) },
      setDevice: setDevice,
      setPlaysAs: setPlaysAs,
      setPointerMode: setPointerMode,
      setMotionPointer: setMotionPointer,
      setBackgroundInput: setBackgroundInput,
      setRumbleDestination: setRumbleDestination,
      setConnectTakesPlayer1: setConnectTakesPlayer1,
      testRumble: testRumble,
      setTouchOverlayProgrammatic: setTouchOverlayProgrammatic,
      resetOverlayLayouts: resetOverlayLayouts,
      lightsDestination: { AnyView(EmptyView()) },
      setSourceChoice: setSourceChoice,
      setPhoneRole: setPhoneRole,
      connectPhone: connectPhone)
  }

  /// Every port of `system`; `bound` maps a player id ("gc-1", "wii-2") to its device qualifier.
  private func state(
    system: ControllerSetupSystem,
    bound: [String: String] = [:],
    wiiExtension: [Int: Int] = [:],
    showAllPorts: Bool = false,
    pads: [ConnectedPadState] = [],
    isGameRunning: Bool = true,
    isPinned: Set<String> = [],
    pending: PendingHubChanges = PendingHubChanges(),
    phones: [HubPhone] = []
  ) -> ControllerHubState {
    var hub = ControllerHubState.empty(system: system)
    hub.players = ControllerHubState.slots(for: system).map { slot in
      let id = (slot.kind == .gameCube ? "gc-" : "wii-") + String(slot.port)
      return PlayerState(
        kind: slot.kind, port: slot.port, deviceQualifier: bound[id] ?? "",
        wiiExtension: slot.kind == .wiiRemote ? (wiiExtension[slot.port] ?? 0) : 0, isSideways: false,
        isPinned: isPinned.contains(id))
    }
    hub.showAllPorts = showAllPorts
    hub.pads = pads
    hub.isGameRunning = isGameRunning
    hub.pending = pending
    hub.phones = phones
    return hub
  }

  private func make(
    _ state: ControllerHubState, _ actions: ControllerHubActions? = nil, platform: PlatformKind = .ios, page: ControllerHubPage = .root
  ) -> MenuModel {
    ControllerHubModelBuilder.make(state: state, actions: actions ?? self.actions(), platform: platform, page: page)
  }

  /// The Touch Controls page (pushed from the root's On-Screen Controls section).
  private func touch(_ state: ControllerHubState, _ actions: ControllerHubActions? = nil, platform: PlatformKind = .ios) -> MenuModel {
    make(state, actions, platform: platform, page: .touchControls)
  }

  /// Every row of the per-player sections and the Show All Ports section, in order.
  private func players(_ model: MenuModel) -> [String] {
    model.sections.filter { $0.id.hasPrefix("player-") || $0.id == "ports" }.flatMap { $0.items.map(\.id) }
  }

  private func ids(_ model: MenuModel, section id: String) -> [String] {
    model.sections.first { $0.id == id }?.items.map(\.id) ?? []
  }

  private func run(_ item: MenuItem?) {
    guard let item, case .action(let action) = item.role else { return XCTFail("not an action row") }
    action()
  }

  // MARK: Sections per platform

  func test_iOS_sectionOrder() {
    XCTAssertEqual(
      make(state(system: .gamecube, bound: ["gc-1": Self.xbox])).sections.map(\.id),
      ["on-screen", "player-gc-1", "ports", "devices", "motion", "help"])
  }

  func test_tvOS_hasNoTouchControls() {
    XCTAssertEqual(make(state(system: .gamecube), platform: .tvos).sections.map(\.id), ["ports", "devices", "motion", "help"])
    XCTAssertTrue(touch(state(system: .gamecube), platform: .tvos).sections.isEmpty)
  }

  // MARK: Phones

  func test_hub_listsAdvertisingPhones_withTheirState() {
    var connected: [String] = []
    let phones = [HubPhone(pid: "A", name: "Joe's iPhone", isAdded: false), HubPhone(pid: "B", name: "Ann's iPhone", isAdded: true)]
    let model = make(state(system: .wii, phones: phones), actions(connectPhone: { connected.append($0) }), platform: .tvos)
    XCTAssertEqual(model.sections.map(\.id), ["ports", "devices", "phones", "motion", "help"])
    XCTAssertEqual(model.sections.first { $0.id == "phones" }?.header, "Phones")
    XCTAssertEqual(ids(model, section: "phones"), ["phone-A", "phone-B"])
    XCTAssertEqual(model.item(id: "phone-A")?.title, "Joe's iPhone")
    XCTAssertEqual(model.item(id: "phone-A")?.badge, "Connect")
    XCTAssertEqual(model.item(id: "phone-B")?.badge, "Added")
    run(model.item(id: "phone-A"))
    run(model.item(id: "phone-B"))
    XCTAssertEqual(connected, ["A"], "an added phone already has its row: its row adds nothing again")
    XCTAssertTrue(model.item(id: "phone-B")?.isEnabled ?? false, "tvOS focus must reach it")
  }

  func test_hub_hasNoPhonesSection_whenNoneAdvertise() {
    XCTAssertFalse(make(state(system: .wii), platform: .tvos).sections.contains { $0.id == "phones" })
  }

  // MARK: Players

  func test_slots_followTheSystem() {
    func ids(_ system: ControllerSetupSystem) -> [String] {
      ControllerHubState.slots(for: system).map { ($0.kind == .gameCube ? "gc-" : "wii-") + String($0.port) }
    }
    XCTAssertEqual(ids(.gamecube), ["gc-1", "gc-2", "gc-3", "gc-4"])
    XCTAssertEqual(ids(.wii), ["wii-1", "wii-2", "wii-3", "wii-4"])
    XCTAssertEqual(ids(.both), ["gc-1", "gc-2", "gc-3", "gc-4", "wii-1", "wii-2", "wii-3", "wii-4"])
    XCTAssertEqual(ids(.wiiAndGameCube), ["wii-1", "wii-2", "wii-3", "wii-4", "gc-1", "gc-2", "gc-3", "gc-4"])
  }

  func test_unboundPorts_collapseUnderShowAllPorts() {
    let model = make(state(system: .gamecube, bound: ["gc-1": Self.xbox]))
    XCTAssertEqual(players(model), ["gc-1-device", "gc-1", "show-all-ports"])
    XCTAssertEqual(model.sections.first { $0.id == "player-gc-1" }?.header, "Player 1", "each player is its own titled section")
    XCTAssertEqual(model.item(id: "show-all-ports")?.title, "Show All Ports")
    XCTAssertEqual(model.item(id: "show-all-ports")?.badge, "3")
  }

  func test_showAllPorts_listsEveryPortInTheRunningGamesOrder() {
    let model = make(state(system: .wiiAndGameCube, bound: ["wii-1": Self.touch], showAllPorts: true))
    XCTAssertEqual(
      players(model),
      ["wii-1-device", "wii-1-plays-as", "wii-1-pointer", "wii-1",
       "wii-2-device", "wii-2", "wii-3-device", "wii-3", "wii-4-device", "wii-4",
       "gc-1-device", "gc-1", "gc-2-device", "gc-2", "gc-3-device", "gc-3", "gc-4-device", "gc-4", "show-all-ports"])
    XCTAssertEqual(model.item(id: "show-all-ports")?.title, "Hide Unused Ports")
    XCTAssertNil(model.item(id: "show-all-ports")?.badge)
  }

  func test_everyPortBound_hasNoShowAllRow() {
    let all = Dictionary(uniqueKeysWithValues: (1 ... 4).map { ("gc-\($0)", Self.xbox) })
    XCTAssertEqual(
      players(make(state(system: .gamecube, bound: all))),
      (1 ... 4).flatMap { ["gc-\($0)-device", "gc-\($0)"] }, "a GameCube title has no Plays as row, and no Show All Ports")
  }

  func test_nothingBound_leavesOnlyShowAllPorts() {
    XCTAssertEqual(players(make(state(system: .both))), ["show-all-ports"])
  }

  func test_showAllRow_runsItsAction() {
    var toggled = false
    let model = make(state(system: .gamecube), actions(toggleShowAllPorts: { toggled = true }))
    run(model.item(id: "show-all-ports"))
    XCTAssertTrue(toggled)
  }

  func test_playerRow_boundToAPadThatIsGone_saysDisconnected() {
    let model = make(state(system: .gamecube, bound: ["gc-2": "MFi/1/DualSense Wireless Controller"]))
    XCTAssertEqual(model.item(id: "gc-2-device")?.currentValueTitle, "DualSense Wireless Controller (Disconnected)")
  }

  /// A DSU device is never a GCController, so it is never in the pad list; the hub must name it,
  /// not call it disconnected (the player screen's rule, decision 11).
  func test_playerRow_boundToADSUDevice_namesIt() {
    let model = make(state(system: .gamecube, bound: ["gc-2": "DSUClient/0/Pad C"]))
    XCTAssertEqual(model.item(id: "gc-2-device")?.currentValueTitle, "Pad C")
  }

  func test_playerRow_pushesThePlayerScreen() {
    let model = make(state(system: .gamecube, bound: ["gc-1": Self.xbox]))
    guard case .destination = model.item(id: "gc-1")?.role else { return XCTFail("a player row must push") }
  }

  // MARK: Player groups

  func test_playerGroup_titleDevicePlaysAs_andPointerOnATouchscreenWiiRow() {
    let model = make(state(system: .wiiAndGameCube, bound: ["wii-1": Self.touch, "gc-2": Self.xbox], wiiExtension: [1: 1],
                           pads: [ConnectedPadState(qualifier: Self.xbox, name: "Xbox", batteryPercent: nil, isCharging: false, playerLabel: nil)]))
    XCTAssertEqual(players(model), ["wii-1-device", "wii-1-plays-as", "wii-1-pointer", "wii-1", "gc-2-device", "gc-2-plays-as", "gc-2", "show-all-ports"])
    XCTAssertEqual(model.sections.first { $0.id == "player-wii-1" }?.header, "Wii Remote 1")
    XCTAssertEqual(model.sections.first { $0.id == "player-gc-2" }?.header, "Player 2")
    XCTAssertEqual(model.item(id: "wii-1")?.title, "Buttons, Profiles & Motion…", "the section names the player; its last row opens the rest")
    XCTAssertEqual(model.item(id: "wii-1-plays-as")?.currentValueTitle, "Wii Remote + Nunchuk")
    XCTAssertEqual(model.item(id: "wii-1-device")?.currentValueTitle, "Touchscreen")
    XCTAssertEqual(model.item(id: "gc-2-device")?.currentValueTitle, "Xbox")
    XCTAssertEqual(model.item(id: "gc-2-plays-as")?.currentValueTitle, "GameCube Controller")
  }

  func test_unboundPorts_underShowAllPorts_getOnlyTitleAndDevice() {
    let model = make(state(system: .wiiAndGameCube, bound: ["wii-1": Self.touch], showAllPorts: true))
    let players = players(model)
    for unbound in ["wii-2", "wii-3", "wii-4", "gc-1", "gc-2", "gc-3", "gc-4"] {
      XCTAssertTrue(players.contains(unbound))
      XCTAssertTrue(players.contains("\(unbound)-device"))
      XCTAssertFalse(players.contains("\(unbound)-plays-as"), unbound)
      XCTAssertFalse(players.contains("\(unbound)-pointer"), unbound)
    }
    XCTAssertEqual(model.item(id: "wii-2-device")?.currentValueTitle, "None")
  }

  func test_playsAs_gameCubeTitle_hasNoPlaysAsRow() {
    let model = make(state(system: .gamecube, bound: ["gc-1": Self.xbox]))
    XCTAssertEqual(players(model), ["gc-1-device", "gc-1", "show-all-ports"])
  }

  func test_playsAs_wiiOnlyTitle_hasNoGameCubeOption() {
    guard case .cycle(let options, _)? = make(state(system: .wii, bound: ["wii-1": Self.touch])).item(id: "wii-1-plays-as")?.role else { return XCTFail("cycle") }
    XCTAssertEqual(options.map(\.0), ["Wii Remote", "Wii Remote + Nunchuk", "Wii Remote + Classic Controller", "Sideways Wii Remote"])
  }

  func test_playsAs_cycleWritesThroughTheAction() {
    var chosen: (String, PlaysAs)?
    let model = make(state(system: .wiiAndGameCube, bound: ["wii-1": Self.touch]), actions(setPlaysAs: { chosen = ($0.id, $1) }))
    guard case .cycle(let options, let selection)? = model.item(id: "wii-1-plays-as")?.role else { return XCTFail("cycle") }
    XCTAssertEqual(options.map(\.0), ["Wii Remote", "Wii Remote + Nunchuk", "Wii Remote + Classic Controller", "Sideways Wii Remote", "GameCube Controller"])
    selection.wrappedValue = AnyHashable(PlaysAs.gameCube)
    XCTAssertEqual(chosen?.0, "wii-1")
    XCTAssertEqual(chosen?.1, .gameCube)
  }

  func test_pendingChoices_areShownAtOnce_whileTheGroupStaysPut() {
    var pending = PendingHubChanges()
    pending.playsAs["wii-1"] = .gameCube
    pending.devices["wii-1"] = .noDevice
    let model = make(state(system: .wiiAndGameCube, bound: ["wii-1": Self.touch], pending: pending))
    XCTAssertEqual(model.item(id: "wii-1-plays-as")?.currentValueTitle, "GameCube Controller")
    XCTAssertEqual(model.item(id: "wii-1-device")?.currentValueTitle, "None")
    XCTAssertEqual(model.sections.first { $0.id == "player-wii-1" }?.header, "Wii Remote 1", "the section stays put until the change is committed")
    XCTAssertNotNil(model.item(id: "wii-1-plays-as"), "the row keeps its id until the change is committed")
  }

  func test_device_cycleOffersNoneTouchscreenAndPads_andAutoOnAPinnedPort_andWritesTheChoice() {
    var chosen: (String, PlayerDeviceChoice)?
    let pads = [ConnectedPadState(qualifier: Self.xbox, name: "Xbox", batteryPercent: nil, isCharging: false, playerLabel: nil)]
    let hub = state(system: .gamecube, bound: ["gc-1": Self.xbox], pads: pads, isPinned: ["gc-1"])
    let model = make(hub, actions(setDevice: { chosen = ($0.id, $1) }))
    guard case .cycle(let options, let selection)? = model.item(id: "gc-1-device")?.role else { return XCTFail("cycle") }
    XCTAssertEqual(options.map(\.0), ["Auto", "None", "Touchscreen", "Xbox"])
    selection.wrappedValue = AnyHashable(PlayerDeviceChoice.touchscreen)
    XCTAssertEqual(chosen?.0, "gc-1")
    XCTAssertEqual(chosen?.1, .touchscreen)
    guard case .cycle(let tvOptions, _)? = make(hub, platform: .tvos).item(id: "gc-1-device")?.role else { return XCTFail("cycle") }
    XCTAssertEqual(tvOptions.map(\.0), ["Auto", "None", "Xbox"], "no touchscreen on tvOS")
    XCTAssertEqual(model.item(id: "gc-1-device")?.description, PlayerScreenHelp.devicePinned, "a pinned port explains itself")
  }

  func test_pointerRow_touchscreenWii_cyclesPointerMode_gyroPad_togglesMotion_padWithoutGyro_none() {
    var mode: PointerMode?
    var motion: (String, Bool)?
    var hub = state(system: .wiiAndGameCube, bound: ["wii-1": Self.touch, "wii-2": Self.xbox, "wii-3": "MFi/1/Plain Pad"],
                    pads: [ConnectedPadState(qualifier: Self.xbox, name: "Xbox", batteryPercent: nil, isCharging: false, playerLabel: nil, hasGyro: true),
                           ConnectedPadState(qualifier: "MFi/1/Plain Pad", name: "Plain", batteryPercent: nil, isCharging: false, playerLabel: nil)])
    hub.pointerMode = .gyro
    hub.pointerIsThisGameOnly = true
    var fixture = InputsFixture()
    fixture.platform = .ios
    fixture.slotDevices = [1: Self.touch, 2: Self.xbox, 3: "MFi/1/Plain Pad"]
    fixture.pads = [
      PadSensors(qualifier: Self.xbox, name: "Xbox", hasGyro: true, hasAccelerometer: true),
      PadSensors(qualifier: "MFi/1/Plain Pad", name: "Plain"),
    ]
    fixture.connectedPads = [Self.xbox, "MFi/1/Plain Pad"]
    fixture.touchscreenStyle = .gyro
    hub.inputs = fixture.hubInputs
    let model = make(hub, actions(setPointerMode: { mode = $0 }, setMotionPointer: { motion = ($0.id, $1) }))
    guard case .cycle(let options, let selection)? = model.item(id: "wii-1-pointer")?.role else { return XCTFail("cycle") }
    XCTAssertEqual(options.map(\.0), ["Touch – Follow", "Touch – Drag", "Gyro"])
    XCTAssertEqual(model.item(id: "wii-1-pointer")?.badge, "This game", "a per-game override shows on the cycle row")
    XCTAssertNil(model.item(id: "wii-1-pointer-source"), "the mode row is the on-screen controls' choice")
    selection.wrappedValue = AnyHashable(PointerMode.touchDrag)
    XCTAssertEqual(mode, .touchDrag)
    // Wii Remotes 2-4 get the same rows as Wii Remote 1: the source, then the gyro pad's motion switch.
    XCTAssertEqual(model.item(id: "wii-2-pointer-source")?.subtitle, "Xbox gyro")
    guard case .toggle(let binding)? = model.item(id: "wii-2-pointer")?.role else { return XCTFail("toggle") }
    XCTAssertEqual(model.item(id: "wii-2-pointer")?.title, "Aim with Controller Motion")
    binding.wrappedValue = true
    XCTAssertEqual(motion?.0, "wii-2")
    XCTAssertEqual(motion?.1, true)
    XCTAssertNil(model.item(id: "wii-3-pointer"), "no gyro, no motion switch")
    XCTAssertEqual(model.item(id: "wii-3-pointer-source")?.badge, "No pointer")
    XCTAssertNil(make(hub, platform: .tvos).item(id: "wii-1-pointer"), "no touchscreen pointer on tvOS")
  }

  /// A hub whose reader supplies no sources (a reader that predates them) has no pointer rows for a pad.
  func test_pointerRows_withoutInputs_areAbsent() {
    let hub = state(system: .wiiAndGameCube, bound: ["wii-1": Self.xbox],
                    pads: [ConnectedPadState(qualifier: Self.xbox, name: "Xbox", batteryPercent: nil, isCharging: false, playerLabel: nil, hasGyro: true)])
    let model = make(hub, platform: .tvos)
    XCTAssertEqual(players(model), ["wii-1-device", "wii-1-plays-as", "wii-1", "show-all-ports"])
  }

  // MARK: Inputs (every Wii Remote)

  private static let xboxPad = ConnectedPadState(qualifier: xbox, name: "Xbox", batteryPercent: nil, isCharging: false, playerLabel: nil)

  private func inputsFixture() -> InputsFixture {
    var fixture = InputsFixture()
    fixture.slotDevices = [1: Self.xbox]
    fixture.pads = [PadSensors(qualifier: Self.xbox, name: "Xbox")]
    fixture.connectedPads = [Self.xbox]
    return fixture
  }

  /// A plain pad on tvOS with a Siri Remote that reports rotation: the Pointer row says the remote
  /// aims, with Automatic, Off and the remote to pick from.
  func test_tvOS_plainPad_pointerIsTheSiriRemote() {
    var picked: [String] = []
    var hub = state(system: .wiiAndGameCube, bound: ["wii-1": Self.xbox], pads: [Self.xboxPad])
    var fixture = inputsFixture()
    fixture.siriRemote = true
    fixture.siriRemoteHasGyro = true
    hub.inputs = fixture.hubInputs
    let model = make(hub, actions(setSourceChoice: { picked.append("\($0) \($1) \($2)") }), platform: .tvos)
    XCTAssertEqual(players(model), ["wii-1-device", "wii-1-plays-as", "wii-1-pointer-source", "wii-1", "show-all-ports"])
    let row = model.item(id: "wii-1-pointer-source")
    XCTAssertEqual(row?.title, "Pointer")
    XCTAssertEqual(row?.subtitle, "Siri Remote")
    guard case .cycle(let options, let selection)? = row?.role else { return XCTFail("cycle") }
    XCTAssertEqual(options.map(\.0), ["Automatic", "Off", "Siri Remote"])
    XCTAssertEqual(selection.wrappedValue, AnyHashable(SourceChoice.automatic))
    selection.wrappedValue = AnyHashable(SourceChoice.source(id: SourceDevice.siriRemoteID, style: .gyro))
    selection.wrappedValue = AnyHashable(SourceChoice.off)
    XCTAssertEqual(picked.count, 2)
    XCTAssertTrue(picked.allSatisfy { $0.hasPrefix("1 pointer ") })
  }

  /// A gyro pad: the source row names the pad's gyro, and only then is the motion switch shown.
  func test_tvOS_gyroPad_showsTheSourceAndTheMotionSwitch() {
    let ds = "MFi/0/DualSense"
    var hub = state(system: .wiiAndGameCube, bound: ["wii-1": ds],
                    pads: [ConnectedPadState(qualifier: ds, name: "DualSense", batteryPercent: nil, isCharging: false, playerLabel: nil,
                                             hasGyro: true)])
    var fixture = InputsFixture()
    fixture.slotDevices = [1: ds]
    fixture.pads = [PadSensors(qualifier: ds, name: "DualSense", hasGyro: true, hasAccelerometer: true)]
    fixture.connectedPads = [ds]
    hub.inputs = fixture.hubInputs
    let model = make(hub, platform: .tvos)
    XCTAssertEqual(model.item(id: "wii-1-pointer-source")?.subtitle, "DualSense gyro")
    guard case .toggle? = model.item(id: "wii-1-pointer")?.role else { return XCTFail("motion switch") }
    XCTAssertEqual(model.item(id: "wii-1-pointer")?.title, "Aim with Controller Motion")
  }

  /// Nothing can aim: an enabled no-op row (tvOS focus must reach it) that says what would.
  func test_noPointer_explainsItself() {
    var hub = state(system: .wiiAndGameCube, bound: ["wii-1": Self.xbox], pads: [Self.xboxPad])
    hub.inputs = inputsFixture().hubInputs
    let row = make(hub, platform: .tvos).item(id: "wii-1-pointer-source")
    XCTAssertEqual(row?.badge, "No pointer")
    XCTAssertEqual(row?.subtitle, "Pair an iPhone or connect a controller with motion.")
    XCTAssertEqual(row?.isEnabled, true)
    guard case .action? = row?.role else { return XCTFail("no-op action") }
    XCTAssertNil(make(hub, platform: .tvos).item(id: "wii-1-pointer"))
  }

  /// An attached phone is listed under its player, not as one, and can be made its own player there.
  func test_tvOS_anAttachedPhone_isListedUnderItsPlayer() {
    var roles: [String] = []
    var hub = state(system: .wiiAndGameCube, bound: ["wii-1": Self.xbox], pads: [Self.xboxPad])
    var fixture = inputsFixture()
    fixture.phones = [InputsFixture.joe]
    fixture.attached = [InputsFixture.joe.qualifier: 1]
    fixture.phoneStyles = [InputsFixture.joe.qualifier: .touchDrag]
    hub.inputs = fixture.hubInputs
    let model = make(hub, actions(setPhoneRole: { roles.append("\($0) \($1)") }), platform: .tvos)
    XCTAssertEqual(
      players(model),
      ["wii-1-device", "wii-1-plays-as", "wii-1-pointer-source", "wii-1-phone-pid-joe", "wii-1", "show-all-ports"])
    XCTAssertEqual(model.item(id: "wii-1-pointer-source")?.subtitle, "Joe's iPhone · Touch – Drag")
    let row = model.item(id: "wii-1-phone-pid-joe")
    XCTAssertEqual(row?.title, "Joe's iPhone")
    guard case .cycle(let options, let selection)? = row?.role else { return XCTFail("cycle") }
    XCTAssertEqual(options.map(\.0), ["Its own player", "Attached to Wii Remote 1"])
    XCTAssertEqual(selection.wrappedValue, AnyHashable(PhoneRole.attached(toWiimote: 1)))
    selection.wrappedValue = AnyHashable(PhoneRole.player(wiimote: nil))
    XCTAssertEqual(roles.count, 1)
    XCTAssertTrue(roles.first?.hasPrefix("pid-joe ") == true)
  }

  /// The iOS touchscreen keeps its Follow / Drag / Gyro cycle, labelled with the source it gives.
  func test_iOS_wiiRemote1_touchscreen_keepsTheModeCycle_labelled() {
    var hub = state(system: .wiiAndGameCube, bound: ["wii-1": Self.touch])
    hub.pointerMode = .touchDrag
    var fixture = InputsFixture()
    fixture.platform = .ios
    fixture.slotDevices = [1: Self.touch]
    fixture.connectedPads = []
    fixture.touchscreenStyle = .touchDrag
    hub.inputs = fixture.hubInputs
    let model = make(hub)
    XCTAssertEqual(model.item(id: "wii-1-pointer")?.subtitle, "Pointer: Touch (Drag)")
    XCTAssertNil(model.item(id: "wii-1-pointer-source"))
  }

  /// One row replaces Layout, the touchscreen player's Plays as and freeing the port between them.
  func test_onScreenController_offersAutoAndEveryControllerOfTheSystem() throws {
    let model = make(state(system: .wiiAndGameCube, bound: ["wii-1": Self.touch], wiiExtension: [1: 1]))
    XCTAssertEqual(ids(model, section: "on-screen"), ["touch-controller", "touch-visible", "touch-settings"])
    let row = try XCTUnwrap(model.item(id: "touch-controller"))
    XCTAssertEqual(row.title, "Controller")
    guard case .cycle(let options, let selection) = row.role else { return XCTFail("cycle") }
    XCTAssertEqual(
      options.map(\.0),
      ["Auto", "Wii Remote", "Wii Remote + Nunchuk", "Wii Remote + Classic Controller", "Sideways Wii Remote", "GameCube Controller"])
    XCTAssertEqual(selection.wrappedValue, AnyHashable(OnScreenController.auto), "the stored overlay mode is Auto")
  }

  func test_onScreenController_readsTheDrawnPad_andWiiRemote1sExtension() {
    var hub = state(system: .wiiAndGameCube, bound: ["wii-1": Self.touch], wiiExtension: [1: 2])
    hub.overlayMode = .wii
    XCTAssertEqual(make(hub).item(id: "touch-controller")?.currentValueTitle, "Wii Remote + Classic Controller")
    hub.overlayMode = .gamecube
    XCTAssertEqual(make(hub).item(id: "touch-controller")?.currentValueTitle, "GameCube Controller")
  }

  func test_onScreenController_writesThroughTheAction_andShowsAPendingChoiceAtOnce() {
    var written: OnScreenController?
    let model = make(state(system: .wiiAndGameCube), actions(setOnScreenController: { written = $0 }))
    guard case .cycle(_, let selection)? = model.item(id: "touch-controller")?.role else { return XCTFail("cycle") }
    selection.wrappedValue = AnyHashable(OnScreenController.fixed(.gameCube))
    XCTAssertEqual(written, .fixed(.gameCube))
    var pending = PendingHubChanges()
    pending.onScreenController = .fixed(.wiiClassic)
    XCTAssertEqual(
      make(state(system: .wiiAndGameCube, pending: pending)).item(id: "touch-controller")?.currentValueTitle,
      "Wii Remote + Classic Controller")
  }

  func test_onScreenController_hiddenInAGameCubeGame_whichHasOneControllerToBe() {
    XCTAssertEqual(ids(make(state(system: .gamecube)), section: "on-screen"), ["touch-visible", "touch-settings"])
    XCTAssertEqual(ids(make(state(system: .both, isGameRunning: false)), section: "on-screen"), ["touch-controller", "touch-settings"])
  }

  func test_touchSettingsRow_pushesTheTouchControlsPage() {
    guard case .destination = make(state(system: .gamecube)).item(id: "touch-settings")?.role else { return XCTFail("must push") }
    XCTAssertEqual(
      ids(touch(state(system: .wii)), section: "touch-controls"),
      ["touch-opacity", "touch-editable", "touch-edit-layout", "touch-edit-ir-area", "touch-skins", "touch-stick-feel", "touch-reset-layouts"])
    XCTAssertNil(make(state(system: .wii)).item(id: "touch-opacity"), "appearance is not on the root page")
  }

  func test_touchControls_toggles_and_resetRun_theirActions() {
    var programmatic: Bool?
    var resets = 0
    let model = touch(state(system: .gamecube), actions(setTouchOverlayProgrammatic: { programmatic = $0 }, resetOverlayLayouts: { resets += 1 }))
    guard case .toggle(let binding)? = model.item(id: "touch-editable")?.role else { return XCTFail("toggle") }
    binding.wrappedValue = false
    XCTAssertEqual(programmatic, false)
    guard case .destructive(let reset)? = model.item(id: "touch-reset-layouts")?.role else { return XCTFail("destructive") }
    reset()
    XCTAssertEqual(resets, 1)
  }

  // MARK: Setup and lights

  /// What is about physical pads sits under the pad list; the DSU source and the sensor test are
  /// their own Motion section.
  func test_padOptions_followThePadList_iOS_and_tvOS() {
    XCTAssertEqual(ids(make(state(system: .gamecube)), section: "devices"), ["no-pads", "takes-player-1", "rumble", "rumble-test", "background-input"])
    XCTAssertEqual(ids(make(state(system: .gamecube), platform: .tvos), section: "devices"), ["no-pads", "background-input"])
    XCTAssertEqual(make(state(system: .gamecube)).sections.first { $0.id == "devices" }?.header, "Controllers")
    for platform in [PlatformKind.ios, .tvos] {
      XCTAssertEqual(
        ids(make(state(system: .gamecube), platform: platform), section: "motion"), ["dsu", ControllerHubModelBuilder.motionTestRowID])
    }
  }

  /// Motion Test pushes its own screen on both platforms, whatever the hub lists.
  func test_motionTest_pushes() {
    for platform in [PlatformKind.ios, .tvos] {
      for system in [ControllerSetupSystem.gamecube, .wii, .both, .wiiAndGameCube] {
        let row = make(state(system: system), platform: platform).item(id: ControllerHubModelBuilder.motionTestRowID)
        XCTAssertEqual(row?.title, "Motion Test…")
        XCTAssertEqual(row?.isEnabled, true)
        guard case .destination? = row?.role else { return XCTFail("Motion Test must push") }
      }
    }
  }

  func test_setup_rowsWriteThroughTheirActions() {
    var log: [String] = []
    let model = make(state(system: .gamecube), actions(
      setBackgroundInput: { log.append("bg \($0)") }, setRumbleDestination: { log.append("rumble \($0)") },
      setConnectTakesPlayer1: { log.append("takes \($0)") }, testRumble: { log.append("test") }))
    guard case .toggle(let background)? = model.item(id: "background-input")?.role,
          case .toggle(let takes)? = model.item(id: "takes-player-1")?.role,
          case .cycle(let options, let rumble)? = model.item(id: "rumble")?.role else { return XCTFail("roles") }
    background.wrappedValue = true
    takes.wrappedValue = false
    XCTAssertEqual(options.map(\.0), ["Device Haptics", "Controller", "Both"])
    XCTAssertEqual(rumble.wrappedValue, AnyHashable(RumbleDestination.controller))
    rumble.wrappedValue = AnyHashable(RumbleDestination.both)
    run(model.item(id: "rumble-test"))
    XCTAssertEqual(log, ["bg true", "takes false", "rumble both", "test"])
  }

  func test_lightsRow_onlyWithALitPad() {
    var pad = ConnectedPadState(qualifier: Self.xbox, name: "Xbox", batteryPercent: nil, isCharging: false, playerLabel: nil)
    XCTAssertFalse(ids(make(state(system: .gamecube, pads: [pad])), section: "devices").contains("lights"))
    pad.hasLight = true
    XCTAssertTrue(ids(make(state(system: .gamecube, pads: [pad])), section: "devices").contains("lights"))
    XCTAssertFalse(ids(make(state(system: .gamecube, pads: [pad]), platform: .tvos), section: "devices").contains("lights"))
  }

  func test_focusRequest_isPassedToTheModel() {
    var hub = state(system: .wiiAndGameCube, bound: ["gc-1": Self.xbox])
    hub.focusRequest = "gc-1-plays-as"
    XCTAssertEqual(make(hub).focusRequest, "gc-1-plays-as")
    XCTAssertNil(make(state(system: .gamecube)).focusRequest)
  }

  // MARK: Touch Controls (iOS)

  func test_showHideRow_onlyWhileAGameRuns() {
    XCTAssertTrue(ids(make(state(system: .gamecube, isGameRunning: true)), section: "on-screen").contains("touch-visible"))
    XCTAssertEqual(ids(make(state(system: .gamecube, isGameRunning: false)), section: "on-screen"), ["touch-settings"])
    XCTAssertEqual(
      ids(touch(state(system: .gamecube, isGameRunning: false)), section: "touch-controls"),
      ["touch-opacity", "touch-editable", "touch-edit-layout", "touch-skins", "touch-stick-feel", "touch-reset-layouts"])
  }

  func test_showHideToggle_writesThroughTheAction() {
    var written: Bool?
    let model = make(state(system: .gamecube), actions(setOverlayVisible: { written = $0 }))
    guard case .toggle(let binding)? = model.item(id: "touch-visible")?.role else { return XCTFail("not a toggle") }
    binding.wrappedValue = true
    XCTAssertEqual(written, true)
  }

  func test_opacityCycle_offersQuarterSteps_andWritesAFraction() {
    var written: Float?
    let model = touch(state(system: .gamecube), actions(setOverlayOpacity: { written = $0 }))
    guard case .cycle(let options, let selection)? = model.item(id: "touch-opacity")?.role else { return XCTFail("not a cycle") }
    XCTAssertEqual(options.map { $0.0 }, ["25%", "50%", "75%", "100%"])
    selection.wrappedValue = AnyHashable(75)
    XCTAssertEqual(written, 0.75)
  }

  func test_opacitySnapsToTheNearestChoice() {
    XCTAssertEqual(ControllerHubState.snappedOpacityPercent(0.5), 50)
    XCTAssertEqual(ControllerHubState.snappedOpacityPercent(0.62), 50)
    XCTAssertEqual(ControllerHubState.snappedOpacityPercent(0.9), 100)
    XCTAssertEqual(ControllerHubState.snappedOpacityPercent(0.0), 25)
    XCTAssertEqual(ControllerHubState.snappedOpacityPercent(1.0), 100)
  }

  /// The editor covers the whole screen (the game's own canvas), so the row runs an action instead of
  /// pushing under the hub's navigation bar.
  func test_editLayout_runsAnAction() {
    for running in [true, false] {
      var asked = 0
      run(touch(state(system: .gamecube, isGameRunning: running), actions(editLayout: { asked += 1 })).item(id: "touch-edit-layout"))
      XCTAssertEqual(asked, 1, "game running: \(running)")
    }
  }

  func test_skins_pushes_nextToEditLayout() {
    let model = touch(state(system: .gamecube))
    guard case .destination = model.item(id: "touch-skins")?.role else {
      return XCTFail("Skins must push, not present")
    }
    let ids = model.sections.first { $0.id == "touch-controls" }?.items.map(\.id) ?? []
    let editLayout = ids.firstIndex(of: "touch-edit-layout")
    XCTAssertNotNil(editLayout)
    XCTAssertEqual(ids.firstIndex(of: "touch-skins"), editLayout.map { $0 + 1 }, "Skins sits right after Edit Layout")
  }

  func test_editIRArea_runsAnAction_rightAfterEditLayout_whenTheSystemHasAPointer() {
    var asked = 0
    let model = touch(state(system: .wiiAndGameCube), actions(editIRArea: { asked += 1 }))
    XCTAssertEqual(
      Array(ids(model, section: "touch-controls").suffix(5)),
      ["touch-edit-layout", "touch-edit-ir-area", "touch-skins", "touch-stick-feel", "touch-reset-layouts"])
    run(model.item(id: "touch-edit-ir-area"))
    XCTAssertEqual(asked, 1)
    XCTAssertNotNil(touch(state(system: .both, isGameRunning: false)).item(id: "touch-edit-ir-area"))
  }

  func test_editIRArea_hiddenInAGameCubeGame() {
    XCTAssertNil(touch(state(system: .gamecube)).item(id: "touch-edit-ir-area"))
  }

  func test_skins_hiddenOnTvOS_andSoIsTheWholeSection() {
    let model = touch(state(system: .gamecube), platform: .tvos)
    XCTAssertNil(model.item(id: "touch-skins"))
    XCTAssertNil(model.sections.first { $0.id == "touch-controls" })
    XCTAssertNil(make(state(system: .gamecube), platform: .tvos).sections.first { $0.id == "on-screen" })
  }

  func test_skins_listedWhenNoGameRuns() {
    XCTAssertNotNil(touch(state(system: .both, isGameRunning: false)).item(id: "touch-skins"))
  }

  // MARK: Connected Devices

  func test_padRow_showsBatteryAndPlayer_andIdentifies() {
    var identified: String?
    let pads = [
      ConnectedPadState(qualifier: Self.xbox, name: "Xbox Wireless Controller", batteryPercent: 80, isCharging: false, playerLabel: "P1"),
      ConnectedPadState(qualifier: "MFi/1/DualSense Wireless Controller", name: "DualSense Wireless Controller", batteryPercent: 40, isCharging: true, playerLabel: nil),
    ]
    let model = make(state(system: .gamecube, pads: pads), actions(identifyPad: { identified = $0 }))
    let xbox = model.item(id: "pad-\(Self.xbox)")
    XCTAssertEqual(xbox?.title, "Xbox Wireless Controller")
    XCTAssertEqual(xbox?.subtitle, "Battery 80%")
    XCTAssertEqual(xbox?.badge, "P1")
    XCTAssertEqual(model.item(id: "pad-MFi/1/DualSense Wireless Controller")?.subtitle, "Battery 40% · Charging")
    run(xbox)
    XCTAssertEqual(identified, Self.xbox)
  }

  func test_noPads_showsADisabledPlaceholder() {
    let model = make(state(system: .gamecube))
    XCTAssertEqual(model.item(id: "no-pads")?.isEnabled, false)
    XCTAssertFalse(model.focusableIDs.contains("no-pads"))
  }

  // MARK: Menu remote (the Siri Remote)

  private static let siriRemote = "MFi/1/Siri Remote"

  private func remote(qualifier: String = siriRemote) -> ConnectedPadState {
    ConnectedPadState(
      qualifier: qualifier, name: "Siri Remote", batteryPercent: nil, isCharging: false, playerLabel: nil, isMenuRemote: true)
  }

  func test_menuRemote_isACaptionRow_notAPad() {
    var identified: String?
    let pads = [ConnectedPadState(qualifier: Self.xbox, name: "Xbox", batteryPercent: nil, isCharging: false, playerLabel: nil), remote()]
    let model = make(state(system: .gamecube, pads: pads), actions(identifyPad: { identified = $0 }), platform: .tvos)
    XCTAssertEqual(ids(model, section: "devices"), ["pad-\(Self.xbox)", "remote-0", "background-input"])
    let row = model.item(id: "remote-0")
    XCTAssertEqual(row?.title, "Siri Remote")
    XCTAssertEqual(row?.subtitle, "Siri Remote — menus and quick actions only")
    XCTAssertEqual(row?.icon, "appletvremote.gen4")
    XCTAssertEqual(row?.isEnabled, false)
    XCTAssertFalse(model.focusableIDs.contains("remote-0"))
    run(row)
    XCTAssertNil(identified, "a remote has no identify action")
  }

  func test_remoteOnly_stillSaysNoControllersConnected() {
    let model = make(state(system: .gamecube, pads: [remote()]), platform: .tvos)
    XCTAssertEqual(ids(model, section: "devices"), ["no-pads", "remote-0", "background-input"])
  }

  /// A remote the ControllerInterface has not enumerated has no qualifier: the ids stay unique.
  func test_remotesWithoutAQualifier_getUniqueIDs() {
    let model = make(state(system: .gamecube, pads: [remote(qualifier: ""), remote(qualifier: "")]), platform: .tvos)
    XCTAssertEqual(ids(model, section: "devices"), ["no-pads", "remote-0", "remote-1", "background-input"])
  }

  func test_menuRemote_isNeverADeviceChoice() {
    let pads = [ConnectedPadState(qualifier: Self.xbox, name: "Xbox", batteryPercent: nil, isCharging: false, playerLabel: nil), remote()]
    let hub = state(system: .gamecube, bound: ["gc-1": Self.xbox], pads: pads)
    guard case .cycle(let options, _)? = make(hub, platform: .tvos).item(id: "gc-1-device")?.role else { return XCTFail("cycle") }
    XCTAssertEqual(options.map(\.0), ["None", "Xbox"])
    let deviceOptions = PlayerScreenModelBuilder.deviceOptions(
      isPinned: false, current: .noDevice, pads: pads, currentTitle: "", platform: .tvos)
    XCTAssertFalse(deviceOptions.contains { $0.choice == .pad(Self.siriRemote) })
  }

  /// Real Wii Remotes have no backend on iOS/tvOS, so the hub offers no scanning toggle.
  func test_devices_offerNoWiiRemoteScanning() {
    XCTAssertFalse(ids(make(state(system: .wiiAndGameCube)), section: "devices").contains("wiimote-scan"))
    XCTAssertFalse(ids(make(state(system: .both), platform: .tvos), section: "devices").contains("wiimote-scan"))
  }

  func test_dsuRow_summarisesTheClient_andPushes() {
    var hub = state(system: .gamecube)
    XCTAssertEqual(make(hub).item(id: "dsu")?.subtitle, "Off")
    hub.dsuClientEnabled = true
    hub.dsuServerCount = 2
    let model = make(hub)
    XCTAssertEqual(model.item(id: "dsu")?.subtitle, "On · 2 servers")
    guard case .destination = model.item(id: "dsu")?.role else { return XCTFail("DSU must push") }
  }

  func test_dsuRow_summarisesOneServerAsSingular() {
    var hub = state(system: .gamecube)
    hub.dsuClientEnabled = true
    hub.dsuServerCount = 1
    XCTAssertEqual(make(hub).item(id: "dsu")?.subtitle, "On · 1 server")
  }

  // MARK: Help

  /// A tvOS List scrolls only by moving focus, and a disabled row takes no focus, so Help rows are
  /// enabled no-op actions, or they would be unreachable below the fold.
  func test_helpRows_areEnabledSoTVOSCanReachThem() {
    let model = make(state(system: .gamecube), platform: .tvos)
    let help = ids(model, section: "help")
    XCTAssertFalse(help.isEmpty)
    XCTAssertTrue(help.allSatisfy { model.focusableIDs.contains($0) })
    XCTAssertEqual(model.sections.last?.id, "help")
  }

  func test_help_iOSListsPadRoutesOnly() {
    XCTAssertEqual(ControllerHelp.lines(platform: .ios).map(\.id), ["pause", "pause-hold", "pause-chord", "fast-forward", "start"])
  }

  func test_help_tvOSAddsTheSiriRemote_withTheLongPressDuration() {
    let lines = ControllerHelp.lines(platform: .tvos)
    XCTAssertEqual(lines.map(\.id), ["pause", "pause-hold", "pause-chord", "fast-forward", "start", "pad-pause", "playstation-pause", "remote-pause", "remote-exit"])
    XCTAssertEqual(lines.last?.how, "Hold Back / Menu for \(Int(DOLMenuLongPressDuration)) s")
  }

  /// Settings with no game running lists every GameCube port and Wii Remote, GameCube first.
  func test_settingsWithoutAGame_listsBothSystems() {
    XCTAssertEqual(ControllerSetupSystem.forSettings, .both, "the test host runs no game")
  }
}
