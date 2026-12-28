import Foundation
import XCTest
@testable import iCube

final class LibraryGridSizeTests: XCTestCase {
  /// The tvOS library column at 1920 points: the screen less the rail lane and the insets either side.
  private let tvColumn: CGFloat = 1684
  /// The same column with the fast-scroll index beside it.
  private let tvColumnWithIndex: CGFloat = 1580
  private let minSpacing: CGFloat = 52
  private let floorSpacing: CGFloat = 24

  private func metrics(_ size: LibraryGridSize, width: CGFloat) -> LibraryGridSize.Metrics {
    size.tvMetrics(availableWidth: width, minSpacing: minSpacing, floorSpacing: floorSpacing)
  }

  func test_everySizeGivesADifferentColumnCountOnATV() {
    for width in [tvColumn, tvColumnWithIndex] {
      let counts = LibraryGridSize.allCases.map { metrics($0, width: width).count }
      XCTAssertEqual(counts, counts.sorted(by: >), "Compact shows the most per row, Large the fewest")
      XCTAssertEqual(Set(counts).count, counts.count, "Each size must change the layout at width \(width)")
    }
  }

  func test_comfortableKeepsTheLayoutTheLibraryHad() {
    let comfortable = metrics(.comfortable, width: tvColumn)
    XCTAssertEqual(comfortable.count, 5)
    XCTAssertEqual(comfortable.cardSize, CGSize(width: 260, height: 390))
  }

  func test_coversKeepTheCaseShapeAtEverySize() {
    for size in LibraryGridSize.allCases {
      XCTAssertEqual(size.tvCardSize.height / size.tvCardSize.width, 1.5, accuracy: 0.001)
    }
  }

  func test_rowFillsTheColumnExactlyAndNeverOverflows() {
    for size in LibraryGridSize.allCases {
      for width in [tvColumn, tvColumnWithIndex, 1200, 2400] as [CGFloat] {
        let result = metrics(size, width: width)
        let row = CGFloat(result.count) * result.cardSize.width + CGFloat(result.count - 1) * result.spacing
        XCTAssertEqual(row, width, accuracy: 0.001, "\(size) at \(width)")
        XCTAssertGreaterThanOrEqual(result.spacing, minSpacing)
      }
    }
  }

  func test_aColumnNarrowerThanOneCoverStillShowsOne() {
    let result = metrics(.large, width: 100)
    XCTAssertEqual(result.count, 1)
    XCTAssertEqual(result.spacing, minSpacing)
    XCTAssertEqual(metrics(.large, width: 0).count, 1)
  }

  func test_storedValueRoundTripsAndUnknownFallsBack() {
    for size in LibraryGridSize.allCases {
      XCTAssertEqual(LibraryGridSize(rawValue: size.rawValue), size)
    }
    XCTAssertNil(LibraryGridSize(rawValue: "huge"))
  }
}

final class LibraryGridZoomTests: XCTestCase {
  /// Grid widths: the screen less the 20 point margins.
  private let phoneSE: CGFloat = 335
  private let phone: CGFloat = 353
  private let phoneMax: CGFloat = 400
  private let phoneMaxLandscape: CGFloat = 790
  private let pad11Portrait: CGFloat = 794
  private let pad11Landscape: CGFloat = 1154
  private let pad13Landscape: CGFloat = 1326

  private var widths: [CGFloat] { [phoneSE, phone, phoneMax, phoneMaxLandscape, pad11Portrait, pad11Landscape, pad13Landscape] }

  func test_defaultIsFourPerRowOnEveryPortraitPhone() {
    for width in [phoneSE, phone, phoneMax] {
      XCTAssertEqual(LibraryGridZoom.columns(zoom: LibraryGridZoom.defaultValue, availableWidth: width), 4)
    }
  }

  func test_portraitPhoneRunsFromOneToSixPerRow() {
    for width in [phoneSE, phone, phoneMax] {
      XCTAssertEqual(LibraryGridZoom.columnRange(availableWidth: width), 1 ... 6)
    }
  }

  func test_widerGridsShowMoreCoversAndLargerOnes() {
    let zoom = LibraryGridZoom.defaultValue
    XCTAssertEqual(LibraryGridZoom.columns(zoom: zoom, availableWidth: phoneMaxLandscape), 6)
    XCTAssertEqual(LibraryGridZoom.columns(zoom: zoom, availableWidth: pad11Portrait), 6)
    XCTAssertEqual(LibraryGridZoom.columns(zoom: zoom, availableWidth: pad11Landscape), 7)
    XCTAssertEqual(LibraryGridZoom.columns(zoom: zoom, availableWidth: pad13Landscape), 7)
    var lastWidth: CGFloat = 0
    for width in [phoneMax, pad11Portrait, pad11Landscape, pad13Landscape] {
      let columns = LibraryGridZoom.columns(zoom: zoom, availableWidth: width)
      let cover = LibraryLayout.cardSize(availableWidth: width, columns: columns, spacing: 16).width
      XCTAssertGreaterThan(cover, lastWidth, "Covers grow with the grid at width \(width)")
      lastWidth = cover
    }
  }

