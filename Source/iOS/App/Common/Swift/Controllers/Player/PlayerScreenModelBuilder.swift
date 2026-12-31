// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

/// Builds one player's screen (controller hub spec, "Player screen"):
/// - Device (a pushed list), then Profile.
/// - Inputs: a Wii port's source for the pointer and for motion, and the phones that are its.
/// - Buttons: capture rows under Face / D-Pad / Sticks / Triggers / System / Motion.
/// - Pointer & Motion: Wii ports with a pointer source, including gyro pads on iOS and tvOS.
/// - On-Screen Stick Feel: a port bound to the touchscreen.
/// - Advanced, collapsed: numeric settings and raw expressions.
///
/// Help (`PlayerScreenHelp`): each Buttons category and Raw Bindings opens with a caption row, and
/// each Device / Profile row has a caption as its subtitle (its value, if any, is the
/// badge). Numeric settings carry the core's own explanation.
///
/// Pure: state and actions in, `MenuModel` out, no bridge calls, like `ControllerHubModelBuilder`.
/// Rows that open something push (`.destination`); nothing here presents.
enum PlayerScreenModelBuilder {
  static func triggerRepairs(_ rows: [RemapControlRow]) -> [(RemapControlRow, String)] {
    let triggers = rows.filter { $0.owner == .gcPad && $0.groupId == 4 }
    return triggers.compactMap { button in
      guard button.index < 2, button.editableExpression.isEmpty,
            let analog = triggers.first(where: { $0.index == button.index + 2 }),
            !analog.editableExpression.isEmpty else { return nil }
      return (button, analog.editableExpression)
    }
  }

  static func make(state: PlayerScreenState, actions: PlayerScreenActions, platform: PlatformKind) -> MenuModel {
    var sections = [deviceSection(state: state, actions: actions), profileSection(state: state, actions: actions, platform: platform)]
    if let inputs = inputsSection(state: state, actions: actions, platform: platform) { sections.append(inputs) }
    sections += buttonSections(state: state, actions: actions)
    if showsPointerAndMotion(state: state, platform: platform) {
      sections.append(pointerSection(state: state, actions: actions, platform: platform))
    }
    if state.isTouchscreen {
      sections.append(MenuSection(id: "stick-feel", items: [MenuItem(
        id: "stick-feel", title: L("On-Screen Stick Feel…"), icon: "l.joystick",
        role: .destination(actions.stickFeelDestination()),
        description: L("Gain, dead zone and smoothing of the on-screen sticks and triggers."))]))
    }
    sections += advancedSections(state: state, actions: actions)
    return lockedToTheArmedRow(MenuModel(sections: sections), armedControlID: state.armedControlID)
  }

  /// Wii ports whose pointer or motion has settings of its own: the on-screen controls (iOS), a pad
  /// with a gyro, or a pointer the app integrates from the Siri Remote's gyro. Which source feeds
  /// what is the Inputs section's.
  static func showsPointerAndMotion(state: PlayerScreenState, platform: PlatformKind) -> Bool {
    guard state.player.kind == .wiiRemote else { return false }
    if platform == .ios, state.isTouchscreen { return true }
    if state.inputs?.pointerKind == .siriRemoteGyro, state.player.isBound { return true }
    return state.boundPad?.hasGyro == true
  }

  // MARK: Inputs

  static func sourceRowID(_ role: InputRole) -> String { "inputs-\(role.rawValue)" }

