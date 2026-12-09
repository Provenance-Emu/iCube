// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

/// When a boot counts as stuck.
enum BootStallPolicy {
  /// A disc boot, the first shader compile included, puts something on screen well inside this.
  static let threshold: TimeInterval = 15

  /// Nothing presented `threshold` seconds after the game screen opened. One frame ends it for good:
  /// a game that stalls later is a game, not a boot, and the pause menu's Quit is the way out.
  static func isStalled(elapsed: TimeInterval, framesPresented: UInt64) -> Bool {
    framesPresented == 0 && elapsed >= threshold
  }
}

/// "Still starting…" with a way out, over a boot that has shown nothing for `BootStallPolicy.threshold`.
/// Leaves the screen alone otherwise; it never intercepts touches outside its own capsule.
struct BootStallOverlay: View {
  /// A menu or prompt is up; the capsule would cover it. The watch keeps running underneath.
  let hidden: Bool
  /// Leaves the game without saving: a boot that never drew a frame has nothing to keep.
  let onQuit: () -> Void

  @State private var stalled = false
  @State private var quitting = false

  private static let pollInterval: Duration = .seconds(1)

  var body: some View {
    ZStack {
      if stalled && !hidden {
        HStack(spacing: 12) {
          ProgressView().tint(.white)
          Text(L("Still starting…"))
            .font(.subheadline)
            .foregroundStyle(.white)
          #if os(tvOS)
          // The remote's focus belongs to the game here; its Menu button opens the pause menu.
          Text(L("Open the menu to quit."))
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.7))
          #else
          Button(L("Quit"), role: .destructive) {
            quitting = true
            onQuit()
          }
          .buttonStyle(.borderedProminent)
          .tint(ICubeDesign.color(.destructive))
          .disabled(quitting)
          #endif
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.8), in: Capsule())
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    .padding(.bottom, 32)
    .task { await watch() }
  }

  private func watch() async {
    let opened = Date()
    let baseline = TVEmulationBridge.presentedFrameCount()
    while !Task.isCancelled {
      try? await Task.sleep(for: Self.pollInterval)
      let presented = TVEmulationBridge.presentedFrameCount() &- baseline
      let now = BootStallPolicy.isStalled(elapsed: Date().timeIntervalSince(opened), framesPresented: presented)
      if now != stalled {
        if now { NSLog("[UserStop] boot shows no frame after %.0f s", BootStallPolicy.threshold) }
        withAnimation { stalled = now }
      }
      if presented > 0 { return }
    }
  }
}
