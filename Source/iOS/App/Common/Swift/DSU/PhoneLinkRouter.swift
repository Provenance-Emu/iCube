// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import Foundation

/// What the TV tells a linked phone it is, worked out from the per-player sources. Pure.
enum PhoneLinkRoles {
  /// The role of every phone in `snapshot` that has one, by `pid`: attached to a player with the
  /// roles it feeds there, or a player of its own. A phone that is neither is left out.
  static func roles(in snapshot: PlayerSourcesSnapshot) -> [String: PhoneLinkMessage.Role] {
    var out: [String: PhoneLinkMessage.Role] = [:]
    for phone in snapshot.phones {
      if let wiimote = snapshot.input.attachedPhones[phone.qualifier] {
        let sources = snapshot.sources(forWiimote: wiimote)
        var feeds: [PhoneLinkMessage.Feed] = snapshot.unmirroredPhones.contains(phone.pid) ? [] : [.buttons]
        for (role, feed) in fedRoles where sources[role].source == phone.qualifier { feeds.append(feed) }
        out[phone.pid] = PhoneLinkMessage.Role(player: wiimote, attachment: .attached, feeds: feeds)
      } else if let wiimote = PlayerSourcesResolver.slots.first(where: { snapshot.input.slotDevices[$0] == phone.qualifier }) {
        out[phone.pid] = PhoneLinkMessage.Role(player: wiimote, attachment: .player, feeds: nil)
      }
    }
    return out
  }

  /// The roles a phone can feed for another player, in the order they are listed to it.
  private static let fedRoles: [(InputRole, PhoneLinkMessage.Feed)] = [
    (.pointer, .pointer), (.remoteMotion, .remoteMotion), (.nunchukMotion, .nunchukMotion),
  ]

  static func pointerStyle(_ pointer: PhoneLinkMessage.Pointer) -> PointerStyle {
    switch pointer {
    case .gyro: return .gyro
    case .touchFollow: return .touchFollow
    case .touchDrag: return .touchDrag
    }
  }
}

/// Keeps the phone and TV link and the per-player sources in step on the TV:
/// - each linked phone is told its role whenever the assignments change (`role`);
/// - the pointer style and Mirror Buttons a phone reports go into the sources (`phoneState`);
/// - Mirror Buttons changed on the TV is passed to the phone (`setPhone`).
///
/// A phone's `setRole` (Motion Moves) is not applied yet: `PhoneLinkClient.requestedRoles` holds it.
@MainActor
final class PhoneLinkRouter {
  static let shared = PhoneLinkRouter()

  private let client: PhoneLinkClient
  private var subscriptions: Set<AnyCancellable> = []
  /// The role last sent to each linked phone, so an unchanged one is not sent again.
  private var sentRoles: [String: PhoneLinkMessage.Role] = [:]
  /// Mirror Buttons as each linked phone last reported it. The TV's store differing from it means
  /// the TV's user changed it since, and the phone is told.
  private var reportedMirror: [String: Bool] = [:]

  init(client: PhoneLinkClient = .shared) {
    self.client = client
  }

  /// Starts observing. Does nothing the second time.
  func start() {
    guard subscriptions.isEmpty else { return }
    // `@Published` emits before the value is set: hop, so `client.phones` is the new value.
    client.$phones
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        MainActor.assumeIsolated { self?.phonesChanged() }
      }
      .store(in: &subscriptions)
    NotificationCenter.default.publisher(for: ControllerManager.assignmentsChanged)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        MainActor.assumeIsolated { self?.assignmentsChanged() }
      }
      .store(in: &subscriptions)
  }

  /// A phone linked, unlinked or reported its remote screen.
  private func phonesChanged() {
    let linked = client.phones
    sentRoles = sentRoles.filter { linked[$0.key] != nil }
    reportedMirror = reportedMirror.filter { linked[$0.key] != nil }
    for (pid, phone) in linked {
      PlayerSourcesLive.setPhonePointerStyle(phone.state.pointer.map(PhoneLinkRoles.pointerStyle), pid: pid)
      if let mirror = phone.state.mirrorButtons, reportedMirror[pid] != mirror {
        reportedMirror[pid] = mirror
        if PhoneRoleStore().mirrorsButtons(pid: pid) != mirror { PlayerSourcesLive.setMirrorsButtons(mirror, pid: pid) }
      }
    }
    announceRoles()
  }

  private func assignmentsChanged() {
    // Mirror Buttons changed on the TV: the phone follows, and reports it back.
    for (pid, reported) in reportedMirror {
      let stored = PhoneRoleStore().mirrorsButtons(pid: pid)
      if stored != reported { client.changePhone(PhoneLinkMessage.PhoneState(mirrorButtons: stored), on: pid) }
    }
    announceRoles()
  }

  private func announceRoles() {
    let linked = client.phones
    guard !linked.isEmpty else { return }
    let roles = PhoneLinkRoles.roles(in: PlayerSourcesLive.snapshot())
    for pid in linked.keys where sentRoles[pid] != roles[pid] {
      sentRoles[pid] = roles[pid]
      client.sendRole(roles[pid], to: pid)
    }
  }
}