  /// What feeds this Wii Remote: Buttons (the device above), then a source per role, then the phones
  /// that are this player's. Absent on a GameCube port, an unbound one, and the on-screen controls
  /// on iOS, whose pointer is the Pointer row below.
  private static func inputsSection(state: PlayerScreenState, actions: PlayerScreenActions, platform: PlatformKind) -> MenuSection? {
    guard let inputs = state.inputs, state.player.isBound, !(inputs.rows.isEmpty && inputs.phones.isEmpty) else { return nil }
    var items: [MenuItem] = []
    if !inputs.rows.isEmpty {
      // An enabled no-op: it names the device the roles below are measured against.
      items.append(MenuItem(
        id: sourceRowID(.buttons), title: InputRole.buttons.title, subtitle: L("The device above. Its buttons are mapped below."),
        icon: "gamecontroller", role: .action({}), badge: inputs.buttons))
    }
    items += inputs.rows.map { row in
      ControllerHubModelBuilder.sourceRow(id: sourceRowID(row.role), row: row, platform: platform) {
        actions.setSourceChoice(row.role, $0)
      }
    }
    for phone in inputs.phones {
      if phone.options.count > 1 {
        items.append(ControllerHubModelBuilder.phoneRoleRow(id: "inputs-phone-\(phone.pid)", phone: phone) {
          actions.setPhoneRole(phone.pid, $0)
        })
      }
      if let mirrors = phone.mirrorsButtons {
        items.append(MenuItem(
          id: "inputs-mirror-\(phone.pid)", title: L("Mirror Buttons"),
          subtitle: String(format: L("%@'s on-screen buttons press this player's buttons too."), phone.name),
          icon: "rectangle.on.rectangle",
          role: .toggle(Binding(get: { mirrors }, set: { actions.setMirrorsButtons(phone.pid, $0) }))))
      }
    }
    return MenuSection(id: "inputs", header: L("Inputs"), items: items)
  }

  /// "Physical Controller", "Physical Controller (edited)", or "Custom" when not known.
  static func profileDisplayName(_ state: PlayerScreenState) -> String {
    guard let name = state.profileName else { return L("Custom") }
    return state.profileEdited ? String(format: L("%@ (edited)"), name) : name
  }

  static func captureRowID(_ row: RemapControlRow) -> String { "control-\(row.id)" }
  static func expressionRowID(_ row: RemapControlRow) -> String { "expression-\(row.id)" }

  // MARK: Device (decision 9: a pushed list, one pick = one assignment)

  static var localDeviceTitle: String {
    PointerMode.usesMouse ? L("Keyboard & Mouse") : L("Touchscreen")
  }

  /// What the Device row shows.
  static func deviceSummary(_ state: PlayerScreenState) -> String {
    switch state.deviceChoice {
    case .noDevice, .automatic:
      return L("No Device")
    case .touchscreen:
      return localDeviceTitle
    case .pad(let qualifier):
      if let pad = state.boundPad { return pad.name }
      let name = qualifierName(qualifier)
      // Only an MFi pad can be "Disconnected"; a DSU device is never in the pad list (decision 11).
      return state.isDisconnected ? String(format: L("%@ (Disconnected)"), name) : name
    }
  }

  /// The Wii pointer modes a touchscreen Wii Remote offers, in row order. The hub's Pointer row uses this list too.
  static let pointerModes: [PointerMode] = [.touchFollow, .touchDrag, .gyro]

  /// The Device list: Auto on a pinned port, None, Touchscreen (iOS), each connected pad, and the
  /// current device when it is a pad that is not connected (a disconnected pad, a DSU device), so the
  /// list can mark it current. The player screen and the hub both build their lists here.
  static func deviceOptions(isPinned: Bool, current: PlayerDeviceChoice, pads: [ConnectedPadState],
                            currentTitle: String, platform: PlatformKind) -> [DeviceOption] {
    var options: [DeviceOption] = []
    if isPinned { options.append(DeviceOption(choice: .automatic, title: L("Auto"))) }
    options.append(DeviceOption(choice: .noDevice, title: L("None")))
    if platform == .ios { options.append(DeviceOption(choice: .touchscreen, title: localDeviceTitle)) }
    // A menu remote (the Siri Remote) never takes a player slot.
    let gameplayPads = pads.filter { !$0.isMenuRemote }
    options += gameplayPads.map { DeviceOption(choice: .pad($0.qualifier), title: $0.name) }
    if case .pad(let qualifier) = current, !gameplayPads.contains(where: { $0.qualifier == qualifier }) {
      options.append(DeviceOption(choice: current, title: currentTitle))
    }
    return options
  }

  static func deviceOptions(state: PlayerScreenState, platform: PlatformKind) -> [DeviceOption] {
    deviceOptions(isPinned: state.isPinned, current: state.deviceChoice, pads: state.pads,
                  currentTitle: deviceSummary(state), platform: platform)
  }

  /// "Xbox Wireless Controller" from `MFi/0/Xbox Wireless Controller`, as the hub shows it.
  private static func qualifierName(_ qualifier: String) -> String {
    qualifier.split(separator: "/", maxSplits: 2).last.map(String.init) ?? qualifier
  }

