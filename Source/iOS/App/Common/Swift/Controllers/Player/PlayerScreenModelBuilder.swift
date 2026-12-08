// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

/// Builds one player's screen (controller hub spec, "Player screen"):
/// - Device (a pushed list), then Profile.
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
  static func make(state: PlayerScreenState, actions: PlayerScreenActions, platform: PlatformKind) -> MenuModel {
    var sections = [deviceSection(state: state, actions: actions), profileSection(state: state, actions: actions, platform: platform)]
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

  /// Wii ports where something can drive the pointer: the device's motion or touch (iOS), a pad's own
  /// gyro, or, on a bound Wii Remote 1, whatever its pointer source says (including that nothing can,
  /// and why).
  static func showsPointerAndMotion(state: PlayerScreenState, platform: PlatformKind) -> Bool {
    guard state.player.kind == .wiiRemote else { return false }
    if platform == .ios, state.isTouchscreen { return true }
    if state.pointerSource != nil, state.player.isBound { return true }
    return state.boundPad?.hasGyro == true
  }

  /// "Physical Controller", "Physical Controller (edited)", or "Custom" when not known.
  static func profileDisplayName(_ state: PlayerScreenState) -> String {
    guard let name = state.profileName else { return L("Custom") }
    return state.profileEdited ? String(format: L("%@ (edited)"), name) : name
  }

  static func captureRowID(_ row: RemapControlRow) -> String { "control-\(row.id)" }
  static func expressionRowID(_ row: RemapControlRow) -> String { "expression-\(row.id)" }

  // MARK: Device (decision 9: a pushed list, one pick = one assignment)

  /// What the Device row shows.
  static func deviceSummary(_ state: PlayerScreenState) -> String {
    switch state.deviceChoice {
    case .noDevice, .automatic:
      return L("No Device")
    case .touchscreen:
      return L("Touchscreen")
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
    if platform == .ios { options.append(DeviceOption(choice: .touchscreen, title: L("Touchscreen"))) }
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
    if let hint = captureHint(state) {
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
      sections.append(MenuSection(id: "buttons-\(category.id)", header: category.title, items: [help] + captureRows))
    }
    return sections
  }

  /// A Shake, Tilt or Swing row: a picker of what drives it, not a capture (`MotionGesture`). The
  /// same id as a capture row, so an armed "Press a button…" locks the screen to it the same way.
  /// A device without an accelerometer gets no gesture choice, and the row says why.
  private static func motionRow(
    _ row: RemapControlRow, gesture: MotionGesture, title: String, isArmed: Bool, isEnabled: Bool, family: DeviceFamily,
    state: PlayerScreenState, actions: PlayerScreenActions
  ) -> MenuItem {
    let selected = MotionRowChoice.selected(row: row, gesture: gesture, accelerometer: state.accelerometer, isArmed: isArmed)
    // What the row holds whatever is armed: under an armed capture, picking it cancels the capture.
    let held = MotionRowChoice.selected(row: row, gesture: gesture, accelerometer: state.accelerometer, isArmed: false)
    let options = MotionRowChoice.options(selected: selected, hasAccelerometer: state.accelerometer != nil, held: held)
    let label = { (choice: MotionRowChoice) -> String in
      switch choice {
      case .gesture: return gesture.title
      case .button: return L("Press a button…")
      case .current: return BindingDisplay.text(for: row.expression, family: family)
      case .unbound: return L("Not bound")
      }
    }
    return MenuItem(
      id: captureRowID(row), title: title,
      subtitle: state.canCapture && state.accelerometer == nil ? MotionGesture.unavailableReason : nil,
      role: .picker(
        options: options.map { (label($0), AnyHashable($0)) },
        selection: Binding(
          get: { AnyHashable(selected) },
          set: { picked in
            guard let choice = picked.base as? MotionRowChoice, choice != selected else { return }
            // Back to what the row had: the capture ends and nothing is written.
            if isArmed, choice == held { return actions.toggleCapture(row) }
            switch choice {
            case .gesture:
              if let accelerometer = state.accelerometer { actions.setBinding(row, gesture.expression(accelerometer)) }
            case .button:
              actions.toggleCapture(row)
            case .current:
              // Listed only as what the row holds: unarmed it is the selection, armed it cancelled above.
              break
            case .unbound:
              actions.clearBinding(row)
            }
          })),
      isEnabled: isEnabled, isCompactOnTV: true)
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
    case .touchscreen: return L("On-Screen Controls are laid out with Edit Layout.")
    case .pad: return state.isDisconnected ? L("Connect this controller to capture buttons.") : nil
    }
  }

  // MARK: Pointer & Motion

  private static func pointerSection(state: PlayerScreenState, actions: PlayerScreenActions, platform: PlatformKind) -> MenuSection {
    guard state.isTouchscreen, platform == .ios else {
      return MenuSection(id: "pointer", header: L("Pointer & Motion"), items: padPointerItems(state: state, actions: actions))
    }
    let motion = state.pointerMotion
    let modeSubtitle = [state.pointerSource?.headline, motion.pointerIsThisGameOnly ? L("This game only") : nil]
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

  /// A pad's port (or tvOS Wii Remote 1 on the idle touchscreen device). Wii Remote 1 gets its Pointer
  /// Source row and then only what the selected source reads. On other ports, the motion switch
  /// selects the gyro pointer and reveals its axis settings.
  private static func padPointerItems(state: PlayerScreenState, actions: PlayerScreenActions) -> [MenuItem] {
    let motionToggle = { (subtitle: String?) in
      MenuItem(
        id: "pointer-motion", title: L("Aim with Controller Motion"), subtitle: subtitle ?? L("The controller's gyro moves the Wii pointer."),
        icon: "gyroscope",
        role: .toggle(Binding(get: { state.motionPointerEnabled }, set: { actions.setMotionPointer($0) })))
    }
    guard let source = state.pointerSource else {
      let label = state.boundPad.map { String(format: L("Pointer: %@"), PointerSource.padGyro(padName: $0.name).label(deviceModel: "")) }
      var items = [motionToggle(label)]
      if state.motionPointerEnabled {
        items += padPointerAxes(state: state, actions: actions)
      }
      return items + motionAxisItems(state: state, actions: actions)
    }
    var items = [ControllerHubModelBuilder.pointerSourceRow(id: "pointer-source", source: source, setOverride: actions.setPointerSourceOverride)]
    switch source.source {
    case .padGyro where state.boundPad?.hasGyro == true:
      items.append(motionToggle(nil))
      items += padPointerAxes(state: state, actions: actions)
      items += motionAxisItems(state: state, actions: actions)
    case .remoteGyro:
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
    return items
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
