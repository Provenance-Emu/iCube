// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import XCTest

@testable import iCube

/// Covers `PlayerScreenModelBuilder` (controller hub spec, Testing: "sections per system and
/// device; Advanced collapsed by default; Pointer & Motion only where it applies"), plus the
/// signed-off decisions 4, 7, 9 and 11. Pure: every action is a recorded closure, every
/// destination an `EmptyView`.
final class PlayerScreenModelBuilderTests: XCTestCase {
  private static let xbox = "MFi/0/Xbox Wireless Controller"
  private static let dualSense = "MFi/1/DualSense Wireless Controller"
  private static let dsu = "DSUClient/0/Pad C"
  private static let touch = "iOS/4/Touchscreen"

  private final class Recorder {
    var calls: [String] = []
  }

  private func actions(_ recorder: Recorder = Recorder()) -> PlayerScreenActions {
    PlayerScreenActions(
      deviceListDestination: { AnyView(EmptyView()) },
      profileListDestination: { AnyView(EmptyView()) },
      saveProfileAs: { recorder.calls.append("save-as") },
      resetProfile: { recorder.calls.append("reset") },
      clearAll: { recorder.calls.append("clear-all") },
      toggleCapture: { recorder.calls.append("capture:\($0.id)") },
      clearBinding: { recorder.calls.append("clear:\($0.id)") },
      resetBinding: { recorder.calls.append("reset:\($0.id)") },
      setPointerMode: { recorder.calls.append("pointer:\($0)") },
      recenterPointer: { recorder.calls.append("recenter") },
      setDragGain: { recorder.calls.append("gain:\($0)") },
      setGyroSensitivity: { recorder.calls.append("gyro-sensitivity:\($0)") },
      setInvertX: { recorder.calls.append("invert-x:\($0)") },
      setInvertY: { recorder.calls.append("invert-y:\($0)") },
      setShakeToWiggle: { recorder.calls.append("shake:\($0)") },
      setMotionPointer: { recorder.calls.append("motion-pointer:\($0)") },
      toggleAdvanced: { recorder.calls.append("advanced") },
      setNumericSetting: { recorder.calls.append("setting:\($0.id)=\($1)") },
      expressionDestination: { _ in AnyView(EmptyView()) },
      advancedMotionDestination: { AnyView(EmptyView()) },
      stickFeelDestination: { AnyView(EmptyView()) },
      setSourceChoice: { role, _ in recorder.calls.append("source:\(role.rawValue)") },
      setPhoneRole: { pid, _ in recorder.calls.append("phone-role:\(pid)") },
      setMirrorsButtons: { recorder.calls.append("mirror:\($0):\($1)") },
      setBinding: { recorder.calls.append("bind:\($0.id)=\($1)") })
  }

  private func pad(_ qualifier: String, _ name: String, gyro: Bool = false) -> ConnectedPadState {
    ConnectedPadState(qualifier: qualifier, name: name, batteryPercent: nil, isCharging: false, playerLabel: nil, hasGyro: gyro)
  }

  private func rows(_ owner: RemapGroupOwner, _ group: Int, _ names: [String]) -> [RemapControlRow] {
    names.enumerated().map {
      RemapControlRow(owner: owner, groupId: group, index: $0.offset, name: $0.element, expression: "`Button \($0.element)`")
    }
  }

  /// A GameCube port's controls in `RemapGroup.gamecube` order, Rumble included.
  private var gameCubeControls: [RemapControlRow] {
    rows(.gcPad, 0, ["A", "B", "X", "Y", "Z", "START"]) + rows(.gcPad, 3, ["Up", "Down", "Left", "Right"])
      + rows(.gcPad, 1, ["Up", "Down", "Left", "Right", "Modifier"]) + rows(.gcPad, 4, ["L", "R", "L-Analog", "R-Analog"])
      + rows(.gcPad, 5, ["Motor"])
  }

  private func state(
    _ kind: PlayerState.Kind, device: String = "", pads: [ConnectedPadState] = [], controls: [RemapControlRow] = []
  ) -> PlayerScreenState {
    var screen = PlayerScreenState.empty(
      PlayerState(kind: kind, port: 1, deviceQualifier: device, wiiExtension: 0, isSideways: false))
    screen.pads = pads
    screen.controls = controls
    return screen
  }

  /// GameCube port 1 on a connected Xbox pad, every control listed.
  private var boundGameCube: PlayerScreenState {
    state(.gameCube, device: Self.xbox, pads: [pad(Self.xbox, "Xbox Wireless Controller")], controls: gameCubeControls)
  }

  private func make(_ state: PlayerScreenState, _ recorder: Recorder = Recorder(), platform: PlatformKind = .ios) -> MenuModel {
    PlayerScreenModelBuilder.make(state: state, actions: actions(recorder), platform: platform)
  }

  private func sectionIDs(_ model: MenuModel) -> [String] { model.sections.map(\.id) }

  private func ids(_ model: MenuModel, section id: String) -> [String] {
    model.sections.first { $0.id == id }?.items.map(\.id) ?? []
  }

  private func optionTitles(_ item: MenuItem?) -> [String] {
    guard let item, case .picker(let options, _) = item.role else { return [] }
    return options.map { $0.0 }
  }

  private func select(_ value: AnyHashable, on item: MenuItem?) {
    guard let item, case .picker(_, let selection) = item.role else { return XCTFail("not a picker") }
    selection.wrappedValue = value
  }

  private func run(_ item: MenuItem?) {
    guard let item, case .action(let action) = item.role else { return XCTFail("not an action row") }
    action()
  }

  // MARK: Sections per system and device

  func test_gameCubePort_withAPad() {
    XCTAssertEqual(
      sectionIDs(make(boundGameCube)),
      ["device", "profile", "buttons-face", "buttons-dpad", "buttons-sticks", "buttons-triggers", "buttons-system", "advanced"])
  }

  func test_gameCubePort_neverShowsWiiSections_evenOnTheTouchscreen() {
    let ids = sectionIDs(make(state(.gameCube, device: "iOS/0/Touchscreen")))
    XCTAssertFalse(ids.contains("pointer"))
    XCTAssertTrue(ids.contains("stick-feel"))
  }

  func test_wiiPort_onTheTouchscreen_iOS() {
    XCTAssertEqual(
      sectionIDs(make(state(.wiiRemote, device: Self.touch))),
      ["device", "profile", "buttons-hint", "pointer", "stick-feel", "advanced"])
  }

  func test_wiiPort_hasNoWiiRemoteSection_playsAsLivesInTheHub() {
    let model = make(state(.wiiRemote, device: Self.touch))
    XCTAssertFalse(sectionIDs(model).contains("wii"))
    XCTAssertNil(model.item(id: "wii-extension"))
    XCTAssertNil(model.item(id: "wii-sideways"))
  }

