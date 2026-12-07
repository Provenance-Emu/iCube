// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(tvOS)
import SwiftUI

/// tvOS has no browser, so a web link is shown as a QR code to scan with a phone, with the address
/// underneath for typing. Done is the one focus target; Menu also closes it.
struct LinkQRCodeView: View {
  let url: URL
  @Environment(\.dismiss) private var dismiss

  private static let qrSide: CGFloat = 420

  var body: some View {
    VStack(spacing: ICubeDesign.Spacing.m.rawValue) {
      Text(L("Scan to Open on Your Phone"))
        .icubeText(.section)
        .foregroundStyle(ICubeDesign.color(.textPrimary))
      QRCodeImage(string: url.absoluteString)
        .frame(width: Self.qrSide, height: Self.qrSide)
        .padding(ICubeDesign.Spacing.s.rawValue)
        .background(Color.white, in: RoundedRectangle(cornerRadius: ICubeDesign.Radius.small.rawValue, style: .continuous))
        .accessibilityLabel(L("QR code for the link"))
      Text(verbatim: url.absoluteString)
        .icubeText(.body)
        .foregroundStyle(ICubeDesign.color(.textSecondary))
      Button(L("Done")) { dismiss() }
    }
    .padding(ICubeDesign.Spacing.xxl.rawValue)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.ultraThinMaterial)
  }
}

/// `URL` is not `Identifiable`; this is what `fullScreenCover(item:)` needs.
struct LinkQRCodeItem: Identifiable {
  let url: URL
  var id: URL { url }
}
#endif