  private static func deviceSection(state: PlayerScreenState, actions: PlayerScreenActions) -> MenuSection {
    MenuSection(id: "device", items: [
      // The bound device is the badge (the row's value); the subtitle says what the row is for, or
      // that the user pinned the device (pins used to be invisible and permanent).
      MenuItem(
        id: "device", title: L("Device"), subtitle: state.isPinned ? PlayerScreenHelp.devicePinned : PlayerScreenHelp.device,
        icon: state.isPinned ? "pin.fill" : "gamecontroller",
        role: .destination(actions.deviceListDestination()), badge: deviceSummary(state)),
    ])
  }

  // MARK: Profile

  private static func profileSection(state: PlayerScreenState, actions: PlayerScreenActions, platform: PlatformKind) -> MenuSection {
    var items = profileItems(state: state, actions: actions)
    // The mapping as an `.ini`. iOS edits, pastes and shares it (a keyboard and Files); Apple TV
    // reads it, and trades profiles with a computer through the Wi-Fi upload page.
    items.append(MenuItem(
      id: "profile-text", title: platform == .ios ? L("Edit as Text…") : L("View as Text…"),
      subtitle: platform == .ios ? PlayerScreenHelp.editAsText : PlayerScreenHelp.viewAsText, icon: "curlybraces",
      role: .destination(actions.profileTextDestination())))
    return MenuSection(id: "profile", header: L("Profile"), items: items)
  }

  private static func profileItems(state: PlayerScreenState, actions: PlayerScreenActions) -> [MenuItem] {
    [
      MenuItem(
        id: "profile-load", title: L("Load Profile…"), subtitle: PlayerScreenHelp.loadProfile, icon: "tray.and.arrow.down",
        role: .destination(actions.profileListDestination()), badge: profileDisplayName(state)),
      MenuItem(
        id: "profile-save", title: L("Save Profile As…"), subtitle: PlayerScreenHelp.saveProfile, icon: "square.and.arrow.down",
        role: .action(actions.saveProfileAs)),
      MenuItem(
        id: "profile-reset", title: L("Reset to Default Profile"), subtitle: PlayerScreenHelp.resetProfile,
        icon: "arrow.counterclockwise", role: .action(actions.resetProfile), isEnabled: state.deviceChoice != .noDevice),
      // Only where capture works, as a row's Clear: elsewhere nothing could be bound again.
      MenuItem(
        id: "profile-clear-all", title: L("Clear All Buttons"), subtitle: PlayerScreenHelp.clearAll, icon: "xmark.circle",
        role: .destructive(actions.clearAll), isEnabled: state.canCapture),
    ]
  }

  // MARK: Buttons

  private static func buttonSections(state: PlayerScreenState, actions: PlayerScreenActions) -> [MenuSection] {
    var sections: [MenuSection] = []
    if PointerMode.usesMouse, state.isTouchscreen, let hint = captureHint(state) {
      sections.append(MenuSection(id: "buttons-hint", header: localDeviceTitle, items: [helpCaption(id: "buttons-hint", hint)]))
    } else if let hint = captureHint(state) {
      // Enabled no-op: a tvOS List scrolls only by focus, and a disabled row takes none.
      sections.append(MenuSection(id: "buttons-hint", items: [MenuItem(id: "buttons-hint", title: hint, role: .action({}))]))
    }
    // Once per build, not per row.
    let family = DeviceFamily.from(qualifier: state.player.deviceQualifier)
    for (category, rows) in ControlCategory.grouped(state.controls) {
      let captureRows: [MenuItem] = rows.map { row in
        let title = ControlCategory.title(for: row)
        let isArmed = state.armedControlID == row.id
        let isEnabled = state.canCapture && (!state.isCapturing || isArmed)
        if let gesture = MotionGesture.gesture(for: row) {
          return motionRow(
            row, gesture: gesture, title: title, isArmed: isArmed, isEnabled: isEnabled, family: family, state: state,
            actions: actions)
        }
        return MenuItem(
          id: captureRowID(row), title: title,
          role: .custom(AnyView(CaptureRowView(
            title: title, binding: BindingDisplay.text(for: row.expression, family: family), isArmed: isArmed,
            isEnabled: isEnabled, onActivate: { actions.toggleCapture(row) }, onClear: { actions.clearBinding(row) },
            onReset: { actions.resetBinding(row) }))),
          isEnabled: isEnabled,
          onCustomActivate: { actions.toggleCapture(row) })
      }
      let help = helpCaption(id: helpID(category), PlayerScreenHelp.category(category, onTouchscreen: state.isTouchscreen))
      var items = [help] + captureRows
      if state.player.kind == .gameCube, category == .triggers {
        items.insert(MenuItem(id: "gc-trigger-settings", title: L("GameCube Triggers…"), icon: "slider.horizontal.3",
                              role: .destination(AnyView(GameCubeTriggerSettings(
                                player: state.player, settings: state.advanced.filter { $0.groupId == 4 }.flatMap(\.settings),
                                setValue: actions.setNumericSetting)))), at: 1)
        // Older profiles deliberately survive upgrades. Offer to fill only missing digital rows.
        if state.canCapture {
          let repairs = triggerRepairs(rows)
          if !repairs.isEmpty {
            items.insert(MenuItem(id: "gc-trigger-repair", title: L("Bind Missing Clicks to Analog Triggers"),
                                  role: .action({ for (row, expression) in repairs { actions.setBinding(row, expression) } })), at: 2)
          }
        }
      }
      sections.append(MenuSection(id: "buttons-\(category.id)", header: category.title, items: items))
    }
    return sections
  }