  func test_pointerSection_endsWithAdvancedMotion_onTheTouchscreen() {
    let model = make(state(.wiiRemote, device: Self.touch))
    XCTAssertEqual(model.sections.first { $0.id == "pointer" }?.items.last?.id, "pointer-advanced")
    guard case .destination? = model.item(id: "pointer-advanced")?.role else { return XCTFail("pushes") }
  }

  func test_gyroPad_pointerSection_hasNoAdvancedMotion() {
    let model = make(state(.wiiRemote, device: Self.xbox, pads: [pad(Self.xbox, "Xbox Wireless Controller", gyro: true)]))
    XCTAssertEqual(ids(model, section: "pointer"), ["pointer-motion"])
    XCTAssertNil(model.item(id: "pointer-advanced"))
  }

  func test_touchscreenPort_offersStickFeel_afterThePointerSection_padDoesNot() {
    let touch = make(state(.wiiRemote, device: Self.touch))
    XCTAssertNotNil(touch.item(id: "stick-feel"))
    let order = sectionIDs(touch)
    XCTAssertEqual(order.firstIndex(of: "stick-feel"), order.firstIndex(of: "pointer").map { $0 + 1 })
    XCTAssertNil(make(boundGameCube).item(id: "stick-feel"))
  }

  // MARK: Device (decision 9)

  func test_deviceRow_pushesTheDeviceList() {
    guard let item = make(boundGameCube).item(id: "device"), case .destination = item.role else {
      return XCTFail("Device must be a pushed list, never a stepped picker")
    }
  }

  func test_deviceSummary() {
    XCTAssertEqual(PlayerScreenModelBuilder.deviceSummary(state(.gameCube)), "No Device")
    XCTAssertEqual(PlayerScreenModelBuilder.deviceSummary(state(.wiiRemote, device: Self.touch)), "Touchscreen")
    XCTAssertEqual(PlayerScreenModelBuilder.deviceSummary(boundGameCube), "Xbox Wireless Controller")
    XCTAssertEqual(
      PlayerScreenModelBuilder.deviceSummary(state(.gameCube, device: Self.xbox)), "Xbox Wireless Controller (Disconnected)")
    XCTAssertEqual(PlayerScreenModelBuilder.deviceSummary(state(.gameCube, device: Self.dsu)), "Pad C", "DSU is never Disconnected")
  }

  func test_deviceOptions_iOS() {
    let options = PlayerScreenModelBuilder.deviceOptions(
      state: state(.gameCube, pads: [pad(Self.xbox, "Xbox Wireless Controller")]), platform: .ios)
    XCTAssertEqual(options.map(\.title), ["None", "Touchscreen", "Xbox Wireless Controller"])
    XCTAssertEqual(options.map(\.choice), [.noDevice, .touchscreen, .pad(Self.xbox)])
  }

  func test_deviceOptions_tvOS_haveNoTouchscreen() {
    let options = PlayerScreenModelBuilder.deviceOptions(
      state: state(.gameCube, pads: [pad(Self.xbox, "Xbox Wireless Controller")]), platform: .tvos)
    XCTAssertEqual(options.map(\.title), ["None", "Xbox Wireless Controller"])
  }

  /// A port the user picked a device for is pinned: the Device row says so, and the list offers
  /// Auto first to hand the port back to auto-assignment. An unpinned port has neither.
  func test_pinnedPort_marksTheDeviceRow_andOffersAuto() {
    var screen = boundGameCube
    screen.isPinned = true
    let item = make(screen).item(id: "device")
    XCTAssertEqual(item?.subtitle, PlayerScreenHelp.devicePinned)
    XCTAssertEqual(item?.icon, "pin.fill")
    XCTAssertEqual(item?.badge, "Xbox Wireless Controller", "the device is still the row's value")
    let options = PlayerScreenModelBuilder.deviceOptions(state: screen, platform: .ios)
    XCTAssertEqual(options.first, DeviceOption(choice: .automatic, title: "Auto"))
    XCTAssertEqual(options.dropFirst().map(\.choice), [.noDevice, .touchscreen, .pad(Self.xbox)])

    XCTAssertFalse(PlayerScreenModelBuilder.deviceOptions(state: boundGameCube, platform: .ios).contains {
      $0.choice == .automatic
    })
    XCTAssertEqual(make(boundGameCube).item(id: "device")?.icon, "gamecontroller")
  }

  /// The bound device is always listed, so the list can mark it current.
  func test_deviceOptions_listTheBoundDeviceWhenItIsNotAConnectedPad() {
    let disconnected = PlayerScreenModelBuilder.deviceOptions(state: state(.gameCube, device: Self.xbox), platform: .ios)
    XCTAssertEqual(disconnected.last?.title, "Xbox Wireless Controller (Disconnected)")
    let dsu = PlayerScreenModelBuilder.deviceOptions(state: state(.gameCube, device: Self.dsu), platform: .ios)
    XCTAssertEqual(dsu.last, DeviceOption(choice: .pad(Self.dsu), title: "Pad C"))
  }

  /// The shared overload the hub uses: a pinned port offers Auto, and the current pad is listed even
  /// when it is not connected.
  func test_deviceOptions_sharedOverload_listsAutoFirstAndTheCurrentPadLast() {
    let options = PlayerScreenModelBuilder.deviceOptions(
      isPinned: true, current: .pad(Self.dualSense), pads: [pad(Self.xbox, "Xbox")],
      currentTitle: "DualSense (Disconnected)", platform: .ios)
    XCTAssertEqual(options.first, DeviceOption(choice: .automatic, title: "Auto"))
    XCTAssertEqual(options.last, DeviceOption(choice: .pad(Self.dualSense), title: "DualSense (Disconnected)"))
  }

  // MARK: Pointer & Motion only where it applies (decisions 2, 4, 7)

  /// tvOS used to have no Pointer & Motion; a gyro pad's port now gets its motion switch there too,
  /// labelled with the pad (the hub's toggle already showed on tvOS, unlabelled).
  func test_tvOS_gyroPad_getsTheLabelledMotionSwitch() {
    let model = make(
      state(.wiiRemote, device: Self.dualSense, pads: [pad(Self.dualSense, "DualSense", gyro: true)]), platform: .tvos)
    XCTAssertEqual(ids(model, section: "pointer"), ["pointer-motion"])
    XCTAssertEqual(model.item(id: "pointer-motion")?.title, "Aim with Controller Motion")
  }

  func test_tvOS_touchscreenWithoutASource_hasNoPointerAndMotion() {
    XCTAssertFalse(sectionIDs(make(state(.wiiRemote, device: Self.touch), platform: .tvos)).contains("pointer"))
  }

  private func fixture(_ device: String, gyro: Bool = false, platform: PlatformKind = .tvos) -> InputsFixture {
    var fixture = InputsFixture()
    fixture.platform = platform
    fixture.slotDevices = [1: device]
    fixture.pads = [PadSensors(qualifier: device, name: gyro ? "DualSense" : "Xbox", hasGyro: gyro, hasAccelerometer: gyro)]
    fixture.connectedPads = [device]
    return fixture
  }

