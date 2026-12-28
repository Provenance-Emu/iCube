// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if !os(tvOS)
import SwiftUI

/// The library's cover-size slider, shown over the grid from the View menu. It moves through the column
/// counts the grid can show at its present width: small covers on the left, large on the right. A pinch on
/// the grid changes the same stored zoom (`LibraryGridZoom`).
struct LibraryGridZoomBar: View {
  /// Height of the bar, for the scroll padding that keeps the last row clear of it.
  static let height: CGFloat = 48

  /// Covers per row now.
  let columns: Int
  /// The counts the slider reaches, fewest (largest covers) first.
  let columnRange: ClosedRange<Int>
  let onChange: (Int) -> Void
  let onReset: () -> Void
  let onClose: () -> Void

  /// Slider position: 0 is the most covers per row, so dragging right enlarges them.
  private var position: Binding<Double> {
    Binding(
      get: { Double(columnRange.upperBound - min(columnRange.upperBound, max(columnRange.lowerBound, columns))) },
      set: { newValue in
        let next = columnRange.upperBound - Int(newValue.rounded())
        if next != columns { onChange(next) }
      })
  }

  var body: some View {
    HStack(spacing: ICubeDesign.Spacing.s.rawValue) {
      Image(systemName: "square.grid.3x3")
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      Slider(value: position, in: 0 ... Double(max(1, columnRange.count - 1)), step: 1) {
        Text(L("Grid Size"))
      }
      .tint(ICubeDesign.color(.accent))
      .accessibilityValue(String(format: L("%d Per Row"), columns))
      .accessibilityIdentifier("library.view.zoom.slider")
      Image(systemName: "square")
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      Text(String(format: L("%d Per Row"), columns))
        .icubeText(.detail)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .fixedSize()
        .accessibilityHidden(true)
      Button(action: onReset) {
        Image(systemName: "arrow.counterclockwise")
      }
      .accessibilityLabel(L("Reset Grid Size"))
      Button(action: onClose) {
        Image(systemName: "xmark")
      }
      .accessibilityLabel(L("Close"))
    }
    .buttonStyle(.borderless)
    .padding(.horizontal, 14)
    .frame(height: Self.height)
    .frame(maxWidth: Self.maxWidth)
    .background { libraryFilterGlassBackground(Capsule(style: .continuous)) }
    .clipShape(Capsule(style: .continuous))
    .padding(.horizontal, 16)
    .transition(.opacity.combined(with: .move(edge: .bottom)))
  }

  /// Keeps the slider a reachable length on a tablet or a Mac window.
  private static let maxWidth: CGFloat = 520
}
#endif
