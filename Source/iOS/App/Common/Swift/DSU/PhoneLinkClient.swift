// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import Foundation
import Network
import os

/// Where a phone's link listener is: the phone's `pid`, its address and the `ctl` port of its
/// Bonjour record.
struct PhoneLinkTarget: Equatable {
  let pid: String
  let host: String
  let port: Int
}

/// The TV settings a linked phone may read and change, kept in the existing motion settings
/// (`MotionSettings`), so the player screen's Pointer & Motion rows show the same values.
struct PhoneLinkTVSettingsStore {
  var defaults: UserDefaults = .standard
  /// Recenter the pointer now.
  var recenter: () -> Void = { NotificationCenter.default.post(name: .DOLRecenterPointer, object: nil) }

  /// The sensitivities a phone may set: the range of the TV's own Gyro Sensitivity row.
  static let sensitivityRange: ClosedRange<Double> = {
    let choices = PointerMotionState.gyroSensitivityChoices
    return (choices.min() ?? 1) ... (choices.max() ?? 1)
  }()

  func current(game: String?) -> PhoneLinkMessage.TVSettings {
    PhoneLinkMessage.TVSettings(pointerSensitivity: MotionSettings.gyroPointerSensitivity(in: defaults),
                                invertX: MotionSettings.invertRoll(in: defaults),
                                invertY: MotionSettings.invertPitch(in: defaults),
                                recenter: nil, game: game ?? "")
  }

  /// Writes the fields `patch` carries. A sensitivity outside the range is brought into it.
  func apply(_ patch: PhoneLinkMessage.TVSettings) {
    if let sensitivity = patch.pointerSensitivity, sensitivity.isFinite {
      let range = Self.sensitivityRange
      MotionSettings.setGyroPointerSensitivity(min(max(sensitivity, range.lowerBound), range.upperBound), in: defaults)
    }
    if let invertX = patch.invertX { MotionSettings.setInvertRoll(invertX, in: defaults) }
    if let invertY = patch.invertY { MotionSettings.setInvertPitch(invertY, in: defaults) }
    if patch.recenter == true { recenter() }
  }
}

/// The TV's end of the phone and TV link. `PhoneControllerService` says which phones to link
/// (`sync`): the ones the user allowed whose Bonjour record carries `ctl`. For each, this keeps a
/// connection, says hello, keeps what the phone reports and passes on what it asks for.
///
/// A phone closes the connection until its own user has approved this TV, so a refused or lost
/// connection is simply tried again every `retryInterval`.
///
/// Role changes are not applied here. `roleRequests` and `requestedRoles` hold what a phone asked
/// for; the per-player source store answers with `sendRole(_:to:)`.
///
/// The TV's own changes to the motion settings reach linked phones without a call: the store's
/// defaults are watched, and a changed value is sent on.
@MainActor
final class PhoneLinkClient: ObservableObject {
  static let shared = PhoneLinkClient(
    hello: {
      PhoneLinkMessage.Hello(app: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                             name: ICubeDeviceName.current())
    },
    settings: PhoneLinkTVSettingsStore())

  /// A phone that is connected and has said hello.
  struct LinkedPhone: Equatable {
    let pid: String
    var name: String?
    var appVersion: String?
    var capabilities: [PhoneLinkMessage.Capability]
    /// The phone's remote screen as it last reported it.
    var state: PhoneLinkMessage.PhoneState
  }

  struct RoleRequest: Equatable {
    let pid: String
    let role: PhoneLinkMessage.Role
  }

  /// The linked phones by `pid`. A phone leaves when its connection ends.
  @Published private(set) var phones: [String: LinkedPhone] = [:]
  /// The last role each linked phone asked for, by `pid`. Forgotten when the phone unlinks.
  @Published private(set) var requestedRoles: [String: PhoneLinkMessage.Role] = [:]
  /// Each `setRole` as it arrives.
  let roleRequests = PassthroughSubject<RoleRequest, Never>()

  /// How long after a connection ends the next one is tried.
  nonisolated static let retryInterval: TimeInterval = 2
  private static let log = ICubeLog.logger("DSU")

  private final class Link {
    var target: PhoneLinkTarget
    var channel: PhoneLinkChannel?
    var retry: Timer?
    init(target: PhoneLinkTarget) { self.target = target }
  }

  private let hello: @MainActor () -> PhoneLinkMessage.Hello
  private let settings: PhoneLinkTVSettingsStore
  private let retryInterval: TimeInterval
  private var links: [String: Link] = [:]
  /// What each phone is for the TV, by `pid`. Kept apart from the connections, which come and go
  /// with the phone's Bonjour record and the TV's scene; only `sendRole(nil, to:)` forgets one.
  private var roles: [String: PhoneLinkMessage.Role] = [:]
  private var gameTitle: String?
  /// The settings last sent, so a defaults change that is not one of theirs sends nothing.
  private var lastSentSettings: PhoneLinkMessage.TVSettings?
  private var settingsObserver: AnyCancellable?