  /// A plain pad on tvOS: Inputs says the Siri Remote aims and lets the user pick; Pointer & Motion
  /// holds what the remote's pointer reads.
  func test_plainPad_tvOS_inputsNameTheSiriRemote() {
    let recorder = Recorder()
    var screen = state(.wiiRemote, device: Self.xbox, pads: [pad(Self.xbox, "Xbox")])
    var setup = fixture(Self.xbox)
    setup.siriRemote = true
    setup.siriRemoteHasGyro = true
    screen.inputs = setup.model()
    let model = make(screen, recorder, platform: .tvos)
    XCTAssertEqual(ids(model, section: "inputs"), ["inputs-buttons", "inputs-pointer", "inputs-remoteMotion"])
    XCTAssertEqual(model.item(id: "inputs-buttons")?.badge, "Xbox")
    XCTAssertEqual(model.item(id: "inputs-pointer")?.subtitle, "Siri Remote")
    XCTAssertEqual(model.item(id: "inputs-remoteMotion")?.badge, "None")
    XCTAssertEqual(
      ids(model, section: "pointer"),
      ["pointer-recenter", "pointer-sensitivity", "pointer-invert-x", "pointer-invert-y"],
      "the remote pointer is relative: recenter, sensitivity and the axes' signs, which are unverified on hardware")
    XCTAssertNil(model.item(id: "pointer-motion"), "no pad gyro, no motion switch")
    guard case .cycle(_, let selection)? = model.item(id: "inputs-pointer")?.role else { return XCTFail("cycle") }
    selection.wrappedValue = AnyHashable(SourceChoice.off)
    XCTAssertEqual(recorder.calls, ["source:pointer"])
  }

  /// An attached phone: its roles, its role row, and Mirror Buttons. With a Nunchuk, Nunchuk motion too.
  func test_plainPad_withAnAttachedPhone_tvOS() {
    let recorder = Recorder()
    var screen = state(.wiiRemote, device: Self.xbox, pads: [pad(Self.xbox, "Xbox")])
    var setup = fixture(Self.xbox)
    setup.phones = [InputsFixture.joe]
    setup.attached = [InputsFixture.joe.qualifier: 1]
    setup.phoneStyles = [InputsFixture.joe.qualifier: .touchFollow]
    screen.inputs = setup.model(hasNunchuk: true)
    let model = make(screen, recorder, platform: .tvos)
    XCTAssertEqual(
      ids(model, section: "inputs"),
      ["inputs-buttons", "inputs-pointer", "inputs-remoteMotion", "inputs-nunchukMotion", "inputs-phone-pid-joe", "inputs-mirror-pid-joe"])
    XCTAssertEqual(model.item(id: "inputs-pointer")?.subtitle, "Joe's iPhone · Touch – Follow")
    XCTAssertEqual(model.item(id: "inputs-remoteMotion")?.subtitle, "Joe's iPhone")
    XCTAssertFalse(sectionIDs(model).contains("pointer"), "the phone's pointer has no settings on the TV")
    guard case .toggle(let mirror)? = model.item(id: "inputs-mirror-pid-joe")?.role else { return XCTFail("toggle") }
    XCTAssertTrue(mirror.wrappedValue)
    mirror.wrappedValue = false
    guard case .cycle(_, let role)? = model.item(id: "inputs-phone-pid-joe")?.role else { return XCTFail("cycle") }
    role.wrappedValue = AnyHashable(PhoneRole.player(wiimote: nil))
    XCTAssertEqual(recorder.calls, ["mirror:pid-joe:false", "phone-role:pid-joe"])
  }

  func test_gyroPad_editsEachAxisInThePortProfileOnBothPlatforms() {
    var screen = state(.wiiRemote, device: Self.dualSense, pads: [pad(Self.dualSense, "DualSense", gyro: true)])
    let group = AdvancedSettingGroups.imuPointGroup
    let axes = ["Invert X", "Invert Y"].enumerated().map { index, name in
      NumericSettingState(
        owner: .wiimote, groupId: group, index: index, name: name, suffix: "",
        isToggle: true, isInteger: false, value: Double(index), minimum: 0, maximum: 1,
        defaultValue: 0, isExpression: false, coreName: name)
    }
    screen.advanced = [AdvancedGroupState(owner: .wiimote, groupId: group, title: "Point", settings: axes)]
    screen.showsAdvanced = true

    for platform in [PlatformKind.ios, .tvos] {
      let recorder = Recorder()
      // With the Inputs model and without (a reader that predates it), a gyro pad reads the same.
      for inputs in [fixture(Self.dualSense, gyro: true, platform: platform).model(), nil] {
        screen.inputs = inputs
        screen.motionPointerEnabled = false
        XCTAssertEqual(ids(make(screen, platform: platform), section: "pointer"), ["pointer-motion"])
        screen.motionPointerEnabled = true
        XCTAssertEqual(ids(make(screen, platform: platform), section: "pointer"), ["pointer-motion"] + axes.map(\.id))
      }
      let model = make(screen, recorder, platform: platform)
      XCTAssertEqual(model.sections.flatMap(\.items).filter { $0.id == axes[0].id }.count, 1)
      guard case .toggle(let x)? = model.item(id: axes[0].id)?.role,
            case .toggle(let y)? = model.item(id: axes[1].id)?.role
      else { return XCTFail("Expected independent axis toggles") }
      XCTAssertFalse(x.wrappedValue)
      XCTAssertTrue(y.wrappedValue)
      x.wrappedValue = true
      y.wrappedValue = false
      XCTAssertEqual(recorder.calls, ["setting:\(axes[0].id)=1.0", "setting:\(axes[1].id)=0.0"])
    }
  }

  /// A plain pad on iOS has no pointer; Inputs says so and what would give one.
  func test_plainPad_iOS_saysThereIsNoPointer() {
    var screen = state(.wiiRemote, device: Self.xbox, pads: [pad(Self.xbox, "Xbox")])
    screen.inputs = fixture(Self.xbox, platform: .ios).model()
    let model = make(screen)
    XCTAssertFalse(sectionIDs(model).contains("pointer"))
    XCTAssertEqual(model.item(id: "inputs-pointer")?.badge, "No pointer")
    XCTAssertEqual(model.item(id: "inputs-pointer")?.subtitle, "Connect a controller with motion.")
  }

  /// The iOS touchscreen keeps its rows and gets no Inputs section; the mode row says which source it gives.
  func test_touchscreen_modeRow_namesTheSource() {
    var screen = state(.wiiRemote, device: Self.touch)
    var setup = InputsFixture()
    setup.platform = .ios
    setup.slotDevices = [1: Self.touch]
    setup.connectedPads = []
    setup.touchscreenStyle = .gyro
    screen.inputs = setup.model()
    screen.pointerMotion.pointerIsThisGameOnly = true
    let model = make(screen)
    XCTAssertEqual(model.item(id: "pointer-mode")?.subtitle, "Pointer: iPad gyro · This game only")
    XCTAssertFalse(sectionIDs(model).contains("inputs"))
  }

