// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics

/// How large the tvOS library draws its covers, after iFly's library density. The View menu offers the three
/// sizes; the number of columns follows from the size and the width of the column, so a choice always changes
/// the layout. Platform-neutral so the iOS test target covers it.
enum LibraryGridSize: String, CaseIterable, Identifiable {
  case compact
  case comfortable
  case large

  /// `UserDefaults` key of the stored choice.
  static let storageKey = "library_grid_size"

  var id: String { rawValue }

  /// English title; callers localize it.
  var titleKey: String {
    switch self {
    case .compact: "Compact"
    case .comfortable: "Comfortable"
    case .large: "Large"
    }
  }

  var systemImage: String {
    switch self {
    case .compact: "square.grid.3x3"
    case .comfortable: "square.grid.2x2"
    case .large: "square"
    }
  }

  /// Width of one cover on a TV, in points. `comfortable` is the size the library always had.
  var tvCardWidth: CGFloat {
    switch self {
    case .compact: 176
    case .comfortable: 260
    case .large: 340
    }
  }

  /// One cover on a TV, at the standard case shape (`LibraryLayout.cardSize`).
  var tvCardSize: CGSize {
    CGSize(width: tvCardWidth, height: tvCardWidth * Self.coverAspect)
  }

  /// Height over width of a game case.
  static let coverAspect: CGFloat = 1.5

  /// A laid-out tvOS grid: how many covers per row, how large, and the gap that spreads them across the row.
  struct Metrics: Equatable {
    let count: Int
    let cardSize: CGSize
    let spacing: CGFloat
  }

  /// The columns of this size that fit `availableWidth`, never fewer than one, and the gap that spreads them
  /// edge to edge. The gap never falls under `minSpacing`, the room a focused cover lifts into; `floorSpacing`
  /// is the least it may be when a single cover is wider than the row.
  func tvMetrics(availableWidth: CGFloat, minSpacing: CGFloat, floorSpacing: CGFloat) -> Metrics {
    let width = tvCardWidth
    let available = max(width, availableWidth)
    let count = max(1, Int((available + minSpacing) / (width + minSpacing)))
    let spread = count > 1 ? (available - CGFloat(count) * width) / CGFloat(count - 1) : minSpacing
    return Metrics(count: count, cardSize: tvCardSize, spacing: max(floorSpacing, spread))
  }
}

/// The cover zoom of the touch and Mac library: one stored number that the slider and the pinch both write.
/// The number is the covers per row on an iPhone in portrait. A wider grid shows more of them, growing with
/// the square root of its width, so a tablet or a landscape phone gets both more covers and larger ones.
/// Platform-neutral so the iOS test target covers it.
enum LibraryGridZoom {
  /// `UserDefaults` key of the stored zoom.
  static let storageKey = "library_grid_zoom"

  /// Covers per row on an iPhone in portrait when nothing was chosen.
  static let defaultValue: Double = 4

  /// The stored zoom: from one cover per row on a portrait phone to six.
  static let range: ClosedRange<Double> = 1 ... 6

  /// Width of the grid on the widest iPhone in portrait. Up to here the zoom is the column count itself.
  static let referenceWidth: CGFloat = 400

  /// The most covers per row at any width.
  static let maxColumns = 12

  static func clamped(_ zoom: Double) -> Double {
    min(range.upperBound, max(range.lowerBound, zoom))
  }

  /// The grid, slider and pinch all use the same scale, including when the usable
  /// height changes without a change in width.
  struct Layout: Equatable {
    private let scale: Double

    init(availableWidth: CGFloat, fitting columns: Int? = nil) {
      let regular = LibraryGridZoom.widthScale(availableWidth: availableWidth)
      guard let columns else {
        scale = regular
        return
      }
      if Double(columns) < defaultValue {
        // Short, narrow windows can fit fewer than the regular four covers.
        scale = Double(max(1, columns)) / defaultValue
      } else {
        // Increase only enough to round up to the fitted count at default zoom.
        // This keeps the one-cover stop available on landscape phones.
        scale = max(regular, (Double(columns) - 0.5) / defaultValue)
      }
    }

    func columns(zoom: Double) -> Int {
      min(maxColumns, max(1, Int((clamped(zoom) * scale).rounded())))
    }

    var columnRange: ClosedRange<Int> {
      columns(zoom: range.lowerBound) ... columns(zoom: range.upperBound)
    }

    func zoom(forColumns count: Int) -> Double {
      clamped(Double(count) / scale)
    }
  }

  /// How many times the phone's column count a grid of `availableWidth` shows.
  static func widthScale(availableWidth: CGFloat) -> Double {
    max(1, Double(max(0, availableWidth) / referenceWidth).squareRoot())
  }

  /// Covers per row for `zoom` in a grid of `availableWidth`.
  static func columns(zoom: Double, availableWidth: CGFloat) -> Int {
    Layout(availableWidth: availableWidth).columns(zoom: zoom)
  }

  /// The column counts the whole zoom range reaches at `availableWidth`.
  static func columnRange(availableWidth: CGFloat) -> ClosedRange<Int> {
    Layout(availableWidth: availableWidth).columnRange
  }

  /// The zoom that shows `columns` per row at `availableWidth`; `columns(zoom:availableWidth:)` returns the
  /// same count for it, for every count in `columnRange(availableWidth:)`.
  static func zoom(forColumns columns: Int, availableWidth: CGFloat) -> Double {
    Layout(availableWidth: availableWidth).zoom(forColumns: columns)
  }

  /// The zoom a pinch has reached. Spreading the fingers (`magnification` over 1) enlarges the covers, so
  /// fewer fit per row.
  static func zoom(from start: Double, magnification: CGFloat) -> Double {
    clamped(clamped(start) / Double(max(minMagnification, magnification)))
  }

  /// Keeps a degenerate pinch from dividing by zero.
  private static let minMagnification: CGFloat = 0.01
}

/// What the library's batch bar offers for a selection, after iFly's: the bar shows for as long as selection
/// mode is on, and an action is offered only once it has something to act on.
struct LibrarySelectionBarState: Equatable {
  /// Every selected game, including ones a filter or search has since hidden.
  let selectedCount: Int
  /// Games on screen.
  let visibleCount: Int
  /// Games on screen that are selected.
  let selectedVisibleCount: Int

  /// Delete, Favorite, Unfavorite and Platform need at least one game.
  var canActOnSelection: Bool { selectedCount > 0 }
  /// Properties describes one game.
  var canShowProperties: Bool { selectedCount == 1 }
  /// Select All picks what is on screen, so it is offered while any of that is unpicked.
  var canSelectAll: Bool { selectedVisibleCount < visibleCount }
  var canDeselectAll: Bool { selectedCount > 0 }
}
