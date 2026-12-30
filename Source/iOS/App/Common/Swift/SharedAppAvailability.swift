// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import UIKit

/// Whether our sibling apps are live on the App Store, read from the feature-flag file Provenance
/// already uses (github.com/Provenance-Emu/provenance-data, `features/features.json`). Only the
/// Plus wording reads it: iCube names iFly as covered by one purchase once iFly is on the store.
/// A missing key, a missing or malformed file and a failed fetch all read as "not available".
enum SharedAppAvailability {
  static let featuresURL = URL(string: "https://data.provenance-emu.com/features/features.json")!
  /// The file changes about once per app launch on the store, so a few fetches a day is plenty.
  static let refreshInterval: TimeInterval = 6 * 60 * 60
  /// After a failed fetch or a bad file, try again this soon instead of waiting the full interval.
  static let retryAfterFailure: TimeInterval = 15 * 60
  static let cacheKey = "SharedAppAvailability.features"
  static let checkedAtKey = "SharedAppAvailability.checkedAt"
  static let iFlyKey = "iFlyAvailable"

  /// Is iFly live on the App Store? From the last good file this device fetched; false until one arrives.
  static var iFlyAvailable: Bool { isEnabled(iFlyKey, in: UserDefaults.standard.data(forKey: cacheKey)) }

  // MARK: - Decoding

  /// Only `features[key].enabled` is read. Every other field (minVersion, allowedAppTypes, ...) is ignored.
  fileprivate struct FeatureFile: Decodable {
    let features: [String: Feature]
  }

  /// Never throws: a feature that is not an object, or whose `enabled` is missing or not a JSON
  /// boolean, reads as off without failing the rest of the file.
  fileprivate struct Feature: Decodable {
    let enabled: Bool

    private enum CodingKeys: String, CodingKey { case enabled }

    init(from decoder: Decoder) {
      let container = try? decoder.container(keyedBy: CodingKeys.self)
      enabled = (try? container?.decode(Bool.self, forKey: .enabled)) ?? false
    }
  }

  /// The file's flags, or nil when the data is not a feature file at all (so it must never replace a good cache).
  static func decode(_ data: Data) -> [String: Bool]? {
    guard let file = try? JSONDecoder().decode(FeatureFile.self, from: data) else { return nil }
    return file.features.mapValues(\.enabled)
  }

  static func isEnabled(_ key: String, in data: Data?) -> Bool {
    guard let data, let flags = decode(data) else { return false }
    return flags[key] ?? false
  }

  // MARK: - Refresh

  /// Due when never checked, when the last check is `refreshInterval` old, or when the clock went backwards.
  static func isStale(checkedAt: Date?, now: Date) -> Bool {
    guard let checkedAt else { return true }
    return checkedAt > now || now.timeIntervalSince(checkedAt) >= refreshInterval
  }

  /// Records one check. A good file replaces the cache; no data or a bad file keeps the old one
  /// and is recorded so that the next check is due after `retryAfterFailure`, not `refreshInterval`.
  /// Returns whether iFly's availability changed.
  @discardableResult
  static func apply(_ data: Data?, to defaults: UserDefaults, now: Date) -> Bool {
    guard let data, decode(data) != nil else {
      defaults.set(now.addingTimeInterval(retryAfterFailure - refreshInterval), forKey: checkedAtKey)
      return false
    }
    defaults.set(now, forKey: checkedAtKey)
    let before = isEnabled(iFlyKey, in: defaults.data(forKey: cacheKey))
    defaults.set(data, forKey: cacheKey)
    return before != isEnabled(iFlyKey, in: data)
  }

  @MainActor private static var refreshing = false
  @MainActor private static var observation: NSObjectProtocol?

  /// Called once at launch: checks now and on each return to the foreground, without waiting for either.
  @MainActor
  static func start() {
    guard observation == nil else { return }
    Task { await refreshIfStale() }
    observation = NotificationCenter.default.addObserver(
      forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { _ in
      Task { @MainActor in await refreshIfStale() }
    }
  }

  /// Fetches the file when the last check is stale. Failures keep the cache and retry after `retryAfterFailure`.
  @MainActor
  static func refreshIfStale() async {
    let defaults = UserDefaults.standard
    guard !refreshing, isStale(checkedAt: defaults.object(forKey: checkedAtKey) as? Date, now: Date()) else { return }
    refreshing = true
    defer { refreshing = false }
    let data = await fetchFile()
    if apply(data, to: defaults, now: Date()) {
      NotificationCenter.default.post(name: .sharedAppAvailabilityDidChange, object: nil)
    }
  }

  private static func fetchFile() async -> Data? {
    var request = URLRequest(url: featuresURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    guard let (data, response) = try? await URLSession.shared.data(for: request),
          (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return data
  }
}

extension Notification.Name {
  static let sharedAppAvailabilityDidChange = Notification.Name("SharedAppAvailabilityDidChange")
}

/// Plus copy that names iFly only once iFly is on the App Store. Provenance and iCube are always named.
enum PlusWording {
  static func unlocks(iFlyAvailable: Bool = SharedAppAvailability.iFlyAvailable) -> String {
    iFlyAvailable
      ? L("One purchase unlocks Provenance, iFly and iCube.")
      : L("One purchase unlocks Provenance and iCube.")
  }

  /// The Get Provenance Plus row on the Automatic Game Copying screen.
  static func automaticCopying(iFlyAvailable: Bool = SharedAppAvailability.iFlyAvailable) -> String {
    iFlyAvailable
      ? L("Automatic game copying is part of Provenance Plus. One purchase unlocks Provenance, iFly and iCube.")
      : L("Automatic game copying is part of Provenance Plus. One purchase unlocks Provenance and iCube.")
  }

  /// The footer under the membership status in About.
  static func restoreGuidance(iFlyAvailable: Bool = SharedAppAvailability.iFlyAvailable) -> String {
    iFlyAvailable
      ? L("One purchase unlocks Provenance, iFly and iCube. In iCube, Provenance Plus turns on Automatic Game Copying. Bought Plus in Provenance or iFly? Update and open the original app on this device, restore there if needed, then reopen iCube. Manual library sharing and patches are free.")
      : L("One purchase unlocks Provenance and iCube. In iCube, Provenance Plus turns on Automatic Game Copying. Bought Plus in Provenance? Update and open the original app on this device, restore there if needed, then reopen iCube. Manual library sharing and patches are free.")
  }

  static func emptyRestore(sandbox: Bool) -> String {
    sandbox
      ? L("No active test purchase found. TestFlight uses a sandbox. For a real purchase, open the App Store version of the app you bought Plus in and restore there.")
      : L("No active Plus purchase found here. Use the same Apple Account for Media & Purchases. If you bought Plus in another app, restore there on this device, then reopen iCube.")
  }

  /// The purchase sheet's note for people who bought Plus in another app.
  static func alreadyHave(iFlyAvailable: Bool = SharedAppAvailability.iFlyAvailable) -> String {
    iFlyAvailable
      ? L("A one-time purchase. Already bought Plus in Provenance or iFly? Update and open that app on this device, restore there if needed, then reopen iCube.")
      : L("A one-time purchase. Already bought Plus in Provenance? Update and open that app on this device, restore there if needed, then reopen iCube.")
  }
}