  func test_wiiPort_gyroPad_iOS_getsOnlyTheMotionPointerToggle() {
    let model = make(state(.wiiRemote, device: Self.dualSense, pads: [pad(Self.dualSense, "DualSense", gyro: true)]))
    XCTAssertEqual(ids(model, section: "pointer"), ["pointer-motion"])
  }

  func test_wiiPort_padWithoutAGyro_hasNoPointerSection() {
    let model = make(state(.wiiRemote, device: Self.xbox, pads: [pad(Self.xbox, "Xbox")]))
    XCTAssertFalse(sectionIDs(model).contains("pointer"))
  }

  func test_pointer_follow_showsModeRecenterAndShake() {
    XCTAssertEqual(
      ids(make(state(.wiiRemote, device: Self.touch)), section: "pointer"),
      ["pointer-mode", "pointer-recenter", "pointer-shake", "pointer-advanced"])
  }

  func test_pointer_gyro_addsGyroSensitivityAndInvert() {
    let recorder = Recorder()
    var screen = state(.wiiRemote, device: Self.touch)
    screen.pointerMotion.pointerMode = .gyro
    let model = make(screen, recorder)
    XCTAssertEqual(
      ids(model, section: "pointer"),
      ["pointer-mode", "pointer-recenter", "pointer-sensitivity", "pointer-invert-x", "pointer-invert-y", "pointer-shake",
       "pointer-advanced"])
    XCTAssertTrue(model.item(id: "pointer-sensitivity")?.isCompactOnTV == true)
    XCTAssertEqual(optionTitles(model.item(id: "pointer-sensitivity")).count, PointerMotionState.gyroSensitivityChoices.count)
    select(AnyHashable(1.5), on: model.item(id: "pointer-sensitivity"))
    XCTAssertEqual(recorder.calls, ["gyro-sensitivity:1.5"])
  }

  func test_pointer_dragAddsTheDragGain_onlyOnTheProgrammaticOverlay() {
    let recorder = Recorder()
    var screen = state(.wiiRemote, device: Self.touch)
    screen.pointerMotion.pointerMode = .touchDrag
    XCTAssertEqual(ids(make(screen), section: "pointer"), ["pointer-mode", "pointer-recenter", "pointer-shake", "pointer-advanced"])
    screen.pointerMotion.usesProgrammaticOverlay = true
    let model = make(screen, recorder)
    XCTAssertEqual(
      ids(model, section: "pointer"), ["pointer-mode", "pointer-recenter", "pointer-sensitivity", "pointer-shake", "pointer-advanced"])
    select(AnyHashable(2.0), on: model.item(id: "pointer-sensitivity"))
    XCTAssertEqual(recorder.calls, ["gain:2.0"])
  }

  /// While the running title has its own pointer mode, a pick lasts for this game only; the row says so.
  func test_pointer_saysThisGameOnly_whileTheGameHasItsOwnMode() {
    var screen = state(.wiiRemote, device: Self.touch)
    XCTAssertNil(make(screen).item(id: "pointer-mode")?.subtitle)
    screen.pointerMotion.pointerIsThisGameOnly = true
    XCTAssertEqual(make(screen).item(id: "pointer-mode")?.subtitle, "This game only")
  }

  func test_pointerModes_inTheSpecsOrder() {
    XCTAssertEqual(
      optionTitles(make(state(.wiiRemote, device: Self.touch)).item(id: "pointer-mode")),
      ["Touch – Follow", "Touch – Drag", "Gyro"])
  }

  // MARK: Advanced

  func test_advanced_isCollapsedByDefault() {
    let recorder = Recorder()
    let model = make(boundGameCube, recorder)
    XCTAssertEqual(sectionIDs(model).filter { $0.hasPrefix("advanced") }, ["advanced"])
    XCTAssertEqual(model.item(id: "advanced-toggle")?.title, "Show Advanced")
    run(model.item(id: "advanced-toggle"))
    XCTAssertEqual(recorder.calls, ["advanced"])
  }

  func test_advanced_expanded_listsSettingsAndEveryRawBinding() {
    var screen = boundGameCube
    screen.showsAdvanced = true
    let deadZone = NumericSettingState(
      owner: .gcPad, groupId: 1, index: 0, name: "Dead Zone", suffix: "%", isToggle: false, isInteger: false,
      value: 15, minimum: 0, maximum: 50, defaultValue: 0, isExpression: false)
    let scripted = NumericSettingState(
      owner: .gcPad, groupId: 1, index: 1, name: "Virtual Notches", suffix: "°", isToggle: false, isInteger: false,
      value: 0, minimum: 0, maximum: 45, defaultValue: 0, isExpression: true)
    screen.advanced = [AdvancedGroupState(owner: .gcPad, groupId: 1, title: "Control Stick", settings: [deadZone, scripted])]
    let model = make(screen)
    XCTAssertEqual(sectionIDs(model).filter { $0.hasPrefix("advanced") }, ["advanced", "advanced-gcPad-1", "advanced-expressions"])
    XCTAssertEqual(model.item(id: "advanced-toggle")?.title, "Hide Advanced")
    XCTAssertTrue(model.item(id: deadZone.id)?.isCompactOnTV == true)
    XCTAssertEqual(optionTitles(model.item(id: deadZone.id)).count, 11)
    XCTAssertEqual(model.item(id: scripted.id)?.subtitle, "Set by an expression")
    XCTAssertEqual(
      ids(model, section: "advanced-expressions").filter { $0.hasPrefix("expression-") }.count, gameCubeControls.count,
      "Rumble too: outputs are edited here")
  }

  /// An expression-driven numeric setting is a read-only row: editing it here would silently
  /// replace the expression, and the bridge does not refuse. This builder guard is the only one.
  func test_advanced_anExpressionDrivenSetting_isReadOnly() {
    let recorder = Recorder()
    var screen = state(.gameCube)
    screen.showsAdvanced = true
    let scripted = NumericSettingState(
      owner: .gcPad, groupId: 1, index: 1, name: "Virtual Notches", suffix: "°", isToggle: false, isInteger: false,
      value: 0, minimum: 0, maximum: 45, defaultValue: 0, isExpression: true)
    screen.advanced = [AdvancedGroupState(owner: .gcPad, groupId: 1, title: "Control Stick", settings: [scripted])]
    let item = make(screen, recorder).item(id: scripted.id)
    XCTAssertNotNil(item)
    guard case .action = item?.role else { return XCTFail("an expression row must be a plain action, not a picker or toggle") }
    run(item) // activation
    XCTAssertEqual(recorder.calls, [], "activating writes nothing")
    // Adjustment (d-pad left/right, tvOS compact stepping) only exists on a picker or a toggle.
    if case .picker = item?.role { XCTFail("adjustable") }
    if case .toggle = item?.role { XCTFail("adjustable") }
    XCTAssertEqual(recorder.calls, [])
  }

