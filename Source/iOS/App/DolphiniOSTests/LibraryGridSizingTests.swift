import Foundation
import XCTest
@testable import iCube

final class LibraryGridSizingTests: XCTestCase {
  func testCompactGridFitsFirstTitleBetweenNavigationAndDock() {
    // 874 × 402 simulator, after side margins, navigation, dock and grid padding.
    let count = LibraryLayout.compactColumns(availableWidth: 710, height: 218, spacing: 16, headline: 21, caption: 15)
    let slot = LibraryLayout.cardSize(availableWidth: 710, columns: count, spacing: 16)
    let cover = (slot.width - 14) * 1.5
    XCTAssertEqual(count, 6)
    XCTAssertLessThanOrEqual(cover + 14 + 12 + 42 + 6, 218)
    XCTAssertEqual(LibraryLayout.compactColumns(availableWidth: 710, height: 440, spacing: 16, headline: 21, caption: 15), 4)
    XCTAssertEqual(LibraryLayout.compactColumns(availableWidth: 0, height: 0, spacing: 16, headline: 21, caption: nil), 2)
  }

  func testCompactZoomMatchesTheSliderAndPinch() {
    let width = LibraryGridZoom.width(available: 710, fitting: 6)
    XCTAssertEqual(LibraryGridZoom.columns(zoom: LibraryGridZoom.defaultValue, availableWidth: width), 6)
    XCTAssertEqual(LibraryGridZoom.columnRange(availableWidth: width).lowerBound, 1)
    XCTAssertEqual(LibraryGridZoom.width(available: 710, fitting: 4), 710)
    for count in LibraryGridZoom.columnRange(availableWidth: width) {
      let stored = LibraryGridZoom.zoom(forColumns: count, availableWidth: width)
      let unchanged = LibraryGridZoom.zoom(from: stored, magnification: 1)
      XCTAssertEqual(LibraryGridZoom.columns(zoom: unchanged, availableWidth: width), count)
    }
  }

  func testPageRowsIncludeBothTitleLinesAndOptionalSubtitle() {
    XCTAssertEqual(LibraryLayout.pageRows(height: 840, cover: 210, spacing: 16, headline: 21, caption: nil), 3)
    XCTAssertEqual(LibraryLayout.pageRows(height: 840, cover: 210, spacing: 16, headline: 21, caption: 15), 2)
    XCTAssertEqual(LibraryLayout.pageRows(height: 400, cover: 360, spacing: 16, headline: 44, caption: 30), 1)
  }

  func test_accessibilityTextGetsWideColumns() {
    XCTAssertEqual(LibraryLayout.accessibilityColumns(availableWidth: 358, spacing: 16), 1)
    XCTAssertEqual(LibraryLayout.accessibilityColumns(availableWidth: 992, spacing: 16), 3)
    XCTAssertEqual(LibraryLayout.accessibilityColumns(availableWidth: 0, spacing: 16), 1)
  }

  func test_aLoneCoverFillsAPortraitPhoneButFitsALandscapeOne() {
    XCTAssertEqual(LibraryLayout.singleCoverWidth(availableWidth: 400, visibleHeight: 740, accessibility: false), 400)
    XCTAssertEqual(LibraryLayout.singleCoverWidth(availableWidth: 335, visibleHeight: 600, accessibility: false), 335)
    let landscape = LibraryLayout.singleCoverWidth(availableWidth: 790, visibleHeight: 290, accessibility: false)
    XCTAssertEqual(landscape * 1.5, 290, accuracy: 0.001, "The cover is as tall as the grid on screen")
    XCTAssertEqual(LibraryLayout.singleCoverWidth(availableWidth: 790, visibleHeight: 60, accessibility: false), 140)
    XCTAssertEqual(LibraryLayout.singleCoverWidth(availableWidth: 400, visibleHeight: 740, accessibility: true), 254)
    XCTAssertEqual(LibraryLayout.singleCoverWidth(availableWidth: 200, visibleHeight: 740, accessibility: true), 200)
  }

