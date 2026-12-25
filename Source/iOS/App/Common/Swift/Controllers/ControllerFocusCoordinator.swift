// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import PVControllerFocus
import SwiftUI

typealias ControllerFocusCoordinator = PVControllerFocus.ControllerFocusCoordinator

extension View {
  /// Claim controller ownership while this view is on screen. Use on modal /
  /// cover / sheet content that should silence the controller handlers of
  /// whatever it is presented over — even when that surface never receives an
  /// `onDisappear`.
  func claimsController() -> some View {
    modifier(ControllerScopeClaim(explicit: nil))
  }

  /// Bind an EXPLICIT scope id to this view's on-screen lifetime, for surfaces
  /// that keep their own raw `GCController` handlers and self-gate on
  /// `ControllerFocusCoordinator.shared.isActive(id)`.
  func controllerScope(_ id: UUID) -> some View {
    modifier(ControllerScopeClaim(explicit: id))
  }
}
