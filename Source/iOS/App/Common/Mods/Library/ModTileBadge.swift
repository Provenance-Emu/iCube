// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

/// The mod mark on a library tile, drawn like the region flag and the cloud icon: a material capsule over the
/// cover's lower corner. A modded tile gets a "Patched" or "Mod" caption in the lower left; a base game with
/// patched copies or saved mods gets their count in the lower right. Nothing is drawn for a plain game.
///
/// It takes no hits and no focus, so it cannot disturb the tvOS focus and tilt of the card it sits on.
struct ModTileBadge: View {
  let info: ModdedTileInfo?
  let variantCount: Int
  /// The cover the badge sits on; the library draws covers at more than one size.
  var cardSize: CGSize = LibraryLayout.cardSize

  private static let padding: CGFloat = 8

  var body: some View {
    if let info {
      badge(Label(info.caption, systemImage: info.systemImage), alignment: .bottomLeading)
    } else if variantCount > 0 {
      badge(Label("\(variantCount)", systemImage: "puzzlepiece.extension"), alignment: .bottomTrailing)
        .accessibilityLabel(String(format: L("%d patched or modded versions"), variantCount))
    }
  }

  private func badge(_ label: Label<Text, Image>, alignment: Alignment) -> some View {
    label
      .labelStyle(.titleAndIcon)
      .icubeText(.detail)
      .fontWeight(.semibold)
      .padding(.horizontal, Self.padding)
      .padding(.vertical, Self.padding / 2)
      .background(.ultraThinMaterial, in: Capsule())
      .padding(Self.padding)
      .frame(width: cardSize.width, height: cardSize.height, alignment: alignment)
      .allowsHitTesting(false)
  }
}