  func test_morePerRowShrinksArtworkAndFewerEnlargesIt() {
    let fewer = LibraryLayout.cardSize(availableWidth: 358, columns: 2, spacing: 16)
    let more = LibraryLayout.cardSize(availableWidth: 358, columns: 3, spacing: 16)
    XCTAssertGreaterThan(fewer.width, more.width)
    XCTAssertGreaterThan(fewer.height, more.height)
    XCTAssertEqual(fewer.width * 2 + 16, 358, accuracy: 0.001)
    XCTAssertEqual(more.width * 3 + 32, 358, accuracy: 0.001)
  }

  func test_coverAspectRatioSurvivesPhoneAndTabletColumnCounts() {
    for available: CGFloat in [358, 736, 992] {
      for columns in 1 ... 12 {
        let size = LibraryLayout.cardSize(availableWidth: available, columns: columns, spacing: 16)
        XCTAssertEqual(size.height / size.width, 1.5, accuracy: 0.001)
        XCTAssertEqual(size.width * CGFloat(columns) + CGFloat(columns - 1) * 16, available, accuracy: 0.001)
      }
    }
  }

  func test_transientZeroWidthNeverProducesNegativeFrames() {
    let size = LibraryLayout.cardSize(availableWidth: 0, columns: 8, spacing: 16)
    XCTAssertEqual(size, .zero)
  }
}

#if os(iOS)
import SwiftUI

@MainActor
final class LibraryGridCardRenderTests: XCTestCase {
  func testLandscapeFilterBarFitsACompactBottomInset() {
    struct Fixture: View {
      @FocusState var focused: Bool
      let expanded: Bool
      var body: some View {
        LibrarySearchFilterBar(selection: .constant(.all), searchText: .constant(""),
                               isExpanded: .constant(expanded), searchFieldFocus: $focused,
                               games: [0, 1].map { platform in
                                 TVGameItem(demoTitle: "Game", gameID: "GTEST1", platform: platform,
                                            maker: "Test", countryName: "USA", fileSize: 1, accentHue: 0.3)
                               }, overrides: [:])
      }
    }
    for expanded in [false, true] {
      let host = UIHostingController(rootView: Fixture(expanded: expanded).environment(\.verticalSizeClass, .compact))
      let size = host.sizeThatFits(in: CGSize(width: 568, height: 320))
      XCTAssertLessThanOrEqual(size.width, 568)
      XCTAssertGreaterThanOrEqual(size.height, 44)
      XCTAssertLessThan(size.height, 80)
    }
  }

  func test_realCardArtworkFollowsGridSlotWidth() throws {
    let item = TVGameItem(demoTitle: "Grid Size", gameID: "GTEST1", platform: 0,
                          maker: "Test", countryName: "USA", fileSize: 1, accentHue: 0.3)
    var widths: [Int] = []
    for columns in [2, 3] {
      let size = LibraryLayout.cardSize(availableWidth: 358, columns: columns, spacing: 16)
      let card = GameGridItem(
        item: item, select: { _ in }, focusedFilePath: .constant(nil),
        showProperties: { _ in }, showCheatList: { _ in }, downloadGeckoAction: { _ in },
        presentCheatGecko: { _ in }, presentCheatAR: { _ in }, requestDelete: { _ in },
        showFavoriteToggle: { _ in }, showStorageAlert: { _ in }, setDefaultISO: { _ in },
        showCacheInfo: { _ in }, showSaveStates: { _ in }, showMods: { _ in },
        showModManager: { _ in }, moddedVariants: [], moddedInfo: nil,
        autoPreCacheProgress: 0, isAutoPreCaching: false, showSubtitles: false, cardSize: size)
      let renderer = ImageRenderer(content: card)
      renderer.scale = 1
      let image = try XCTUnwrap(renderer.cgImage)
      XCTAssertEqual(CGFloat(image.width), size.width, accuracy: 1)
      widths.append(image.width)
    }
    XCTAssertGreaterThan(widths[0], widths[1])
  }
}
#endif