  func test_advanced_settingPickerReportsTheValue() {
    let recorder = Recorder()
    var screen = state(.gameCube)
    screen.showsAdvanced = true
    let deadZone = NumericSettingState(
      owner: .gcPad, groupId: 1, index: 0, name: "Dead Zone", suffix: "%", isToggle: false, isInteger: false,
      value: 15, minimum: 0, maximum: 50, defaultValue: 0, isExpression: false)
    screen.advanced = [AdvancedGroupState(owner: .gcPad, groupId: 1, title: "Control Stick", settings: [deadZone])]
    select(AnyHashable(25.0), on: make(screen, recorder).item(id: deadZone.id))
    XCTAssertEqual(recorder.calls, ["setting:\(deadZone.id)=25.0"])
  }

  /// The core's `GetUIDescription()` text is each setting's subtitle; a setting the core does not
  /// explain has none, and an expression-driven one says so instead.
  func test_advanced_settingsShowTheCoresExplanation() {
    var screen = state(.wiiRemote)
    screen.showsAdvanced = true
    let pitch = NumericSettingState(
      owner: .wiimote, groupId: 3, index: 1, name: "Total Pitch", suffix: "°", isToggle: false, isInteger: false,
      value: 15, minimum: 0, maximum: 360, defaultValue: 15, isExpression: false,
      explanation: "Total rotation about the pitch axis.")
    let autoHide = NumericSettingState(
      owner: .wiimote, groupId: 3, index: 4, name: "Auto-Hide", suffix: "", isToggle: true, isInteger: false,
      value: 0, minimum: 0, maximum: 1, defaultValue: 0, isExpression: false)
    let scripted = NumericSettingState(
      owner: .wiimote, groupId: 3, index: 2, name: "Total Yaw", suffix: "°", isToggle: false, isInteger: false,
      value: 0, minimum: 0, maximum: 360, defaultValue: 25, isExpression: true,
      explanation: "Total rotation about the yaw axis.")
    screen.advanced = [AdvancedGroupState(owner: .wiimote, groupId: 3, title: "Pointer", settings: [pitch, autoHide, scripted])]
    let model = make(screen)
    XCTAssertEqual(model.item(id: pitch.id)?.subtitle, "Total rotation about the pitch axis.")
    XCTAssertNil(model.item(id: autoHide.id)?.subtitle)
    XCTAssertEqual(model.item(id: scripted.id)?.subtitle, "Set by an expression")
  }

  private func verticalOffset(_ value: Double) -> NumericSettingState {
    NumericSettingState(
      owner: .wiimote, groupId: AdvancedSettingGroups.pointerGroup, index: 1, name: "Vertical Offset", suffix: "cm",
      isToggle: false, isInteger: false, value: value, minimum: -100, maximum: 100, defaultValue: 10, isExpression: false,
      coreName: "Vertical Offset")
  }

  private func pointerScreen(_ offset: NumericSettingState, sensorBarOnTop: Bool = false) -> PlayerScreenState {
    var screen = state(.wiiRemote)
    screen.showsAdvanced = true
    screen.isSensorBarOnTop = sensorBarOnTop
    screen.advanced = [AdvancedGroupState(owner: .wiimote, groupId: AdvancedSettingGroups.pointerGroup, title: "Pointer", settings: [offset])]
    return screen
  }

  /// The core does not explain Vertical Offset and applies it negatively with the sensor bar at the
  /// bottom; the row says which position is set.
  func test_advanced_verticalOffset_namesTheSensorBarPosition() {
    let offset = verticalOffset(10)
    let bottom = make(pointerScreen(offset)).item(id: offset.id)?.subtitle ?? ""
    let top = make(pointerScreen(offset, sensorBarOnTop: true)).item(id: offset.id)?.subtitle ?? ""
    XCTAssertTrue(bottom.contains("Bottom"), bottom)
    XCTAssertTrue(top.contains("Top"), top)
    XCTAssertNotEqual(bottom, top)
  }

  /// A translated name alone is not enough: only the core's own name in the IR group counts.
  func test_advanced_verticalOffset_isMatchedByTheCoresName() {
    var other = verticalOffset(10)
    other.coreName = "Total Pitch"
    XCTAssertFalse(PlayerScreenModelBuilder.isVerticalOffset(other))
    XCTAssertNil(PlayerScreenModelBuilder.settingSubtitle(other))
  }

  func test_advanced_resetVerticalOffset_onlyWhenChanged_writesTheDefault() {
    XCTAssertNil(make(pointerScreen(verticalOffset(10))).item(id: "advanced-reset-vertical-offset"))
    let recorder = Recorder()
    let changed = verticalOffset(-10)
    let model = make(pointerScreen(changed), recorder)
    let reset = model.item(id: "advanced-reset-vertical-offset")
    XCTAssertEqual(reset?.subtitle, "Back to 10 cm, the default.")
    XCTAssertEqual(ids(model, section: "advanced-wiimote-3").last, "advanced-reset-vertical-offset")
    run(reset)
    XCTAssertEqual(recorder.calls, ["setting:\(changed.id)=10.0"])
  }

  // MARK: Buttons and capture (decision 11)

  func test_rumbleIsNotACaptureRow() {
    let model = make(boundGameCube)
    XCTAssertNil(model.item(id: "control-gcPad-5-0"))
    XCTAssertEqual(ids(model, section: "buttons-face"), ["help-face", "control-gcPad-0-0", "control-gcPad-0-1", "control-gcPad-0-2", "control-gcPad-0-3"])
  }

  func test_captureRow_padActivateTogglesThatControl() {
    let recorder = Recorder()
    make(boundGameCube, recorder).item(id: "control-gcPad-0-1")?.onCustomActivate?()
    XCTAssertEqual(recorder.calls, ["capture:gcPad-0-1"])
  }

  func test_armedCapture_leavesOnlyTheArmedRowEnabled() {
    var screen = boundGameCube
    screen.armedControlID = "gcPad-0-0"
    XCTAssertEqual(make(screen).focusableIDs, ["control-gcPad-0-0"])
  }

  func test_touchscreen_disablesCapture_withAHint() {
    let model = make(state(.gameCube, device: "iOS/0/Touchscreen", controls: gameCubeControls))
    XCTAssertEqual(model.item(id: "buttons-hint")?.title, "On-Screen Controls are laid out with Edit Layout.")
    XCTAssertEqual(model.item(id: "control-gcPad-0-0")?.isEnabled, false)
  }

  func test_noDevice_disablesCapture_withAHint() {
    let model = make(state(.gameCube, controls: gameCubeControls))
    XCTAssertEqual(model.item(id: "buttons-hint")?.title, "Choose a device to bind its buttons.")
    XCTAssertEqual(model.item(id: "control-gcPad-0-0")?.isEnabled, false)
  }

