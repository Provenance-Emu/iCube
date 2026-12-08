// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import Foundation
import Network
import os

/// The phone's end of the phone and TV link: a TCP listener beside the DSU server, whose port the
/// Bonjour record carries as `ctl`.
///
/// Trust model: the link takes no decision of its own. A connection is kept only when it comes
/// from the address the DSU approval flow already approved (`isPeerApproved`); any other is
/// closed with nothing sent, and the TV tries again later. One TV is linked at a time: the one the
/// session sends to. Approving another TV closes the earlier one's connection (`dropPeer`), and
/// the earlier one is refused from then on.
@MainActor
final class PhoneLinkServer: ObservableObject {
  #if os(iOS)
  /// The phone's remote screen, wired to the DSU server's session approvals and Bonjour record.
  static let shared = PhoneLinkServer(
    hello: {
      PhoneLinkMessage.Hello(app: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                             name: ICubeDeviceName.current(), pid: ContinuityManager.shared.identity.id,
                             capabilities: PhoneLinkMessage.Capability.allCases)
    },
    isPeerApproved: { PhoneControllerSession.mayLink(ip: $0) },
    publishPort: { DSUServerBridge.setControlPort($0 ?? 0) })
  #endif

  /// An approved TV is connected and has said hello.
  @Published private(set) var isLinked = false
  /// The linked TV's name, from its hello.
  @Published private(set) var peerName: String?
  /// What the TV says this phone is. `nil` until it says.
  @Published private(set) var role: PhoneLinkMessage.Role?
  /// The TV's settings as it last reported them, with this phone's own changes applied at once.
  @Published private(set) var tvSettings: PhoneLinkMessage.TVSettings?
  /// Mirror Buttons as the linked TV set it (`setPhone`). It holds for this link only: `nil` again
  /// when the link ends or the phone's user chooses for themselves, so it never reaches the
  /// phone's stored setting.
  @Published private(set) var tvMirrorButtons: Bool?
  /// The port the listener is on. `nil` while it is stopped or not ready.
  @Published private(set) var port: Int?

  /// The TV asked the remote screen to change. The screen applies it and reports with `update(state:)`.
  let phoneRequests = PassthroughSubject<PhoneLinkMessage.PhoneState, Never>()

  private static let log = ICubeLog.logger("DSU")

  private let hello: @MainActor () -> PhoneLinkMessage.Hello
  private let isPeerApproved: @MainActor (String) -> Bool
  private let publishPort: @MainActor (Int?) -> Void
  private var listener: NWListener?
  /// `start()` was called and `stop()` was not: a listener that fails is started again.
  private var wanted = false
  private var restart: Timer?
  private var restartDelay = PhoneLinkServer.firstRestartDelay
  /// A failed listener is started again after 1 s, then 2, 4, up to 30.
  nonisolated static let firstRestartDelay: TimeInterval = 1
  nonisolated static let longestRestartDelay: TimeInterval = 30
  private var channel: PhoneLinkChannel?
  /// The linked TV's address, for what applies to that receiver alone.
  private(set) var peerIP: String?
  /// The connection is up, so the remote screen's setup has been sent and later changes follow.
  private var channelReady = false
  private var state = PhoneLinkMessage.PhoneState()

  init(hello: @escaping @MainActor () -> PhoneLinkMessage.Hello,
       isPeerApproved: @escaping @MainActor (String) -> Bool,
       publishPort: @escaping @MainActor (Int?) -> Void) {
    self.hello = hello
    self.isPeerApproved = isPeerApproved
    self.publishPort = publishPort
  }

  // MARK: Lifecycle

  /// Starts listening on a port the system picks. Does nothing while already listening. Until
  /// `stop()`, a listener the network takes down is started again, on a new port the Bonjour
  /// record then carries.
  func start() {
    wanted = true
    listen()
  }