  /// A Shake, Tilt or Swing row: it opens the list of what can drive it (`motionChoices`), not a
  /// capture. Never a `.picker`: a pad's left/right steps a picker through its options, and stepping
  /// onto "Press a button…" would arm a capture (which then binds the very d-pad press), as stepping
  /// onto "Not bound" would clear the row. A choice is made only by selecting its row.
  ///
  /// The same id as a capture row, so an armed "Press a button…" locks the screen to it the same
  /// way; activating the armed row cancels the capture, as a capture row's does. A device without
  /// an accelerometer gets no gesture choice, and the row says why.
  private static func motionRow(
    _ row: RemapControlRow, gesture: MotionGesture, title: String, isArmed: Bool, isEnabled: Bool, family: DeviceFamily,
    state: PlayerScreenState, actions: PlayerScreenActions
  ) -> MenuItem {
    let selected = MotionRowChoice.selected(row: row, gesture: gesture, accelerometer: state.accelerometer, isArmed: isArmed)
    let subtitle = state.canCapture && state.accelerometer == nil ? MotionGesture.unavailableReason : nil
    let badge = motionChoiceTitle(selected, row: row, gesture: gesture, family: family)
    if isArmed {
      return MenuItem(
        id: captureRowID(row), title: title, subtitle: subtitle, role: .action { actions.toggleCapture(row) },
        badge: badge, isEnabled: isEnabled)
    }
    return MenuItem(
      id: captureRowID(row), title: title, subtitle: subtitle,
      role: .destination(AnyView(MotionChoiceListView(title: title) { onPick in
        motionChoices(row, gesture: gesture, family: family, state: state, actions: actions, onPick: onPick)
      })),
      badge: badge, isEnabled: isEnabled, showsChevron: true)
  }

  private static func motionChoiceTitle(
    _ choice: MotionRowChoice, row: RemapControlRow, gesture: MotionGesture, family: DeviceFamily
  ) -> String {
    switch choice {
    case .gesture: return gesture.title
    case .button: return L("Press a button…")
    case .current: return BindingDisplay.text(for: row.expression, family: family)
    case .unbound: return L("Not bound")
    }
  }

  static func motionChoiceID(_ row: RemapControlRow, _ choice: MotionRowChoice) -> String { "\(captureRowID(row))#\(choice)" }