  func test_disconnectedPad_disablesCapture_withAHint() {
    let model = make(state(.gameCube, device: Self.xbox, controls: gameCubeControls))
    XCTAssertEqual(model.item(id: "buttons-hint")?.title, "Connect this controller to capture buttons.")
    XCTAssertEqual(model.item(id: "control-gcPad-0-0")?.isEnabled, false)
    XCTAssertEqual(model.item(id: "device")?.badge, "Xbox Wireless Controller (Disconnected)")
  }

  func test_dsuPort_captures_andIsNotDisconnected() {
    let model = make(state(.gameCube, device: Self.dsu, controls: gameCubeControls))
    XCTAssertNil(model.item(id: "buttons-hint"))
    XCTAssertEqual(model.item(id: "control-gcPad-0-0")?.isEnabled, true)
    XCTAssertEqual(model.item(id: "device")?.badge, "Pad C")
  }

  // MARK: Motion rows (Shake, Tilt, Swing): a choice list, not a capture

  private static let accelInputs = ["Accel Left", "Accel Right", "Accel Forward", "Accel Back", "Accel Up", "Accel Down"]

  /// Wii Remote 1 on a connected pad with its Shake (group 2), Pointer (3) and Tilt (4) rows.
  private func motionScreen(_ qualifier: String, name: String, inputs: [String], shake: String = "") -> PlayerScreenState {
    var screen = state(.wiiRemote, device: qualifier, pads: [pad(qualifier, name)])
    screen.controls = [
      RemapControlRow(owner: .wiimote, groupId: 2, index: 0, name: "X", expression: shake),
      RemapControlRow(owner: .wiimote, groupId: 3, index: 0, name: "Up", expression: ""),
      RemapControlRow(owner: .wiimote, groupId: 4, index: 0, name: "Forward", expression: ""),
      RemapControlRow(owner: .wiimote, groupId: 4, index: 4, name: "Modifier", expression: ""),
    ]
    screen.accelerometer = MotionGesture.Accelerometer(inputs: inputs)
    return screen
  }

  private static let shakeRow = RemapControlRow(owner: .wiimote, groupId: 2, index: 0, name: "X", expression: "")

  /// The list a motion row pushes, for the screen's own row of that id.
  private func choices(_ screen: PlayerScreenState, _ recorder: Recorder = Recorder(), id: String = "wiimote-2-0", onPick: @escaping () -> Void = {}) -> MenuModel {
    guard let row = screen.controls.first(where: { $0.id == id }), let gesture = MotionGesture.gesture(for: row) else {
      XCTFail("no motion row \(id)")
      return MenuModel()
    }
    return PlayerScreenModelBuilder.motionChoices(
      row, gesture: gesture, family: DeviceFamily.from(qualifier: screen.player.deviceQualifier), state: screen,
      actions: actions(recorder), onPick: onPick)
  }

  private func choiceTitles(_ model: MenuModel) -> [String] { model.sections.flatMap(\.items).map(\.title) }

  private func pick(_ choice: MotionRowChoice, in model: MenuModel) {
    run(model.item(id: PlayerScreenModelBuilder.motionChoiceID(Self.shakeRow, choice)))
  }

  /// A motion row pushes its choices. It is never a `.picker`: a pad's left/right steps a picker,
  /// and a step onto "Press a button…" would arm a capture nobody selected.
  func test_motionRows_pushTheirChoices_pointerAndModifierStayCaptureRows() {
    let screen = motionScreen(Self.dualSense, name: "DualSense", inputs: Self.accelInputs)
    for platform in [PlatformKind.ios, .tvos] {
      let model = make(screen, platform: platform)
      for id in ["control-wiimote-2-0", "control-wiimote-4-0"] {
        guard case .destination = model.item(id: id)?.role else { return XCTFail("\(id) pushes its choices") }
        XCTAssertFalse(model.adjustsWithLeftRight(focusID: id), "left/right must not change \(id)")
        XCTAssertEqual(model.item(id: id)?.badge, "Not bound")
        XCTAssertNil(model.item(id: id)?.subtitle)
      }
      for id in ["control-wiimote-3-0", "control-wiimote-4-4"] {
        guard case .custom = model.item(id: id)?.role else { return XCTFail("\(id) is a capture row") }
      }
    }
    XCTAssertEqual(choiceTitles(choices(screen)), ["Shake the controller", "Press a button…", "Not bound"])
    XCTAssertEqual(choiceTitles(choices(screen, id: "wiimote-4-0")), ["Tilt the controller", "Press a button…", "Not bound"])
  }

  /// Every choice is an action row, so nothing happens until one is selected; the current one is
  /// checked and takes focus.
  func test_motionChoices_actOnlyWhenSelected() {
    let recorder = Recorder()
    let screen = motionScreen(Self.dualSense, name: "DualSense", inputs: Self.accelInputs, shake: "`R Shoulder`")
    let model = choices(screen, recorder)
    XCTAssertEqual(choiceTitles(model), ["Shake the controller", "Press a button…", "R1", "Not bound"])
    for item in model.sections.flatMap(\.items) {
      guard case .action = item.role else { return XCTFail("\(item.id) must be an action row") }
    }
    XCTAssertEqual(model.focusRequest, PlayerScreenModelBuilder.motionChoiceID(Self.shakeRow, .current))
    XCTAssertEqual(model.item(id: PlayerScreenModelBuilder.motionChoiceID(Self.shakeRow, .current))?.icon, "checkmark")
    XCTAssertEqual(recorder.calls, [], "building and focusing the list arms and writes nothing")
  }

  func test_motionChoices_gestureWritesItsExpression_buttonArmsCapture_notBoundClears() {
    let recorder = Recorder()
    var closed = 0
    let screen = motionScreen(Self.dualSense, name: "DualSense", inputs: Self.accelInputs, shake: "`R Shoulder`")
    let model = choices(screen, recorder) { closed += 1 }

    pick(.gesture, in: model)
    pick(.button, in: model)
    pick(.unbound, in: model)
    pick(.current, in: model)

    let shake = MotionGesture.Accelerometer(inputs: Self.accelInputs).map(MotionGesture.shake.expression) ?? ""
    XCTAssertEqual(recorder.calls, ["bind:wiimote-2-0=\(shake)", "capture:wiimote-2-0", "clear:wiimote-2-0"],
                   "picking what the row already holds writes nothing")
    XCTAssertEqual(closed, 4, "every pick closes the list")
  }

