// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import XCTest

@testable import iCube

private let xbox = "MFi/0/Xbox Wireless Controller"
private let dualSense = "MFi/1/DualSense"
private let phone = "DSUClient/0/Joe's iPhone"
private let touchscreen = "iOS/4/Touchscreen"

private let xboxDevice = SourceDevice(id: xbox, kind: .pad, name: "Xbox", capabilities: .plainPad)
private let dualSenseDevice = SourceDevice(id: dualSense, kind: .pad, name: "DualSense", capabilities: .motionPad)
private let phoneDevice = SourceDevice(id: phone, kind: .phone, name: "Joe's iPhone", capabilities: .phone)
private let siriRemote = SourceDevice(
  id: SourceDevice.siriRemoteID, kind: .siriRemote, name: "Siri Remote",
  capabilities: .init(buttons: true, gyro: true, accelerometer: false, touchSurface: .none))

private func row(_ group: Int, _ control: String, _ owner: SourceRow.Owner = .wiimote) -> SourceRow {
  SourceRow(owner: owner, group: group, control: control)
}

private let irUp = row(SourceBindingPlan.pointGroup, "Up")
private let accelUp = row(SourceBindingPlan.imuAccelerometerGroup, "Up")
private let accelBack = row(SourceBindingPlan.imuAccelerometerGroup, "Backward")
private let gyroPitchUp = row(SourceBindingPlan.imuGyroscopeGroup, "Pitch Up")
private let nunchukUp = row(SourceBindingPlan.nunchukAccelerometerGroup, "Up", .nunchuk)
private let buttonA = row(SourceBindingPlan.buttonsGroup, "A")

/// A Wii Remote config in memory. A row "binds" when it reads a connected device.
private final class FakeMapping: SourceBindingWriting {
  var rows: [Int: [SourceRow: String]] = [:]
  var imuPointer: [Int: Bool] = [:]
  /// Slots whose config is not loaded: no rows at all.
  var unloaded: Set<Int> = []
  /// Unqualified inputs the slot's own device really has.
  var ownInputs: Set<String> = []
  var writeCount = 0

  func rowStates(_ wanted: [SourceRow], wiimote: Int) -> [SourceRow: SourceRowState] {
    guard !unloaded.contains(wiimote) else { return [:] }
    var out: [SourceRow: SourceRowState] = [:]
    for row in wanted {
      let expression = rows[wiimote]?[row] ?? ""
      let binds = expression.contains(":") || ownInputs.contains { expression.contains("`\($0)`") }
      out[row] = SourceRowState(expression: expression, bindsInput: binds)
    }
    return out
  }

  func write(_ writes: [SourceRow: String], wiimote: Int) {
    writeCount += 1
    for (row, expression) in writes { rows[wiimote, default: [:]][row] = expression }
  }

  func isIMUPointerEnabled(wiimote: Int) -> Bool { imuPointer[wiimote] ?? true }
  func setIMUPointerEnabled(_ enabled: Bool, wiimote: Int) { imuPointer[wiimote] = enabled }

  subscript(wiimote: Int, row: SourceRow) -> String {
    get { rows[wiimote]?[row] ?? "" }
    set { rows[wiimote, default: [:]][row] = newValue }
  }
}

/// `Physical Controller.ini`'s sensor rows, as a pad's default profile leaves them.
private func loadPadProfile(_ mapping: FakeMapping, wiimote: Int) {
  for row in SourceBindingPlan.remoteMotionRows {
    let prefix = row.group == SourceBindingPlan.imuAccelerometerGroup ? "Accel " : "Gyro "
    mapping[wiimote, row] = "`\(prefix)\(row.control == "Backward" ? "Back" : row.control)`"
  }
}

final class SourceBindingPlanTests: XCTestCase {
  private func sources(_ assignments: [InputRole: (String, PointerStyle?)], slot: Int = 1) -> PlayerSources {
    var out = PlayerSources.empty(slot: slot)
    for (role, value) in assignments {
      out.assignments[role] = RoleAssignment(role: role, source: value.0, pointerStyle: value.1)
    }
    return out
  }