  init(hello: @escaping @MainActor () -> PhoneLinkMessage.Hello, settings: PhoneLinkTVSettingsStore,
       retryInterval: TimeInterval = PhoneLinkClient.retryInterval) {
    self.hello = hello
    self.settings = settings
    self.retryInterval = retryInterval
    // The TV's own screens write these defaults too (the player screen's Pointer & Motion rows).
    settingsObserver = NotificationCenter.default
      .publisher(for: UserDefaults.didChangeNotification, object: settings.defaults)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        MainActor.assumeIsolated { self?.settingsMayHaveChanged() }
      }
  }

  // MARK: Which phones

  /// The phones to be linked with now. A phone no longer listed is dropped; one whose address or
  /// port changed is connected again.
  func sync(_ targets: [PhoneLinkTarget]) {
    var wanted: [String: PhoneLinkTarget] = [:]
    for target in targets where wanted[target.pid] == nil { wanted[target.pid] = target }

    for (pid, link) in links where wanted[pid] != link.target {
      close(link)
      if let target = wanted[pid] {
        link.target = target
        connect(link)
      } else {
        links[pid] = nil
      }
    }
    for (pid, target) in wanted where links[pid] == nil {
      let link = Link(target: target)
      links[pid] = link
      connect(link)
    }
  }

  // MARK: Sending

  /// Tells a phone what it is for the TV. Kept until replaced, so a phone that is not linked now,
  /// or not even found yet, is told when it links, and again each time it links. `nil` forgets the
  /// role (the phone was unassigned or its approval withdrawn): nothing is sent then or later.
  func sendRole(_ role: PhoneLinkMessage.Role?, to pid: String) {
    roles[pid] = role
    guard let role, phones[pid] != nil else { return }
    links[pid]?.channel?.send(.role(role))
  }

  /// Asks a phone to change its remote screen. Returns false when it is not linked.
  @discardableResult
  func changePhone(_ patch: PhoneLinkMessage.PhoneState, on pid: String) -> Bool {
    guard phones[pid] != nil, let channel = links[pid]?.channel else { return false }
    channel.send(.setPhone(patch))
    return true
  }

  /// The running game's title, shown on linked phones. `nil` when no game is running.
  func setGameTitle(_ title: String?) {
    guard title != gameTitle else { return }
    gameTitle = title
    broadcastSettings()
  }

  /// Sends the TV's settings to every linked phone. Call after changing them on the TV.
  func broadcastSettings() {
    let current = settings.current(game: gameTitle)
    lastSentSettings = current
    let message = PhoneLinkMessage.tvSettings(current)
    for pid in phones.keys { links[pid]?.channel?.send(message) }
  }

  /// Some default changed. Phones are told only when it was one of the settings they show.
  private func settingsMayHaveChanged() {
    guard !phones.isEmpty, settings.current(game: gameTitle) != lastSentSettings else { return }
    broadcastSettings()
  }

  // MARK: Connections

  private func connect(_ link: Link) {
    link.retry?.invalidate()
    link.retry = nil
    guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: link.target.port)), link.target.port > 0 else { return }
    let connection = NWConnection(host: NWEndpoint.Host(link.target.host), port: port, using: PhoneLinkChannel.parameters())
    let channel = PhoneLinkChannel(connection)
    let pid = link.target.pid
    channel.onReady = { [weak self, weak channel] in
      guard let self, let channel else { return }
      channel.send(.hello(self.hello()))
    }
    channel.onMessage = { [weak self, weak channel] message in
      guard let self, let channel, self.links[pid]?.channel === channel else { return }
      self.received(message, from: pid)
    }
    channel.onClose = { [weak self, weak channel] in
      guard let self, let channel, let link = self.links[pid], link.channel === channel else { return }
      link.channel = nil
      self.forget(pid)
      self.scheduleRetry(link)
    }
    link.channel = channel
    channel.start()
  }

  private func scheduleRetry(_ link: Link) {
    link.retry?.invalidate()
    let pid = link.target.pid
    link.retry = Timer.scheduledTimer(withTimeInterval: retryInterval, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, let link = self.links[pid], link.channel == nil else { return }
        self.connect(link)
      }
    }
  }

  private func close(_ link: Link) {
    link.retry?.invalidate()
    link.retry = nil
    let old = link.channel
    link.channel = nil
    old?.onClose = nil
    old?.close()
    forget(link.target.pid)
  }

  private func forget(_ pid: String) {
    if phones[pid] != nil {
      phones[pid] = nil
      Self.log.notice("Phone link: phone unlinked")
    }
    if requestedRoles[pid] != nil { requestedRoles[pid] = nil }
  }

  private func received(_ message: PhoneLinkMessage, from pid: String) {
    guard let link = links[pid] else { return }
    if case .hello(let hello) = message {
      // Another device answering at this address, or one that does not say who it is, is not the
      // phone the user allowed: it is told nothing and may change nothing.
      guard hello.pid == pid else {
        Self.log.error("Phone link: the device at the phone's address is not that phone; closing")
        let channel = link.channel
        channel?.close()
        return
      }
      var phone = phones[pid] ?? LinkedPhone(pid: pid, capabilities: [], state: PhoneLinkMessage.PhoneState())
      phone.name = hello.name
      phone.appVersion = hello.app
      phone.capabilities = hello.capabilities
      phones[pid] = phone
      Self.log.notice("Phone link: phone linked")
      let current = settings.current(game: gameTitle)
      lastSentSettings = current
      link.channel?.send(.tvSettings(current))
      if let role = roles[pid] { link.channel?.send(.role(role)) }
      return
    }
    // Nothing counts before the hello.
    guard var phone = phones[pid] else { return }
    switch message {
    case .phoneState(let state):
      phone.state = phone.state.merging(state)
      if phones[pid] != phone { phones[pid] = phone }
    case .setRole(let role):
      requestedRoles[pid] = role
      roleRequests.send(RoleRequest(pid: pid, role: role))
    case .setTV(let patch):
      settings.apply(patch)
      // Every linked phone shows the same values.
      broadcastSettings()
    case .hello, .role, .setPhone, .tvSettings:
      // The TV's own messages; a phone does not send them.
      break
    }
  }
}