  /// A pad without motion sensors: no gesture choice, and the row says why.
  func test_motionRow_withoutAnAccelerometer_offersAButtonOnly_andSaysWhy() {
    let screen = motionScreen(Self.xbox, name: "Xbox Wireless Controller", inputs: ["Button A"])
    let model = make(screen)
    XCTAssertEqual(choiceTitles(choices(screen)), ["Press a button…", "Not bound"])
    XCTAssertEqual(choices(screen).sections.first?.footer, MotionGesture.unavailableReason)
    XCTAssertEqual(model.item(id: "control-wiimote-2-0")?.subtitle, MotionGesture.unavailableReason)
    XCTAssertEqual(model.item(id: "control-wiimote-4-0")?.subtitle, MotionGesture.unavailableReason)
    XCTAssertNil(model.item(id: "control-wiimote-3-0")?.subtitle, "a Pointer row is not a gesture row")
  }

  /// An armed "Press a button…" locks the screen to the motion row, as a capture row's does, and
  /// activating the row again cancels the capture, keeping what the row held.
  func test_armedMotionRow_isTheOnlyEnabledRow_andActivatingItCancels() {
    var screen = motionScreen(Self.dualSense, name: "DualSense", inputs: Self.accelInputs, shake: "`R Shoulder`")
    screen.armedControlID = "wiimote-2-0"
    let recorder = Recorder()
    let model = make(screen, recorder)
    XCTAssertEqual(model.focusableIDs, ["control-wiimote-2-0"])
    XCTAssertEqual(model.item(id: "control-wiimote-2-0")?.badge, "Press a button…")
    XCTAssertEqual(recorder.calls, [])
    run(model.item(id: "control-wiimote-2-0"))
    XCTAssertEqual(recorder.calls, ["capture:wiimote-2-0"], "the view model's toggle on the armed row ends the capture")
  }

  // MARK: Profile and Wii rows

  func test_profileName_customThenEdited() {
    var screen = boundGameCube
    XCTAssertEqual(make(screen).item(id: "profile-load")?.badge, "Custom")
    screen.profileName = "Physical Controller"
    screen.profileEdited = true
    XCTAssertEqual(make(screen).item(id: "profile-load")?.badge, "Physical Controller (edited)")
  }

  func test_saveAndReset_runTheirActions_resetNeedsADevice() {
    let recorder = Recorder()
    let model = make(boundGameCube, recorder)
    run(model.item(id: "profile-save"))
    run(model.item(id: "profile-reset"))
    XCTAssertEqual(recorder.calls, ["save-as", "reset"])
    XCTAssertEqual(make(state(.gameCube)).item(id: "profile-reset")?.isEnabled, false)
  }

  /// Clear All Buttons asks through the host (a destructive row), and only where capture works.
  func test_clearAll_onlyWhereCaptureWorks() {
    let recorder = Recorder()
    let model = make(boundGameCube, recorder)
    let item = model.item(id: "profile-clear-all")
    XCTAssertEqual(item?.isEnabled, true)
    XCTAssertEqual(item?.subtitle, PlayerScreenHelp.clearAll)
    guard let item, case .destructive(let action) = item.role else { return XCTFail("not a destructive row") }
    action()
    XCTAssertEqual(recorder.calls, ["clear-all"])
    XCTAssertEqual(make(state(.gameCube, device: "iOS/0/Touchscreen")).item(id: "profile-clear-all")?.isEnabled, false)
    XCTAssertEqual(make(state(.gameCube)).item(id: "profile-clear-all")?.isEnabled, false)
  }

  // MARK: Help

  /// Every Buttons category opens with its help line: a caption row that is never focused, so a pad
  /// walks straight to the first capture row and a capture lock has nothing extra to disable.
  func test_help_everyButtonsSectionOpensWithItsCaption() {
    let model = make(boundGameCube)
    for section in model.sections where section.id.hasPrefix("buttons-") {
      let category = ControlCategory.allCases.first { "buttons-\($0.id)" == section.id }
      XCTAssertNotNil(category, section.id)
      guard let category, let first = section.items.first else { continue }
      XCTAssertEqual(first.id, PlayerScreenModelBuilder.helpID(category))
      XCTAssertEqual(first.title, PlayerScreenHelp.category(category, onTouchscreen: false))
      XCTAssertFalse(first.isEnabled)
      XCTAssertFalse(model.focusableIDs.contains(first.id))
    }
  }

  func test_help_eachCategoryHasALine_motionSaysTheTouchscreenDrivesThePointer() {
    for category in ControlCategory.allCases {
      XCTAssertFalse(PlayerScreenHelp.category(category, onTouchscreen: false).isEmpty, "\(category)")
    }
    let shake = rows(.wiimote, 2, ["X", "Y", "Z"])
    let touch = make(state(.wiiRemote, device: Self.touch, controls: shake))
    XCTAssertEqual(touch.item(id: "help-motion")?.title, PlayerScreenHelp.category(.motion, onTouchscreen: true))
    XCTAssertTrue(touch.item(id: "help-motion")?.title.contains("Pointer & Motion") == true)
    let onAPad = make(state(.wiiRemote, device: Self.xbox, pads: [pad(Self.xbox, "Xbox")], controls: shake))
    XCTAssertEqual(onAPad.item(id: "help-motion")?.title, PlayerScreenHelp.category(.motion, onTouchscreen: false))
    for name in ["Shake", "Pointer", "Tilt", "Swing"] {
      XCTAssertTrue(onAPad.item(id: "help-motion")?.title.contains(name) == true, name)
    }
  }

  /// Rows that show a value keep it as the badge and say what they do in the subtitle.
  func test_help_playerRowsHaveCaptions() {
    let gameCube = make(boundGameCube)
    XCTAssertEqual(gameCube.item(id: "device")?.subtitle, PlayerScreenHelp.device)
    XCTAssertEqual(gameCube.item(id: "device")?.badge, "Xbox Wireless Controller")
    XCTAssertEqual(gameCube.item(id: "profile-load")?.subtitle, PlayerScreenHelp.loadProfile)
    XCTAssertEqual(gameCube.item(id: "profile-save")?.subtitle, PlayerScreenHelp.saveProfile)
    XCTAssertEqual(gameCube.item(id: "profile-reset")?.subtitle, PlayerScreenHelp.resetProfile)
  }

  /// Raw Bindings rows read like the capture rows; the editor they push keeps the raw expression.
  func test_rawBindings_showReadableNames() {
    var onAPad = boundGameCube
    onAPad.showsAdvanced = true
    XCTAssertEqual(make(onAPad).item(id: "expression-gcPad-0-0")?.subtitle, "A")
    var touch = state(
      .wiiRemote, device: Self.touch,
      controls: [RemapControlRow(owner: .wiimote, groupId: 3, index: 0, name: "Up", expression: "`Axis 112`")])
    touch.showsAdvanced = true
    XCTAssertEqual(make(touch).item(id: "expression-wiimote-3-0")?.subtitle, "Pointer Up")
    var custom = boundGameCube
    custom.showsAdvanced = true
    custom.controls = [RemapControlRow(owner: .gcPad, groupId: 0, index: 0, name: "A", expression: "`Button A` | `Button B`")]
    XCTAssertEqual(make(custom).item(id: "expression-gcPad-0-0")?.subtitle, "`Button A` | `Button B`")
  }