  func testAPlayerOnItsOwnPadWritesNothing() {
    let own = sources([.buttons: (dualSense, nil), .pointer: (dualSense, .gyro), .remoteMotion: (dualSense, nil)])
    XCTAssertEqual(SourceBindingPlan.plan(sources: own, devices: [dualSenseDevice]), .empty)
  }

  func testAnUnboundSlotWritesNothing() {
    XCTAssertEqual(SourceBindingPlan.plan(sources: .empty(slot: 2), devices: [phoneDevice]), .empty)
  }

  func testAnAttachedPhoneWritesMotionAndItsCursor() {
    let attached = sources([.buttons: (xbox, nil), .pointer: (phone, .touchFollow), .remoteMotion: (phone, nil)])
    let plan = SourceBindingPlan.plan(sources: attached, devices: [xboxDevice, phoneDevice])
    XCTAssertEqual(plan.rows[accelUp], .set("`\(phone):Accel Up`"))
    XCTAssertEqual(plan.rows[accelBack], .set("`\(phone):Accel Backward`"), "the DSU client's name")
    XCTAssertEqual(plan.rows[gyroPitchUp], .set("`\(phone):Gyro Pitch Up`"))
    XCTAssertEqual(plan.rows[irUp], .set("`\(phone):Touch Abs Y-`"), "the phone's y grows downwards")
    XCTAssertEqual(plan.rows[row(SourceBindingPlan.pointGroup, "Right")], .set("`\(phone):Touch Abs X+`"))
    XCTAssertEqual(plan.imuPointer, false, "the cursor is the pointer")
    XCTAssertEqual(plan.rows.count, 16)
  }

  func testAPhoneWithoutAbsoluteTouchAimsThroughTheIMUPointer() {
    let old = SourceDevice(
      id: phone, kind: .phone, name: "Joe's iPhone",
      capabilities: .init(buttons: true, gyro: true, accelerometer: true, touchSurface: .relative))
    let attached = sources([.buttons: (xbox, nil), .pointer: (phone, .gyro), .remoteMotion: (phone, nil)])
    let plan = SourceBindingPlan.plan(sources: attached, devices: [xboxDevice, old])
    XCTAssertNil(plan.rows[irUp])
    XCTAssertEqual(plan.imuPointer, true)
    XCTAssertEqual(plan.rows.count, 12)
  }

  func testASparePadsMotionUsesTheMFiNames() {
    let wand = sources([.buttons: (xbox, nil), .remoteMotion: (dualSense, nil)])
    let plan = SourceBindingPlan.plan(sources: wand, devices: [xboxDevice, dualSenseDevice])
    XCTAssertEqual(plan.rows[accelBack], .set("`\(dualSense):Accel Back`"))
    XCTAssertNil(plan.imuPointer)
  }

  func testTheSiriRemotePointerReadsTheIdleTouchscreensAxes() {
    let remote = sources([.buttons: (xbox, nil), .pointer: (SourceDevice.siriRemoteID, .gyro)])
    let plan = SourceBindingPlan.plan(sources: remote, devices: [xboxDevice, siriRemote])
    XCTAssertEqual(plan.rows[irUp], .set("`iOS/4/Touchscreen:Axis 112`"))
    XCTAssertEqual(plan.rows.count, 4)
    XCTAssertNil(plan.imuPointer)
  }

  func testNunchukMotionFromTheOwnPadTakesItsSensorsFromTheRemote() {
    let nunchuk = sources([.buttons: (dualSense, nil), .pointer: (dualSense, .gyro), .nunchukMotion: (dualSense, nil)])
    let plan = SourceBindingPlan.plan(sources: nunchuk, devices: [dualSenseDevice])
    XCTAssertEqual(plan.rows[nunchukUp], .set("`\(dualSense):Accel Up`"))
    XCTAssertEqual(plan.rows[accelUp], .set(""))
    XCTAssertNil(plan.rows[gyroPitchUp], "the pad's gyro still aims: the IMU pointer reads these rows")

    let touchpad = sources([.buttons: (dualSense, nil), .pointer: (dualSense, .touchDrag), .nunchukMotion: (dualSense, nil)])
    let cleared = SourceBindingPlan.plan(sources: touchpad, devices: [dualSenseDevice])
    XCTAssertEqual(cleared.rows[gyroPitchUp], .set(""))
  }

