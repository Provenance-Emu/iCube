// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// One short, stable identifier for a set of emulation settings.
///
/// Two play sessions are only comparable when they ran with the same settings. Filtering a Sentry
/// query on a dozen `cfg.*` tags is tedious, so the session summary also carries this fingerprint:
/// equal settings give an equal value on every device and in every build, so "same game class,
/// same device, same fingerprint, new build is slower" is one group-by.
///
/// The hash is FNV-1a (64-bit) over the sorted `key=value` pairs. `Hasher` is seeded per launch
/// and so cannot be used. It is not a secret and not an identifier of a person or a device: the
/// input is only the settings labels that are sent alongside it.
enum PerfSettingsFingerprint {
  private static let offsetBasis: UInt64 = 0xCBF2_9CE4_8422_2325
  private static let prime: UInt64 = 0x0000_0100_0000_01B3
  private static let hexDigits = 16

  /// `key=value` pairs joined by `;`, keys sorted, so dictionary order never changes the result.
  static func canonical(_ settings: [String: String]) -> String {
    settings.keys.sorted().map { "\($0)=\(settings[$0] ?? "")" }.joined(separator: ";")
  }

  /// 16 lowercase hex digits.
  static func hash(_ settings: [String: String]) -> String {
    var hash = offsetBasis
    for byte in canonical(settings).utf8 {
      hash ^= UInt64(byte)
      hash = hash &* prime
    }
    let hex = String(hash, radix: 16)
    return String(repeating: "0", count: max(0, hexDigits - hex.count)) + hex
  }
}

/// The tags and attributes one play session's performance summary carries. Pure, so the App Store
/// rule (no game identity) and the settings handling are covered by tests without the SDK.
enum EmulationPerfSessionTags {
  static let settingsPrefix = "cfg."

  /// - Parameters:
  ///   - settingsAtStart: `DOLPerfBridge.settingsSnapshot()` taken once the game booted.
  ///   - settingsAtEnd: the later read kept by `settingsObservation` (nil if none); a difference means the numbers mix two setups.
  ///   - thermalPeak: highest `ProcessInfo.ThermalState.rawValue` seen while sampling.
  ///   - lowPower: Low Power Mode was on for at least one sample.
  static func build(platform: String, settingsAtStart: [String: String], settingsAtEnd: [String: String]?,
                    thermalPeak: Int, lowPower: Bool) -> [String: String] {
    var tags: [String: String] = [
      "platform": platform,
      "settings_fp": PerfSettingsFingerprint.hash(settingsAtStart),
      "settings_changed": settingsAtEnd.map { $0 == settingsAtStart ? "no" : "yes" } ?? "unknown",
      "thermal_peak": thermalLabel(thermalPeak),
      "low_power": lowPower ? "on" : "off",
    ]
    for (key, value) in settingsAtStart {
      tags[settingsPrefix + key] = value
    }
    return tags
  }

  /// The later read to compare with the start. The first read that differs from the start is kept,
  /// so a setting changed and then put back still marks the session as mixed.
  static func settingsObservation(kept: [String: String]?, latest: [String: String],
                                  atStart: [String: String]) -> [String: String] {
    if let kept, kept != atStart { return kept }
    return latest
  }

  static func thermalLabel(_ rawValue: Int) -> String {
    switch rawValue {
    case ..<1: "nominal"
    case 1: "fair"
    case 2: "serious"
    default: "critical"
    }
  }

  /// Share of samples, in percent, that ran below `threshold` (a speed ratio where 1 is full speed).
  static func slowPercent(_ speed: [Double], threshold: Double) -> Double {
    guard !speed.isEmpty else { return 0 }
    return Double(speed.count(where: { $0 < threshold })) * 100 / Double(speed.count)
  }

  /// Nearest-rank percentile of unsorted samples; 0 when empty.
  static func percentile(_ samples: [Double], _ fraction: Double) -> Double {
    guard !samples.isEmpty else { return 0 }
    let sorted = samples.sorted()
    let index = max(0, min(sorted.count - 1, Int((Double(sorted.count) * fraction).rounded(.up)) - 1))
    return sorted[index]
  }
}