  func test_help_rawBindingsOpenWithACaption() {
    var screen = boundGameCube
    screen.showsAdvanced = true
    let section = make(screen).sections.first { $0.id == "advanced-expressions" }
    XCTAssertEqual(section?.items.first?.id, "help-expressions")
    XCTAssertEqual(section?.items.first?.title, PlayerScreenHelp.rawBindings)
    XCTAssertEqual(section?.items.first?.isEnabled, false)
  }

  // MARK: Motion Axes

  /// The six per-axis switches of the Wii Remote's gyroscope (group 11) and accelerometer (group 10).
  private func motionAxes(reversed: Set<String> = []) -> [AdvancedGroupState] {
    func group(_ id: Int, _ title: String, _ names: [String], extra: [NumericSettingState] = []) -> AdvancedGroupState {
      let toggles = names.enumerated().map { index, name in
        NumericSettingState(
          owner: .wiimote, groupId: id, index: extra.count + index, name: name, suffix: "",
          isToggle: true, isInteger: false, value: reversed.contains(name) ? 1 : 0, minimum: 0, maximum: 1,
          defaultValue: 0, isExpression: false, coreName: name)
      }
      return AdvancedGroupState(owner: .wiimote, groupId: id, title: title, settings: extra + toggles)
    }
    let deadZone = NumericSettingState(
      owner: .wiimote, groupId: AdvancedSettingGroups.gyroscopeGroup, index: 0, name: "Dead Zone", suffix: "°/s",
      isToggle: false, isInteger: false, value: 2, minimum: 0, maximum: 180, defaultValue: 2, isExpression: false, coreName: "Dead Zone")
    return [
      group(AdvancedSettingGroups.gyroscopeGroup, "Gyroscope", ["Invert Pitch", "Invert Roll", "Invert Yaw"], extra: [deadZone]),
      group(AdvancedSettingGroups.accelerometerGroup, "Accelerometer", ["Flip Left and Right", "Flip Forward and Back", "Flip Up and Down"]),
    ]
  }

  /// A motion pad's port: one closed row in Pointer & Motion, whose badge says whether anything is reversed.
  func test_motionAxes_aClosedRowOnAGyroPadsPort_countsWhatIsReversed() {
    var screen = state(.wiiRemote, device: Self.dualSense, pads: [pad(Self.dualSense, "DualSense", gyro: true)])
    screen.advanced = motionAxes()
    let recorder = Recorder()
    var model = make(screen, recorder)
    XCTAssertEqual(ids(model, section: "pointer"), ["pointer-motion", "motion-axes"])
    XCTAssertEqual(model.item(id: "motion-axes")?.badge, "Standard")
    guard case .action(let toggle)? = model.item(id: "motion-axes")?.role else { return XCTFail("action") }
    toggle()
    screen.advanced = motionAxes(reversed: ["Invert Roll", "Flip Up and Down"])
    model = make(screen)
    XCTAssertEqual(model.item(id: "motion-axes")?.badge, "2 reversed")
  }

  func test_motionAxes_open_listsTheSixSwitches_andWritesEachThroughItsSetting() {
    var screen = state(.wiiRemote, device: Self.dualSense, pads: [pad(Self.dualSense, "DualSense", gyro: true)])
    screen.advanced = motionAxes()
    screen.showsMotionAxes = true
    let recorder = Recorder()
    let model = make(screen, recorder, platform: .tvos)
    let gyro = AdvancedSettingGroups.gyroscopeGroup, accel = AdvancedSettingGroups.accelerometerGroup
    XCTAssertEqual(ids(model, section: "pointer"), [
      "pointer-motion", "motion-axes",
      "setting-wiimote-\(gyro)-1", "setting-wiimote-\(gyro)-2", "setting-wiimote-\(gyro)-3",
      "setting-wiimote-\(accel)-0", "setting-wiimote-\(accel)-1", "setting-wiimote-\(accel)-2",
    ])
    guard case .toggle(let roll)? = model.item(id: "setting-wiimote-\(gyro)-2")?.role else { return XCTFail("toggle") }
    XCTAssertEqual(model.item(id: "setting-wiimote-\(gyro)-2")?.title, "Invert Roll")
    roll.wrappedValue = true
    XCTAssertEqual(recorder.calls, ["setting:setting-wiimote-\(gyro)-2=1.0"])
  }

  /// The switches are listed once: on a pad's port Advanced keeps only what is left of each group.
  func test_motionAxes_areNotRepeatedUnderAdvanced_onAPadsPort() {
    var screen = state(.wiiRemote, device: Self.dualSense, pads: [pad(Self.dualSense, "DualSense", gyro: true)])
    screen.advanced = motionAxes()
    screen.showsAdvanced = true
    let model = make(screen)
    let gyro = AdvancedSettingGroups.gyroscopeGroup, accel = AdvancedSettingGroups.accelerometerGroup
    XCTAssertEqual(ids(model, section: "advanced-wiimote-\(gyro)"), ["setting-wiimote-\(gyro)-0"], "Dead Zone stays")
    XCTAssertNil(model.sections.first { $0.id == "advanced-wiimote-\(accel)" }, "a group with nothing left is not listed")
  }

  /// The touchscreen's port has no Motion Axes row (the phone's own motion has Advanced Motion), so
  /// the switches stay reachable under Advanced.
  func test_motionAxes_stayUnderAdvanced_onATouchscreenPort() {
    var screen = state(.wiiRemote, device: Self.touch)
    screen.advanced = motionAxes()
    screen.showsAdvanced = true
    let model = make(screen)
    XCTAssertNil(model.item(id: "motion-axes"))
    XCTAssertEqual(ids(model, section: "advanced-wiimote-\(AdvancedSettingGroups.accelerometerGroup)").count, 3)
  }

  // MARK: Edit as Text

  /// The mapping as an `.ini` is the last Profile row: the editor on iOS, the read-only view on Apple TV.
  func test_profile_text_isEditedOnIOSAndViewedOnTV() {
    let model = make(boundGameCube)
    XCTAssertEqual(ids(model, section: "profile").last, "profile-text")
    XCTAssertEqual(model.item(id: "profile-text")?.title, L("Edit as Text…"))
    guard case .destination? = model.item(id: "profile-text")?.role else { return XCTFail("must push") }

    let tv = make(boundGameCube, platform: .tvos)
    XCTAssertEqual(ids(tv, section: "profile").last, "profile-text")
    XCTAssertEqual(tv.item(id: "profile-text")?.title, L("View as Text…"))
    XCTAssertEqual(tv.item(id: "profile-text")?.subtitle, PlayerScreenHelp.viewAsText)
    guard case .destination? = tv.item(id: "profile-text")?.role else { return XCTFail("must push") }
  }
}