  func testRemoteMotionOffKeepsTheGyroTheOwnPadAimsWith() {
    let aiming = sources([.buttons: (dualSense, nil), .pointer: (dualSense, .gyro)])
    let plan = SourceBindingPlan.plan(sources: aiming, devices: [dualSenseDevice], choices: [.remoteMotion: .off])
    XCTAssertEqual(plan.rows[accelUp], .set(""))
    XCTAssertNil(plan.rows[gyroPitchUp])
    XCTAssertNil(plan.imuPointer)
  }

  func testTheOwnTouchpadPickedOverTheGyroTurnsTheIMUPointerOff() {
    let touchpad = sources([.buttons: (dualSense, nil), .pointer: (dualSense, .touchDrag), .remoteMotion: (dualSense, nil)])
    let plan = SourceBindingPlan.plan(sources: touchpad, devices: [dualSenseDevice])
    XCTAssertEqual(plan.rows, [:])
    XCTAssertEqual(plan.imuPointer, false)
  }

  func testPointerOffStopsAnAttachedPhonesGyroFromAiming() {
    let motionOnly = sources([.buttons: (xbox, nil), .remoteMotion: (phone, nil)])
    let plan = SourceBindingPlan.plan(sources: motionOnly, devices: [xboxDevice, phoneDevice], choices: [.pointer: .off])
    XCTAssertEqual(plan.rows[gyroPitchUp], .set("`\(phone):Gyro Pitch Up`"), "Remote motion stays")
    XCTAssertEqual(plan.imuPointer, false)
  }

  func testAnAccelerometerOnlyPadGetsNoGyroExpressions() {
    let tilt = "MFi/3/Tilt Pad"
    let tiltDevice = SourceDevice(
      id: tilt, kind: .pad, name: "Tilt Pad", capabilities: .init(buttons: true, gyro: false, accelerometer: true, touchSurface: .none))
    let spare = sources([.buttons: (xbox, nil), .remoteMotion: (tilt, nil)])
    let plan = SourceBindingPlan.plan(sources: spare, devices: [xboxDevice, tiltDevice])
    XCTAssertEqual(plan.rows[accelUp], .set("`\(tilt):Accel Up`"))
    XCTAssertEqual(plan.rows[gyroPitchUp], .set(""), "no input to name: cleared, never `device:`")
  }

  func testADeviceWhoseNameHoldsABacktickIsNeverWritten() {
    let odd = "DSUClient/0/Joe`s iPhone"
    let oddDevice = SourceDevice(id: odd, kind: .phone, name: "Joe`s iPhone", capabilities: .phone)
    let attached = sources([.buttons: (xbox, nil), .pointer: (odd, .touchFollow), .remoteMotion: (odd, nil)])
    let plan = SourceBindingPlan.plan(sources: attached, devices: [xboxDevice, oddDevice], mirroredPhones: [odd])
    XCTAssertEqual(plan.rows, [:])
  }

  func testAChosenOffClearsTheOwnPadsSensorsAndPointer() {
    let off = sources([.buttons: (dualSense, nil)])
    let plan = SourceBindingPlan.plan(
      sources: off, devices: [dualSenseDevice], choices: [.remoteMotion: .off, .pointer: .off])
    XCTAssertEqual(plan.rows[accelUp], .set(""))
    XCTAssertEqual(plan.imuPointer, false)
    // Nothing available is not Off: a plain pad's profile rows are left alone.
    let plain = SourceBindingPlan.plan(sources: sources([.buttons: (xbox, nil)]), devices: [xboxDevice])
    XCTAssertEqual(plain, .empty)
  }

  func testMirrorButtonsOrsThePhonesButtons() {
    let attached = sources([.buttons: (xbox, nil)])
    let plan = SourceBindingPlan.plan(sources: attached, devices: [xboxDevice, phoneDevice], mirroredPhones: [phone])
    XCTAssertEqual(plan.rows[buttonA], .mirror("`\(phone):Cross`"))
    XCTAssertEqual(plan.rows[row(SourceBindingPlan.dpadGroup, "Left")], .mirror("`\(phone):Pad W`"))
    XCTAssertEqual(plan.rows.count, 11)
    // A phone that is the player mirrors nothing onto itself.
    let player = SourceBindingPlan.plan(sources: sources([.buttons: (phone, nil)]), devices: [phoneDevice], mirroredPhones: [phone])
    XCTAssertEqual(player, .empty)
  }