  /// A motion row's choices, one row each, the current one checked and focused. Selecting a row is
  /// the only thing that acts: the gesture writes its expression, "Press a button…" arms the usual
  /// capture, "Not bound" clears, and what the row already holds changes nothing. `onPick` then
  /// closes the list.
  static func motionChoices(
    _ row: RemapControlRow, gesture: MotionGesture, family: DeviceFamily, state: PlayerScreenState,
    actions: PlayerScreenActions, onPick: @escaping () -> Void
  ) -> MenuModel {
    let selected = MotionRowChoice.selected(row: row, gesture: gesture, accelerometer: state.accelerometer, isArmed: false)
    let options = MotionRowChoice.options(selected: selected, hasAccelerometer: state.accelerometer != nil)
    let items = options.map { choice in
      MenuItem(
        id: motionChoiceID(row, choice), title: motionChoiceTitle(choice, row: row, gesture: gesture, family: family),
        icon: choice == selected ? "checkmark" : nil,
        role: .action {
          if choice != selected {
            switch choice {
            case .gesture:
              if let accelerometer = state.accelerometer { actions.setBinding(row, gesture.expression(accelerometer)) }
            case .button:
              actions.toggleCapture(row)
            case .unbound:
              actions.clearBinding(row)
            case .current:
              break
            }
          }
          onPick()
        })
    }
    return MenuModel(
      sections: [MenuSection(id: "motion-choices", footer: state.accelerometer == nil ? MotionGesture.unavailableReason : nil, items: items)],
      focusRequest: motionChoiceID(row, selected))
  }

  static func helpID(_ category: ControlCategory) -> String { "help-\(category.id)" }

  /// A caption row: text only, never focused (`isEnabled` false, so a pad's focus walks past it and
  /// tvOS skips it), and visible whenever the rows around it are. It reads as a caption because it
  /// is one `Text` in the caption style, not a disabled button.
  private static func helpCaption(id: String, _ text: String) -> MenuItem {
    MenuItem(id: id, title: text, role: .custom(AnyView(PlayerHelpCaption(text: text))), isEnabled: false)
  }

  /// Why capture is impossible, or nil when it is possible (decision 11).
  private static func captureHint(_ state: PlayerScreenState) -> String? {
    switch state.deviceChoice {
    case .noDevice, .automatic: return L("Choose a device to bind its buttons.")
    case .touchscreen:
      if PointerMode.usesMouse {
        return state.player.kind == .wiiRemote
          ? L("Click or press Z for A. Press X for B. Use WASD for the Nunchuk stick, C and V for C and Z, arrows for the D-pad, Q and E for − and +, and 1 and 2 for the numbered buttons.")
          : L("Click or press Z for A. Press X for B. Use WASD for the stick, arrows for the D-pad, C and V for X and Y, 1 for Z, Q and E for the triggers, and Return for Start.")
      }
      return L("On-Screen Controls are laid out with Edit Layout.")
    case .pad: return state.isDisconnected ? L("Connect this controller to capture buttons.") : nil
    }
  }

  // MARK: Pointer & Motion

  private static func pointerSection(state: PlayerScreenState, actions: PlayerScreenActions, platform: PlatformKind) -> MenuSection {
    guard state.isTouchscreen, platform == .ios else {
      return MenuSection(id: "pointer", header: L("Pointer & Motion"), items: padPointerItems(state: state, actions: actions))
    }
    if PointerMode.usesMouse {
      return MenuSection(id: "pointer", header: L("Pointer"), items: [
        helpCaption(id: "pointer-mouse", L("Move the mouse over the game to aim.")),
      ])
    }
    let motion = state.pointerMotion
    let modeSubtitle = [state.inputs?.pointerHeadline, motion.pointerIsThisGameOnly ? L("This game only") : nil]
      .compactMap { $0 }.joined(separator: " · ")
    var items = [
      MenuItem(
        id: "pointer-mode", title: L("Pointer"), subtitle: modeSubtitle.isEmpty ? nil : modeSubtitle,
        icon: motion.pointerMode.systemImage,
        role: .picker(options: Self.pointerModes.map { ($0.title, AnyHashable($0)) }, selection: Binding(
          get: { AnyHashable(motion.pointerMode) },
          set: { if let mode = $0.base as? PointerMode { actions.setPointerMode(mode) } }))),
      MenuItem(id: "pointer-recenter", title: L("Recenter Pointer"), icon: "scope", role: .action(actions.recenterPointer)),
    ]
    if motion.pointerMode == .touchDrag, motion.usesProgrammaticOverlay {
      items.append(sensitivityItem(
        title: L("Drag Sensitivity"), choices: PointerMotionState.dragGainChoices, current: motion.dragGain,
        set: actions.setDragGain))
    }
    if motion.pointerMode == .gyro {
      // Decision 4: a multiplier on the gyro pointer's constants. Decision 7: invert only here,
      // because only the gyro pointer reads the invert keys.
      items.append(sensitivityItem(
        title: L("Gyro Sensitivity"), choices: PointerMotionState.gyroSensitivityChoices,
        current: motion.gyroSensitivity, set: actions.setGyroSensitivity))
      items.append(MenuItem(
        id: "pointer-invert-x", title: L("Invert X"), icon: "arrow.left.and.right",
        role: .toggle(Binding(get: { motion.invertX }, set: { actions.setInvertX($0) }))))
      items.append(MenuItem(
        id: "pointer-invert-y", title: L("Invert Y"), icon: "arrow.up.and.down",
        role: .toggle(Binding(get: { motion.invertY }, set: { actions.setInvertY($0) }))))
    }
    items.append(MenuItem(
      id: "pointer-shake", title: L("Shake to Wiggle"), subtitle: L("Shaking the device shakes the Wii Remote."),
      icon: "iphone.radiowaves.left.and.right",
      role: .toggle(Binding(get: { motion.shakeToWiggle }, set: { actions.setShakeToWiggle($0) }))))
    items.append(MenuItem(
      id: "pointer-advanced", title: L("Advanced Motion…"), icon: "gyroscope",
      role: .destination(actions.advancedMotionDestination()),
      description: L("Smoothing, dead zones and the motion sensor's own options.")))
    return MenuSection(id: "pointer", header: L("Pointer & Motion"), items: items)
  }

