// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Network

/// One end of the phone and TV link over a TCP connection. Every callback arrives on the main
/// queue. `onClose` is called once, however the connection ends.
@MainActor
final class PhoneLinkChannel {
  var onReady: (() -> Void)?
  var onMessage: ((PhoneLinkMessage) -> Void)?
  var onClose: (() -> Void)?

  private let connection: NWConnection
  private var framer = PhoneLinkFramer()
  private var limiter = PhoneLinkRateLimiter()
  private var closed = false

  init(_ connection: NWConnection) {
    self.connection = connection
  }

  /// TCP without Nagle's delay (the messages are small and wanted at once), over IPv4 like the
  /// DSU server beside it, with keepalive so a phone that walked away is noticed.
  static func parameters() -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 5
    tcp.keepaliveInterval = 2
    tcp.keepaliveCount = 3
    let parameters = NWParameters(tls: nil, tcp: tcp)
    (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
    return parameters
  }

  /// The peer's address as the DSU server writes addresses: a dotted IPv4 string. An IPv4 peer
  /// seen through an IPv6 socket is unwrapped. `nil` for an endpoint that is not an address.
  nonisolated static func peerIP(of endpoint: NWEndpoint) -> String? {
    guard case .hostPort(let host, _) = endpoint else { return nil }
    switch host {
    case .ipv4(let address):
      return dotted(address)
    case .ipv6(let address):
      if let mapped = address.asIPv4 { return dotted(mapped) }
      // Without the interface scope ("fe80::1%en0").
      return "\(address)".split(separator: "%").first.map(String.init)
    case .name(let name, _):
      return name
    @unknown default:
      return nil
    }
  }

  private nonisolated static func dotted(_ address: IPv4Address) -> String {
    address.rawValue.map { String($0) }.joined(separator: ".")
  }

  func start() {
    connection.stateUpdateHandler = { [weak self] state in
      MainActor.assumeIsolated { self?.stateChanged(state) }
    }
    connection.start(queue: .main)
  }

  func send(_ message: PhoneLinkMessage) {
    guard !closed else { return }
    connection.send(content: message.encoded(), completion: .contentProcessed { [weak self] error in
      guard error != nil else { return }
      MainActor.assumeIsolated { self?.close() }
    })
  }

  func close() {
    guard !closed else { return }
    closed = true
    connection.stateUpdateHandler = nil
    connection.cancel()
    onClose?()
  }

  private func stateChanged(_ state: NWConnection.State) {
    switch state {
    case .ready:
      receive()
      onReady?()
    case .failed, .cancelled, .waiting:
      // Waiting means the peer cannot be reached now; the owner retries with a fresh connection.
      close()
    default:
      break
    }
  }

  private func receive() {
    connection.receive(minimumIncompleteLength: 1, maximumLength: PhoneLinkFramer.maximumLineBytes) { [weak self] data, _, isComplete, error in
      MainActor.assumeIsolated {
        guard let self, !self.closed else { return }
        if let data, !data.isEmpty {
          guard let lines = self.framer.append(data) else {
            self.close()
            return
          }
          for line in lines {
            // A handler may close the channel; the rest of the batch is then dropped.
            guard !self.closed else { return }
            // Every line counts, read or not: a flood of lines nobody understands is still a flood.
            guard self.limiter.allow(at: ProcessInfo.processInfo.systemUptime) else {
              self.close()
              return
            }
            if let message = PhoneLinkMessage.decode(line) { self.onMessage?(message) }
          }
        }
        if isComplete || error != nil {
          self.close()
        } else {
          self.receive()
        }
      }
    }
  }
}