  func testProfileDefaults() {
    XCTAssertTrue(SourceBindingPlan.isProfileDefault("`Accel Up`", row: accelUp, ownDevice: xbox))
    XCTAssertTrue(SourceBindingPlan.isProfileDefault("`Accel Back`", row: accelBack, ownDevice: xbox))
    XCTAssertTrue(SourceBindingPlan.isProfileDefault("`Accel Backward`", row: accelBack, ownDevice: phone))
    XCTAssertTrue(SourceBindingPlan.isProfileDefault("`Gyro Pitch Up`", row: gyroPitchUp, ownDevice: xbox))
    XCTAssertFalse(SourceBindingPlan.isProfileDefault("`Accel Down`", row: accelUp, ownDevice: xbox))
    XCTAssertFalse(SourceBindingPlan.isProfileDefault("`Right Y+`", row: irUp, ownDevice: xbox), "a stick as the pointer is the user's")
    XCTAssertFalse(SourceBindingPlan.isProfileDefault("`Accel Up` * 2", row: accelUp, ownDevice: xbox))
    XCTAssertFalse(SourceBindingPlan.isProfileDefault("`\(dualSense):Accel Up`", row: accelUp, ownDevice: xbox))
    XCTAssertTrue(SourceBindingPlan.isProfileDefault("`Axis 112`", row: irUp, ownDevice: touchscreen))
    XCTAssertFalse(SourceBindingPlan.isProfileDefault("`Axis 112`", row: irUp, ownDevice: xbox))
  }
}

/// The ownership rule: the app replaces and removes only what it wrote.
final class SourceBindingReconcilerTests: XCTestCase {
  private var mapping = FakeMapping()
  private var reconciler: SourceBindingReconciler!
  private var store: SourceBindingLedgerStore!
  private var suite = ""

  override func setUpWithError() throws {
    suite = "SourceBindingReconcilerTests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    mapping = FakeMapping()
    store = SourceBindingLedgerStore(defaults: defaults)
    reconciler = SourceBindingReconciler(writer: mapping, store: store)
  }

  override func tearDown() {
    UserDefaults.standard.removePersistentDomain(forName: suite)
  }

  private func plan(_ rows: [SourceRow: SourceRowWrite], imuPointer: Bool? = nil) -> SlotBindingPlan {
    SlotBindingPlan(rows: rows, imuPointer: imuPointer)
  }

  private let phoneAccelUp = "`\(phone):Accel Up`"
  private let phoneCursorUp = "`\(phone):Touch Abs Y-`"

  func testWritesOverAProfileRowThatBindsNothingAndPutsItBack() {
    loadPadProfile(mapping, wiimote: 1) // an Xbox pad: `Accel Up` names no input
    let report = reconciler.reconcile(plans: [1: plan([accelUp: .set(phoneAccelUp)])], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, accelUp], phoneAccelUp)
    XCTAssertEqual(report, SourceBindingReport())