  /// A pad's port (or a tvOS Wii Remote on the idle touchscreen device): only what the pointer's
  /// source reads. The pad's own gyro: the motion switch, which reveals its axis settings. The Siri
  /// Remote's gyro: recenter, sensitivity and invert.
  private static func padPointerItems(state: PlayerScreenState, actions: PlayerScreenActions) -> [MenuItem] {
    let hasGyro = state.boundPad?.hasGyro == true
    // No Inputs model (a reader that predates it): a gyro pad aims with its own gyro.
    let kind = state.inputs?.pointerKind ?? (hasGyro ? .ownGyro : PlayerInputsModel.PointerKind.none)
    var items: [MenuItem] = []
    switch kind {
    case .ownGyro where hasGyro:
      items.append(MenuItem(
        id: "pointer-motion", title: L("Aim with Controller Motion"), subtitle: L("The controller's gyro moves the Wii pointer."),
        icon: "gyroscope",
        role: .toggle(Binding(get: { state.motionPointerEnabled }, set: { actions.setMotionPointer($0) }))))
      if state.motionPointerEnabled {
        items += padPointerAxes(state: state, actions: actions)
      }
    case .siriRemoteGyro:
      // The remote's motion is integrated by the app (`RemotePointerBinding`): the same sensitivity and
      // invert keys as the phone-gyro pointer, and a recenter, since a relative pointer drifts.
      let motion = state.pointerMotion
      items.append(MenuItem(id: "pointer-recenter", title: L("Recenter Pointer"), icon: "scope", role: .action(actions.recenterPointer)))
      items.append(sensitivityItem(
        title: L("Gyro Sensitivity"), choices: PointerMotionState.gyroSensitivityChoices,
        current: motion.gyroSensitivity, set: actions.setGyroSensitivity))
      items.append(MenuItem(
        id: "pointer-invert-x", title: L("Invert X"), icon: "arrow.left.and.right",
        role: .toggle(Binding(get: { motion.invertX }, set: { actions.setInvertX($0) }))))
      items.append(MenuItem(
        id: "pointer-invert-y", title: L("Invert Y"), icon: "arrow.up.and.down",
        role: .toggle(Binding(get: { motion.invertY }, set: { actions.setInvertY($0) }))))
    default:
      break
    }
    return items + motionAxisItems(state: state, actions: actions)
  }

  private static func padPointerAxes(state: PlayerScreenState, actions: PlayerScreenActions) -> [MenuItem] {
    return state.advanced.flatMap(\.settings).filter(isPadPointerAxis).map { setting in
      let horizontal = setting.coreName == "Invert X"
      var item = settingItem(setting, sensorBarOnTop: state.isSensorBarOnTop, actions: actions)
      item.title = horizontal ? L("Invert X") : L("Invert Y")
      item.icon = horizontal ? "arrow.left.and.right" : "arrow.up.and.down"
      return item
    }
  }

