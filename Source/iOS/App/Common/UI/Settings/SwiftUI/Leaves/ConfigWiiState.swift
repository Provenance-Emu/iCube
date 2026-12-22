// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Value ranges of the two Wii Remote sliders (the SYSCONF's own limits).
enum ConfigWiiLimits {
  static let sensorBarSensitivity: ClosedRange<Double> = 1 ... 5
  /// SYSCONF_SPEAKER_VOLUME holds the console's raw 0 to 127, as on desktop Dolphin; rows show and write it unscaled.
  static let speakerVolume: ClosedRange<Double> = 0 ... 127
  /// The console's factory level (0x58).
  static let speakerVolumeDefault = 88
  /// tvOS moves one step per press, so it steps coarsely (88 and 127 stay reachable); the iOS slider is exact.
  #if os(tvOS)
  static let speakerVolumeStep: Double = 8
  #else
  static let speakerVolumeStep: Double = 1
  #endif
  /// MAIN_WII_SPEAK_VOLUME_MODIFIER, dB; the desktop slider's range.
  static let wiiSpeakVolumeDb: ClosedRange<Double> = -50 ... 50
}

/// Snapshot of Config for the Wii screen. Defaults match the old view's `@State` defaults.
struct ConfigWiiState: Equatable {
  var pal60 = false
  var widescreen = false
  var screensaver = false
  /// English.
  var language = 1
  /// Stereo.
  var soundMode = 1
  /// Bottom.
  var sensorBarPosition = 0
  var sensorBarSensitivity = 2
  var speakerVolume = ConfigWiiLimits.speakerVolumeDefault
  var wiimoteRumble = true
  var touchpadIRFollowWithoutClick = false
  var skylanderPortal = false
  var keyboard = false
  var wiilink = false
  var sdCard = false
  var sdWrites = false
  var sdFolderSync = false
  var wiiSpeak = false
  /// Dolphin ships Wii Speak muted; the toggle is what makes it capture.
  var wiiSpeakMuted = true
  var wiiSpeakVolumeDb = 0
}

/// The UserDefaults key the touchpad IR setting is stored under; defined once so the host's read and write cannot drift.
enum ConfigWiiDefaultsKey {
  static let touchpadIRFollowWithoutClick = "touchpad_ir_follow_without_click"
}

/// One user edit. The host applies it to its snapshot AND to Config; the builder only emits it.
enum ConfigWiiChange: Equatable {
  case pal60(Bool)
  case widescreen(Bool)
  case screensaver(Bool)
  case language(Int)
  case soundMode(Int)
  case sensorBarPosition(Int)
  case sensorBarSensitivity(Int)
  case speakerVolume(Int)
  case wiimoteRumble(Bool)
  case touchpadIRFollowWithoutClick(Bool)
  case skylanderPortal(Bool)
  case keyboard(Bool)
  case wiilink(Bool)
  case sdCard(Bool)
  case sdWrites(Bool)
  case sdFolderSync(Bool)
  case wiiSpeak(Bool)
  case wiiSpeakMuted(Bool)
  case wiiSpeakVolumeDb(Int)
}