    reconciler.reconcile(plans: [:], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, accelUp], "`Accel Up`", "the profile's row is back")
    XCTAssertTrue(reconciler.store.load().isEmpty)
  }

  func testWritesOverTheOwnPadsDefaultBindingAndPutsItBack() {
    mapping.ownInputs = ["Accel Up"] // a DualSense: the profile row really binds
    loadPadProfile(mapping, wiimote: 1)
    let report = reconciler.reconcile(plans: [1: plan([accelUp: .set(phoneAccelUp)])], slotDevices: [1: dualSense])
    XCTAssertEqual(mapping[1, accelUp], phoneAccelUp)
    XCTAssertFalse(report.isCustom(.remoteMotion, wiimote: 1))
    reconciler.reconcile(plans: [:], slotDevices: [1: dualSense])
    XCTAssertEqual(mapping[1, accelUp], "`Accel Up`")
  }

  func testAUsersOwnBindingIsLeftAloneAndReportedAsCustom() {
    mapping.ownInputs = ["Right Y+"]
    mapping[1, irUp] = "`Right Y+`"
    let report = reconciler.reconcile(plans: [1: plan([irUp: .set(phoneCursorUp)])], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, irUp], "`Right Y+`")
    XCTAssertTrue(report.isCustom(.pointer, wiimote: 1))
    XCTAssertFalse(report.isCustom(.remoteMotion, wiimote: 1))
    XCTAssertEqual(mapping.writeCount, 0)
  }

  func testARowTheUserEditedAfterTheAppWroteItIsTheUsers() {
    reconciler.reconcile(plans: [1: plan([irUp: .set(phoneCursorUp)])], slotDevices: [1: xbox])
    mapping[1, irUp] = "`\(dualSense):Right Y+`" // edited in the mapping screen

    let kept = reconciler.reconcile(plans: [1: plan([irUp: .set(phoneCursorUp)])], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, irUp], "`\(dualSense):Right Y+`")
    XCTAssertTrue(kept.isCustom(.pointer, wiimote: 1))

    reconciler.reconcile(plans: [:], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, irUp], "`\(dualSense):Right Y+`", "removal never touches it either")
  }

  func testRemovesOnlyAnExactMatch() {
    reconciler.reconcile(plans: [1: plan([irUp: .set(phoneCursorUp)])], slotDevices: [1: xbox])
    mapping[1, irUp] = phoneCursorUp + " * 0.5"
    reconciler.reconcile(plans: [:], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, irUp], phoneCursorUp + " * 0.5")
  }

  func testASourceChangeReplacesTheAppsOwnRow() {
    reconciler.reconcile(plans: [1: plan([accelUp: .set(phoneAccelUp)])], slotDevices: [1: xbox])
    let pad = "`\(dualSense):Accel Up`"
    let report = reconciler.reconcile(plans: [1: plan([accelUp: .set(pad)])], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, accelUp], pad)
    XCTAssertEqual(report, SourceBindingReport())
    reconciler.reconcile(plans: [:], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, accelUp], "", "what was there before the first write")
  }

  func testAProfileReloadIsWrittenOverAgain() {
    loadPadProfile(mapping, wiimote: 1)
    let plans = [1: plan([accelUp: .set(phoneAccelUp)])]
    reconciler.reconcile(plans: plans, slotDevices: [1: xbox])
    loadPadProfile(mapping, wiimote: 1) // `assign` loaded the default profile again
    reconciler.reconcile(plans: plans, slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, accelUp], phoneAccelUp)
  }

  func testNothingIsWrittenWhenNothingChanges() {
    let plans = [1: plan([accelUp: .set(phoneAccelUp)])]
    reconciler.reconcile(plans: plans, slotDevices: [1: xbox])
    reconciler.reconcile(plans: plans, slotDevices: [1: xbox])
    XCTAssertEqual(mapping.writeCount, 1)
  }

  func testARowTheUserBoundToTheWantedInputStaysTheUsers() {
    mapping[1, accelUp] = phoneAccelUp // bound by hand, before the phone was ever a source
    reconciler.reconcile(plans: [1: plan([accelUp: .set(phoneAccelUp)])], slotDevices: [1: xbox])
    XCTAssertEqual(mapping.writeCount, 0)
    reconciler.reconcile(plans: [:], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, accelUp], phoneAccelUp, "not the app's to remove")
  }

  func testRetiringASlotPutsItsBaseMappingBackBeforeAStash() {
    loadPadProfile(mapping, wiimote: 1)
    mapping[1, buttonA] = "`Button A`"
    mapping.ownInputs = ["Button A"]
    let mirror = "`\(phone):Cross`"
    reconciler.reconcile(plans: [1: plan([accelUp: .set(phoneAccelUp), buttonA: .mirror(mirror)], imuPointer: false)], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, buttonA], "(`Button A`) | \(mirror)")

    reconciler.retire(wiimote: 1)

    XCTAssertEqual(mapping[1, buttonA], "`Button A`")
    XCTAssertEqual(mapping[1, accelUp], "`Accel Up`")
    XCTAssertEqual(mapping.imuPointer[1], true)
    XCTAssertTrue(store.load().isEmpty)
  }

  func testAMappingRestoredOnAnotherWiiRemoteLosesTheAppsRows() {
    reconciler.reconcile(plans: [1: plan([accelUp: .set(phoneAccelUp)])], slotDevices: [1: xbox])
    // The pad moved to Wii Remote 2 and took its stashed mapping, the app's row included.
    mapping[2, accelUp] = phoneAccelUp
    mapping[1, accelUp] = ""
    reconciler.reconcile(plans: [:], slotDevices: [2: xbox])
    XCTAssertEqual(mapping[2, accelUp], "")
  }

  func testTheSiriRemotePointerOfEarlierBuildsIsTheApps() {
    for (row, expression) in SourceBindingPlan.siriRemotePointerExpressions { mapping[3, row] = expression }
    reconciler.reconcile(plans: [:])
    XCTAssertEqual(mapping[3, irUp], "")
  }

  func testAClearedRowIsPutBack() {
    mapping.ownInputs = ["Accel Up"]
    loadPadProfile(mapping, wiimote: 1)
    reconciler.reconcile(plans: [1: plan([accelUp: .set("")])], slotDevices: [1: dualSense])
    XCTAssertEqual(mapping[1, accelUp], "")
    reconciler.reconcile(plans: [:], slotDevices: [1: dualSense])
    XCTAssertEqual(mapping[1, accelUp], "`Accel Up`")
  }

  func testAnUnloadedConfigKeepsItsLedger() {
    reconciler.reconcile(plans: [1: plan([accelUp: .set(phoneAccelUp)], imuPointer: false)], slotDevices: [1: xbox])
    let before = reconciler.store.load()
    mapping.unloaded = [1]
    reconciler.reconcile(plans: [:])
    XCTAssertEqual(reconciler.store.load(), before)
    XCTAssertEqual(mapping[1, accelUp], phoneAccelUp)
  }

  // MARK: Mirror buttons

  func testMirrorOrsOntoThePadsButtonAndComesOffAgain() {
    let cross = "`\(phone):Cross`"
    mapping.ownInputs = ["Button A"]
    mapping[1, buttonA] = "`Button A`"
    let report = reconciler.reconcile(plans: [1: plan([buttonA: .mirror(cross)])], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, buttonA], "(`Button A`) | \(cross)")
    XCTAssertEqual(report, SourceBindingReport())
    reconciler.reconcile(plans: [1: plan([buttonA: .mirror(cross)])], slotDevices: [1: xbox])
    XCTAssertEqual(mapping.writeCount, 1)

    reconciler.reconcile(plans: [:], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, buttonA], "`Button A`")
  }

  func testMirrorFollowsARemappedButton() {
    let cross = "`\(phone):Cross`"
    mapping[1, buttonA] = "`Button A`"
    reconciler.reconcile(plans: [1: plan([buttonA: .mirror(cross)])], slotDevices: [1: xbox])
    mapping[1, buttonA] = "`Button B`" // the user remapped A
    reconciler.reconcile(plans: [1: plan([buttonA: .mirror(cross)])], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, buttonA], "(`Button B`) | \(cross)")
    reconciler.reconcile(plans: [:], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, buttonA], "`Button B`")
  }

  func testMirrorOnAnEmptyRowIsJustThePhonesButton() {
    let cross = "`\(phone):Cross`"
    reconciler.reconcile(plans: [1: plan([buttonA: .mirror(cross)])], slotDevices: [1: xbox])
    XCTAssertEqual(mapping[1, buttonA], cross)
  }

  // MARK: IMU pointer

  func testTheIMUPointerIsHeldAndPutBack() {
    mapping.imuPointer[1] = true
    reconciler.reconcile(plans: [1: plan([:], imuPointer: false)], slotDevices: [1: xbox])
    XCTAssertEqual(mapping.imuPointer[1], false)
    reconciler.reconcile(plans: [:], slotDevices: [1: xbox])
    XCTAssertEqual(mapping.imuPointer[1], true)
  }

  func testAnIMUPointerTheUserChangedMeanwhileIsNotPutBack() {
    mapping.imuPointer[1] = false
    reconciler.reconcile(plans: [1: plan([:], imuPointer: true)], slotDevices: [1: xbox])
    mapping.imuPointer[1] = false // the user switched it off again
    reconciler.reconcile(plans: [:], slotDevices: [1: xbox])
    XCTAssertEqual(mapping.imuPointer[1], false)
    XCTAssertTrue(reconciler.store.load().isEmpty)
  }
}