  private static func isPadPointerAxis(_ setting: NumericSettingState) -> Bool {
    setting.owner == .wiimote && setting.groupId == AdvancedSettingGroups.imuPointGroup
      && (setting.coreName == "Invert X" || setting.coreName == "Invert Y")
  }

  static let motionAxesRowID = "motion-axes"

  /// "Motion Axes" on a port whose pad has motion sensors: a row that opens the six per-axis
  /// switches (gyroscope: pitch, roll, yaw; accelerometer: sideways, lengthwise, vertical). They
  /// reverse what the game's Wii Remote feels, pointer and swings alike, for a pad whose sensor
  /// reads an axis the other way round. The badge counts the ones that are on, so a flipped axis is
  /// visible while the list is closed.
  private static func motionAxisItems(state: PlayerScreenState, actions: PlayerScreenActions) -> [MenuItem] {
    guard state.boundPad?.hasGyro == true else { return [] }
    let axes = state.advanced.flatMap(\.settings).filter(AdvancedSettingGroups.isMotionAxis)
    guard !axes.isEmpty else { return [] }
    let flipped = axes.filter { $0.value != 0 }.count
    var items = [MenuItem(
      id: motionAxesRowID, title: L("Motion Axes"),
      subtitle: L("If swings, tilts or twists go the wrong way, reverse that axis here."),
      icon: state.showsMotionAxes ? "chevron.up" : "chevron.down", role: .action(actions.toggleMotionAxes),
      badge: flipped == 0 ? L("Standard") : String(format: L("%d reversed"), flipped))]
    if state.showsMotionAxes {
      items += axes.map { settingItem($0, sensorBarOnTop: state.isSensorBarOnTop, actions: actions) }
    }
    return items
  }

  /// The mode's sensitivity row (drag gain or gyro multiplier): a stepped multiplier, one compact
  /// row on tvOS.
  private static func sensitivityItem(
    title: String, choices: [Double], current: Double, set: @escaping (Double) -> Void
  ) -> MenuItem {
    MenuItem(
      id: "pointer-sensitivity", title: title, icon: "dial.medium",
      role: .picker(
        options: choices.map { ("×" + NumericSettingSteps.label($0, suffix: ""), AnyHashable($0)) },
        selection: Binding(
          get: { AnyHashable(PointerMotionState.snapped(current, to: choices)) },
          set: { if let value = $0.base as? Double { set(value) } })),
      isCompactOnTV: true)
  }

  // MARK: Advanced

  private static func advancedSections(state: PlayerScreenState, actions: PlayerScreenActions) -> [MenuSection] {
    var sections = [MenuSection(id: "advanced", header: L("Advanced"), items: [
      MenuItem(
        id: "advanced-toggle", title: state.showsAdvanced ? L("Hide Advanced") : L("Show Advanced"),
        icon: state.showsAdvanced ? "chevron.up" : "chevron.down", role: .action(actions.toggleAdvanced)),
    ])]
    guard state.showsAdvanced else { return sections }
    for group in state.advanced {
      // The pointer's two axes and the six motion axes have their own rows in Pointer & Motion on a
      // pad's port; a port without that section (the touchscreen's) keeps the motion axes here.
      let ownsMotionAxes = state.boundPad?.hasGyro == true
      let settings = group.settings.filter { !isPadPointerAxis($0) && !(ownsMotionAxes && AdvancedSettingGroups.isMotionAxis($0)) }
      guard !settings.isEmpty else { continue }
      var items = settings.map { settingItem($0, sensorBarOnTop: state.isSensorBarOnTop, actions: actions) }
      if let offset = settings.first(where: isVerticalOffset), !offset.isExpression, offset.value != offset.defaultValue {
        items.append(MenuItem(
          id: "advanced-reset-vertical-offset", title: L("Reset Vertical Offset"),
          subtitle: String(format: L("Back to %@, the default."), NumericSettingSteps.label(offset.defaultValue, suffix: offset.suffix)),
          icon: "arrow.counterclockwise", role: .action({ actions.setNumericSetting(offset, offset.defaultValue) })))
      }
      sections.append(MenuSection(id: "advanced-\(group.owner)-\(group.groupId)", header: group.title, items: items))
    }
    if !state.controls.isEmpty {
      // Readable names, as the capture rows show them; the editor a row pushes holds the raw text.
      let family = DeviceFamily.from(qualifier: state.player.deviceQualifier)
      let expressionRows: [MenuItem] = state.controls.map { row in
        MenuItem(
          id: expressionRowID(row), title: ControlCategory.title(for: row),
          subtitle: BindingDisplay.text(for: row.expression, family: family),
          role: .destination(actions.expressionDestination(row)))
      }
      let help = helpCaption(id: "help-expressions", PlayerScreenHelp.rawBindings)
      sections.append(MenuSection(id: "advanced-expressions", header: L("Raw Bindings"), items: [help] + expressionRows))
    }
    return sections
  }

