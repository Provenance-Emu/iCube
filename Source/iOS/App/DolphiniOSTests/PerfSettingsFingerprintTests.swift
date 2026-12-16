// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest
@testable import iCube

final class PerfSettingsFingerprintTests: XCTestCase {
  // Reference values are FNV-1a 64 of the canonical string, computed outside the app, so a change to
  // the hash or to the canonical form (which would split every dashboard series) fails here.
  func testHashMatchesReferenceVectors() {
    XCTAssertEqual(PerfSettingsFingerprint.hash([:]), "cbf29ce484222325")
    XCTAssertEqual(PerfSettingsFingerprint.hash(["a": "1"]), "e650e41904922b36")
    XCTAssertEqual(PerfSettingsFingerprint.hash(["a": "1", "b": "2"]), "21ec9caa03ad2acc")
  }

  func testCanonicalFormSortsKeys() {
    XCTAssertEqual(PerfSettingsFingerprint.canonical(["b": "2", "a": "1"]), "a=1;b=2")
    XCTAssertEqual(PerfSettingsFingerprint.canonical([:]), "")
  }

  func testHashIsSixteenHexDigitsAndChangesWithAValue() {
    let base = ["efb_scale": "2", "gfx_backend": "Metal"]
    let changed = ["efb_scale": "3", "gfx_backend": "Metal"]
    XCTAssertEqual(PerfSettingsFingerprint.hash(base).count, 16)
    XCTAssertEqual(PerfSettingsFingerprint.hash(base), PerfSettingsFingerprint.hash(base))
    XCTAssertNotEqual(PerfSettingsFingerprint.hash(base), PerfSettingsFingerprint.hash(changed))
  }

  func testTagsCarryPlatformFingerprintAndPrefixedSettings() {
    let settings = ["efb_scale": "2", "cpu_core": "4"]
    let tags = EmulationPerfSessionTags.build(
      platform: "gamecube", settingsAtStart: settings, settingsAtEnd: settings, thermalPeak: 0, lowPower: false)
    XCTAssertEqual(tags["platform"], "gamecube")
    XCTAssertEqual(tags["settings_fp"], PerfSettingsFingerprint.hash(settings))
    XCTAssertEqual(tags["cfg.efb_scale"], "2")
    XCTAssertEqual(tags["cfg.cpu_core"], "4")
    XCTAssertEqual(tags["settings_changed"], "no")
    XCTAssertEqual(tags["thermal_peak"], "nominal")
    XCTAssertEqual(tags["low_power"], "off")
  }

  func testTagsNeverNameTheGame() {
    let tags = EmulationPerfSessionTags.build(
      platform: "wii", settingsAtStart: ["efb_scale": "1"], settingsAtEnd: nil, thermalPeak: 3, lowPower: true)
    XCTAssertTrue(SentryEventScrubber.strippedTags.isDisjoint(with: tags.keys))
    XCTAssertEqual(tags["settings_changed"], "unknown")
    XCTAssertEqual(tags["thermal_peak"], "critical")
    XCTAssertEqual(tags["low_power"], "on")
  }

  func testSettingsChangedMidSessionIsFlagged() {
    let tags = EmulationPerfSessionTags.build(
      platform: "wii", settingsAtStart: ["efb_scale": "1"], settingsAtEnd: ["efb_scale": "3"], thermalPeak: 1,
      lowPower: false)
    XCTAssertEqual(tags["settings_changed"], "yes")
    XCTAssertEqual(tags["cfg.efb_scale"], "1")
    XCTAssertEqual(tags["thermal_peak"], "fair")
  }

  func testASettingChangedAndPutBackStillCountsAsChanged() {
    let start = ["efb_scale": "1"]
    let other = ["efb_scale": "3"]
    XCTAssertEqual(EmulationPerfSessionTags.settingsObservation(kept: nil, latest: start, atStart: start), start)
    XCTAssertEqual(EmulationPerfSessionTags.settingsObservation(kept: start, latest: other, atStart: start), other)
    XCTAssertEqual(EmulationPerfSessionTags.settingsObservation(kept: other, latest: start, atStart: start), other)
  }

  func testSlowPercentCountsSamplesBelowTheThreshold() {
    XCTAssertEqual(EmulationPerfSessionTags.slowPercent([], threshold: 0.95), 0)
    XCTAssertEqual(EmulationPerfSessionTags.slowPercent([1.0, 1.0, 0.9, 0.5], threshold: 0.95), 50)
    XCTAssertEqual(EmulationPerfSessionTags.slowPercent([0.95, 1.0], threshold: 0.95), 0)
  }

  func testPercentileUsesNearestRank() {
    XCTAssertEqual(EmulationPerfSessionTags.percentile([], 0.05), 0)
    XCTAssertEqual(EmulationPerfSessionTags.percentile([0.4], 0.05), 0.4)
    let samples = (1 ... 100).map { Double($0) / 100 }
    XCTAssertEqual(EmulationPerfSessionTags.percentile(samples.shuffled(), 0.05), 0.05)
    XCTAssertEqual(EmulationPerfSessionTags.percentile(samples, 1), 1)
  }
}
