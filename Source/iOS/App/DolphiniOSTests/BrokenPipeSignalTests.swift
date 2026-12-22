// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import XCTest

@testable import iCube

/// ICUBE-19G, ICUBE-17N: SIGPIPE ended the app inside `DNSServiceBrowseInternal`, on a socket the
/// app does not own and cannot mark `SO_NOSIGPIPE`. The process ignores the signal instead.
///
/// The app is the test host, so `main()` has already run when these start.
final class BrokenPipeSignalTests: XCTestCase {
  func test_mainLeavesSIGPIPEIgnored() {
    XCTAssertTrue(BrokenPipeSignal.isIgnored, "main() must ignore SIGPIPE before the app starts")
  }

  /// The failure the Sentry events show: a write to a socket whose peer has closed.
  func test_writeToASocketWhosePeerClosed_returnsEPIPE() {
    // Unignored, the write below would end the test host instead of failing this test.
    guard BrokenPipeSignal.isIgnored else { return XCTFail("SIGPIPE is not ignored") }

    var fds: [Int32] = [0, 0]
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
    defer { close(fds[0]) }
    // No SO_NOSIGPIPE on this socket, like the system's own.
    close(fds[1])

    let byte: [UInt8] = [0x41]
    let written = byte.withUnsafeBytes { write(fds[0], $0.baseAddress, $0.count) }
    let error = errno
    XCTAssertEqual(written, -1)
    XCTAssertEqual(error, EPIPE)
  }

  /// What `ensureIgnored` is for: a crash reporter or library that installs its own handler.
  func test_ensureIgnored_putsTheDispositionBackAfterAHandlerWasInstalled() {
    var previous = sigaction()
    var handler = sigaction()
    handler.__sigaction_u.__sa_handler = { _ in }
    XCTAssertEqual(sigaction(SIGPIPE, &handler, &previous), 0)
    defer { sigaction(SIGPIPE, &previous, nil) }
    XCTAssertFalse(BrokenPipeSignal.isIgnored)

    XCTAssertFalse(BrokenPipeSignal.ensureIgnored(after: "a test handler"), "reports that it had to restore")
    XCTAssertTrue(BrokenPipeSignal.isIgnored)
    XCTAssertTrue(BrokenPipeSignal.ensureIgnored(after: "nothing"), "already ignored")
  }
}