  private func listen() {
    restart?.invalidate()
    restart = nil
    guard wanted, listener == nil else { return }
    let listener: NWListener
    do {
      listener = try NWListener(using: PhoneLinkChannel.parameters())
    } catch {
      Self.log.error("Phone link listener failed to start: \(error.localizedDescription, privacy: .public)")
      scheduleRestart()
      return
    }
    // `stop()` clears both handlers before it cancels, so a late callback is never another listener's.
    listener.stateUpdateHandler = { [weak self] state in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.listenerChanged(state, port: self.listener?.port)
      }
    }
    listener.newConnectionHandler = { [weak self] connection in
      MainActor.assumeIsolated {
        guard let self else {
          connection.cancel()
          return
        }
        self.accept(connection)
      }
    }
    self.listener = listener
    listener.start(queue: .main)
  }

  /// Stops listening, drops the TV and takes `ctl` out of the Bonjour record.
  func stop() {
    wanted = false
    restart?.invalidate()
    restart = nil
    restartDelay = Self.firstRestartDelay
    tearDown()
  }

  /// The listener failed or was cancelled under us: it is taken down, the TV dropped and `ctl`
  /// withdrawn, and a new one is started after the backoff.
  func listenerLost() {
    tearDown()
    scheduleRestart()
  }

  private func scheduleRestart() {
    guard wanted else { return }
    restart?.invalidate()
    let delay = restartDelay
    restartDelay = Self.restartDelay(after: delay)
    restart = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated { self?.listen() }
    }
  }

  nonisolated static func restartDelay(after delay: TimeInterval) -> TimeInterval {
    min(max(delay, firstRestartDelay) * 2, longestRestartDelay)
  }

  private func tearDown() {
    listener?.stateUpdateHandler = nil
    listener?.newConnectionHandler = nil
    listener?.cancel()
    listener = nil
    dropChannel()
    setPort(nil)
  }

  /// The approval of `ip` was withdrawn: its connection, if it is the linked one, is closed.
  func dropPeer(ip: String) {
    guard peerIP == ip else { return }
    dropChannel()
  }

  // MARK: Sending

  /// The remote screen's setup. Sent to the TV when it changes and when a TV links.
  func update(state: PhoneLinkMessage.PhoneState) {
    guard state != self.state else { return }
    self.state = state
    if channelReady { channel?.send(.phoneState(state)) }
  }

  /// The phone's user set Mirror Buttons themselves: their choice replaces the TV's.
  func forgetTVMirrorButtons() {
    if tvMirrorButtons != nil { tvMirrorButtons = nil }
  }

  /// Asks the TV for a role. Returns false when no TV is linked.
  @discardableResult
  func requestRole(_ request: PhoneLinkMessage.Role) -> Bool {
    guard isLinked, let channel else { return false }
    channel.send(.setRole(request))
    return true
  }

  /// Changes TV settings. What the phone shows changes at once; the TV's next report corrects it.
  @discardableResult
  func changeTV(_ patch: PhoneLinkMessage.TVSettings) -> Bool {
    guard isLinked, let channel else { return false }
    channel.send(.setTV(patch))
    if let tvSettings { self.tvSettings = tvSettings.merging(patch) }
    return true
  }

  // MARK: Listener

  private func listenerChanged(_ state: NWListener.State, port: NWEndpoint.Port?) {
    switch state {
    case .ready:
      restartDelay = Self.firstRestartDelay
      setPort(port.map { Int($0.rawValue) })
      Self.log.notice("Phone link listening on port \(self.port ?? 0, privacy: .public)")
    case .failed(let error):
      Self.log.error("Phone link listener failed: \(error.localizedDescription, privacy: .public)")
      listenerLost()
    case .waiting(let error):
      // No network to listen on; the listener goes back to ready by itself. Nobody can reach the
      // port meanwhile, so the record does not carry it.
      Self.log.notice("Phone link listener waiting: \(error.localizedDescription, privacy: .public)")
      setPort(nil)
    case .cancelled:
      // `stop()` clears this handler first, so this cancel was not ours.
      listenerLost()
    default:
      break
    }
  }

  private func setPort(_ port: Int?) {
    guard port != self.port else { return }
    self.port = port
    publishPort(port)
  }

  private func accept(_ connection: NWConnection) {
    // Not approved (yet): closed before anything is sent or read.
    guard let ip = PhoneLinkChannel.peerIP(of: connection.endpoint), isPeerApproved(ip) else {
      connection.cancel()
      return
    }
    dropChannel()
    let channel = PhoneLinkChannel(connection)
    channel.onReady = { [weak self, weak channel] in
      guard let self, let channel, self.channel === channel else { return }
      channel.send(.hello(self.hello()))
      channel.send(.phoneState(self.state))
      self.channelReady = true
    }
    channel.onMessage = { [weak self, weak channel] message in
      guard let self, let channel, self.channel === channel else { return }
      self.received(message, from: ip)
    }
    channel.onClose = { [weak self, weak channel] in
      guard let self, let channel, self.channel === channel else { return }
      self.channel = nil
      self.clearLink()
    }
    self.channel = channel
    peerIP = ip
    channel.start()
  }

  private func received(_ message: PhoneLinkMessage, from ip: String) {
    // Approval can be withdrawn while the TV is connected.
    guard isPeerApproved(ip) else {
      dropChannel()
      return
    }
    switch message {
    case .hello(let hello):
      peerName = hello.name
      isLinked = true
      Self.log.notice("Phone link: TV linked")
    case .role(let role):
      self.role = role
    case .tvSettings(let settings):
      tvSettings = (tvSettings ?? PhoneLinkMessage.TVSettings()).merging(settings)
    case .setPhone(let patch):
      if let mirror = patch.mirrorButtons, mirror != tvMirrorButtons { tvMirrorButtons = mirror }
      phoneRequests.send(patch)
    case .phoneState, .setRole, .setTV:
      // The phone's own messages; a TV does not send them.
      break
    }
  }

  private func dropChannel() {
    let old = channel
    channel = nil
    old?.onClose = nil
    old?.close()
    clearLink()
  }

  private func clearLink() {
    peerIP = nil
    channelReady = false
    if isLinked { Self.log.notice("Phone link: TV unlinked") }
    if isLinked { isLinked = false }
    if peerName != nil { peerName = nil }
    if role != nil { role = nil }
    if tvSettings != nil { tvSettings = nil }
    if tvMirrorButtons != nil { tvMirrorButtons = nil }
  }
}