  func test_columnsNeverLeaveTheirLimits() {
    for width in [0, 100] + widths + [5000] {
      for zoom in [-3, 0, 1, 2.4, 4, 6, 40] as [Double] {
        let columns = LibraryGridZoom.columns(zoom: zoom, availableWidth: width)
        XCTAssertGreaterThanOrEqual(columns, 1)
        XCTAssertLessThanOrEqual(columns, LibraryGridZoom.maxColumns)
      }
    }
  }

  func test_moreZoomNeverShowsFewerColumns() {
    for width in widths {
      var last = 0
      for step in 0 ... 50 {
        let columns = LibraryGridZoom.columns(zoom: 1 + Double(step) * 0.1, availableWidth: width)
        XCTAssertGreaterThanOrEqual(columns, last)
        last = columns
      }
    }
  }

  /// The slider stores a column count as a zoom; reading it back at the same width must give that count.
  func test_everySliderStopRoundTripsAtEveryWidth() {
    for width in widths {
      for columns in LibraryGridZoom.columnRange(availableWidth: width) {
        let zoom = LibraryGridZoom.zoom(forColumns: columns, availableWidth: width)
        XCTAssertTrue(LibraryGridZoom.range.contains(zoom))
        XCTAssertEqual(LibraryGridZoom.columns(zoom: zoom, availableWidth: width), columns, "\(columns) at \(width)")
      }
    }
  }

  func test_aChoiceMadeOnATabletKeepsItsPlaceOnAPhone() {
    let zoom = LibraryGridZoom.zoom(forColumns: 6, availableWidth: pad11Portrait)
    XCTAssertEqual(LibraryGridZoom.columns(zoom: zoom, availableWidth: phoneMax), 4)
  }

  func test_spreadingFingersShowsFewerPerRowAndPinchingShowsMore() {
    XCTAssertEqual(LibraryGridZoom.zoom(from: 4, magnification: 2), 2, accuracy: 0.001)
    XCTAssertEqual(LibraryGridZoom.zoom(from: 4, magnification: 0.8), 5, accuracy: 0.001)
    XCTAssertEqual(LibraryGridZoom.zoom(from: 4, magnification: 1), 4, accuracy: 0.001)
  }

  func test_pinchStopsAtTheEndsOfTheRange() {
    XCTAssertEqual(LibraryGridZoom.zoom(from: 2, magnification: 50), LibraryGridZoom.range.lowerBound)
    XCTAssertEqual(LibraryGridZoom.zoom(from: 2, magnification: 0.01), LibraryGridZoom.range.upperBound)
    XCTAssertEqual(LibraryGridZoom.zoom(from: 2, magnification: 0), LibraryGridZoom.range.upperBound)
    XCTAssertEqual(LibraryGridZoom.zoom(from: 2, magnification: -1), LibraryGridZoom.range.upperBound)
  }
}

final class LibrarySelectionBarStateTests: XCTestCase {
  private func state(selected: Int, visible: Int, selectedVisible: Int? = nil) -> LibrarySelectionBarState {
    LibrarySelectionBarState(selectedCount: selected, visibleCount: visible, selectedVisibleCount: selectedVisible ?? selected)
  }

  func test_emptySelectionOffersOnlySelectAll() {
    let state = state(selected: 0, visible: 12)
    XCTAssertFalse(state.canActOnSelection)
    XCTAssertFalse(state.canShowProperties)
    XCTAssertFalse(state.canDeselectAll)
    XCTAssertTrue(state.canSelectAll)
  }

  func test_oneGameOffersProperties() {
    let state = state(selected: 1, visible: 12)
    XCTAssertTrue(state.canActOnSelection)
    XCTAssertTrue(state.canShowProperties)
    XCTAssertTrue(state.canDeselectAll)
  }

  func test_severalGamesHideProperties() {
    XCTAssertFalse(state(selected: 2, visible: 12).canShowProperties)
  }

  func test_everythingSelectedCannotSelectMore() {
    XCTAssertFalse(state(selected: 12, visible: 12).canSelectAll)
    XCTAssertFalse(state(selected: 0, visible: 0).canSelectAll)
  }

  /// Five games picked under one filter, then a filter that shows three other games.
  func test_selectionsAFilterHidDoNotBlockSelectAll() {
    let state = state(selected: 5, visible: 3, selectedVisible: 0)
    XCTAssertTrue(state.canSelectAll)
    XCTAssertTrue(state.canDeselectAll)
    XCTAssertTrue(state.canActOnSelection)
  }

  func test_selectAllEndsOnceEveryVisibleGameIsPicked() {
    XCTAssertFalse(state(selected: 8, visible: 3, selectedVisible: 3).canSelectAll)
    XCTAssertTrue(state(selected: 8, visible: 3, selectedVisible: 2).canSelectAll)
  }
}