  /// The Wii Remote pointer's Vertical Offset, which the core leaves unexplained.
  static func isVerticalOffset(_ setting: NumericSettingState) -> Bool {
    setting.owner == .wiimote && setting.groupId == AdvancedSettingGroups.pointerGroup
      && setting.coreName == AdvancedSettingGroups.verticalOffsetName
  }

  /// What a setting's row says under its name: the core's explanation, or that an expression drives
  /// it. nil when the core has no explanation. Vertical Offset gets the app's own, naming the Sensor
  /// Bar Position because the core flips the offset's sign when the bar is at the bottom.
  static func settingSubtitle(_ setting: NumericSettingState, sensorBarOnTop: Bool = false) -> String? {
    if setting.isExpression { return L("Set by an expression") }
    if isVerticalOffset(setting) {
      return sensorBarOnTop
        ? L("Height of the emulated sensor bar. The default, 10 cm, keeps the pointer where you aim. Sensor Bar Position (Settings → Wii) is Top.")
        : L("Height of the emulated sensor bar. The default, 10 cm, keeps the pointer where you aim. Sensor Bar Position (Settings → Wii) is Bottom, which applies this value the other way up.")
    }
    return setting.explanation.isEmpty ? nil : setting.explanation
  }

  private static func settingItem(_ setting: NumericSettingState, sensorBarOnTop: Bool, actions: PlayerScreenActions) -> MenuItem {
    let subtitle = settingSubtitle(setting, sensorBarOnTop: sensorBarOnTop)
    if setting.isExpression {
      // Enabled no-op so tvOS focus can reach it; editing an expression-driven value here would
      // silently replace the expression.
      return MenuItem(id: setting.id, title: setting.name, subtitle: subtitle, role: .action({}))
    }
    if setting.isToggle {
      return MenuItem(
        id: setting.id, title: setting.name, subtitle: subtitle,
        role: .toggle(Binding(get: { setting.value != 0 }, set: { actions.setNumericSetting(setting, $0 ? 1 : 0) })))
    }
    let values = NumericSettingSteps.values(for: setting)
    let selected = NumericSettingSteps.nearest(to: setting.value, in: values)
    return MenuItem(
      id: setting.id, title: setting.name, subtitle: subtitle,
      role: .picker(
        options: values.map { (NumericSettingSteps.label($0, suffix: setting.suffix), AnyHashable($0)) },
        selection: Binding(
          get: { AnyHashable(selected) },
          set: { if let value = $0.base as? Double { actions.setNumericSetting(setting, value) } })),
      isCompactOnTV: true)
  }

  // MARK: Capture lock

  /// While a capture is armed only the armed row responds. On tvOS a pad's d-pad drives native
  /// focus, which then has nowhere to go; touch cannot change the device under a running capture.
  private static func lockedToTheArmedRow(_ model: MenuModel, armedControlID: String?) -> MenuModel {
    guard let armedControlID else { return model }
    let armedItemID = "control-\(armedControlID)"
    var locked = model
    for section in locked.sections.indices {
      for item in locked.sections[section].items.indices where locked.sections[section].items[item].id != armedItemID {
        locked.sections[section].items[item].isEnabled = false
      }
    }
    return locked
  }
}

/// A help caption row's view (`PlayerScreenModelBuilder.helpCaption`).
struct PlayerHelpCaption: View {
  let text: String

  var body: some View {
    #if os(tvOS)
    Text(text)
      .icubeText(.detail)
      .foregroundStyle(ICubeDesign.color(.textSecondary))
      .padding(.horizontal, ICubeDesign.Spacing.m.rawValue)
      .fixedSize(horizontal: false, vertical: true)
    #else
    Text(text)
      .font(.footnote)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    #endif
  }
}
