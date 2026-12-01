// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#if os(iOS)
import UIKit
import XCTest
@testable import iCube

/// The player's NES and SNES button remap (SkinKit#89): merging over the Virtual Console defaults, reset,
/// per-family and per-pad independence, and that a remapped skin button reaches the pad write.
final class SkinVirtualConsoleRemapTests: XCTestCase {
  private typealias ID = TouchOverlayDefaults.ButtonID

  private var defaults: UserDefaults!

  override func setUp() {
    super.setUp()
    defaults = UserDefaults(suiteName: "SkinVirtualConsoleRemapTests")
    defaults.removePersistentDomain(forName: "SkinVirtualConsoleRemapTests")
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: "SkinVirtualConsoleRemapTests")
    super.tearDown()
  }

  private func action(_ name: String, _ padKind: TouchOverlayPadKind, _ gameType: SkinGameType, _ remap: SkinVirtualConsoleRemap) -> SkinAction? {
    SkinInputMap.action(for: [name], padKind: padKind, gameType: gameType, remap: remap)
  }

  private func swapped(family: SkinFamily, padKind: TouchOverlayPadKind) -> SkinVirtualConsoleRemap {
    var remap = SkinVirtualConsoleRemap()
    let a = SkinInputMap.defaultTarget(for: "a", family: family, padKind: padKind)!
    let b = SkinInputMap.defaultTarget(for: "b", family: family, padKind: padKind)!
    remap.set(b, for: "a", family: family, padKind: padKind)
    remap.set(a, for: "b", family: family, padKind: padKind)
    return remap
  }

  // MARK: Merge

  func testNoRemapIsTheVirtualConsoleDefaults() {
    let none = SkinVirtualConsoleRemap()
    XCTAssertEqual(action("a", .gameCube, .nes, none), .control(.button(id: ID.gcA)))
    XCTAssertEqual(action("select", .gameCube, .snes, none), .control(.button(id: ID.gcZ)))
    XCTAssertEqual(action("a", .wiiRemoteSideways, .nes, none), .control(.button(id: ID.wiiTwo)))
  }

  func testSwappingNESAAndBSwapsWhatTheSkinPresses() {
    let remap = swapped(family: .nes, padKind: .gameCube)
    XCTAssertEqual(action("a", .gameCube, .nes, remap), .control(.button(id: ID.gcB)))
    XCTAssertEqual(action("b", .gameCube, .nes, remap), .control(.button(id: ID.gcA)))
    XCTAssertEqual(action("start", .gameCube, .nes, remap), .control(.button(id: ID.gcStart)), "untouched buttons keep their default")
  }

  func testRemapCanPointAtAnAxisTriggerAndBack() {
    var remap = SkinVirtualConsoleRemap()
    remap.set("l", for: "a", family: .snes, padKind: .gameCube)
    XCTAssertEqual(action("a", .gameCube, .snes, remap), .control(.axisButton(id: ID.gcTriggerL)))
  }

  func testRemapKeepsAppActionsAndCaseInsensitivity() {
    let remap = swapped(family: .nes, padKind: .gameCube)
    XCTAssertEqual(action("menu", .gameCube, .nes, remap), .menu)
    XCTAssertEqual(action("A", .gameCube, .nes, remap), .control(.button(id: ID.gcB)))
  }

  func testRemapNeverAddsAButtonTheFamilyLacks() {
    var remap = SkinVirtualConsoleRemap()
    remap.set("a", for: "x", family: .nes, padKind: .gameCube)
    XCTAssertNil(action("x", .gameCube, .nes, remap), "a NES skin has no X")
    XCTAssertEqual(SkinInputMap.remappableButtons(family: .nes, padKind: .gameCube), ["a", "b", "start", "select"])
    XCTAssertEqual(SkinInputMap.remappableButtons(family: .snes, padKind: .gameCube),
                   ["a", "b", "x", "y", "l", "r", "start", "select"])
    XCTAssertEqual(SkinInputMap.remappableButtons(family: .snes, padKind: .wiiRemoteSideways), [], "SNES VC has no sideways remote")
  }

  func testStoredEntriesNamingUnknownTargetsAreIgnored() {
    let remap = SkinVirtualConsoleRemap(json: #"{"nes":{"gameCube":{"a":"nonsense","b":"two","zz":"a"}}}"#)
    XCTAssertEqual(remap.target(for: "a", family: .nes, padKind: .gameCube), "a")
    XCTAssertEqual(remap.target(for: "b", family: .nes, padKind: .gameCube), "b")
    XCTAssertNil(remap.target(for: "zz", family: .nes, padKind: .gameCube))
    XCTAssertEqual(action("a", .gameCube, .nes, remap), .control(.button(id: ID.gcA)), "unknown target")
    XCTAssertEqual(action("b", .gameCube, .nes, remap), .control(.button(id: ID.gcB)), "a Wii target on the GameCube pad")
    XCTAssertNil(action("zz", .gameCube, .nes, remap))
  }

  func testUnreadableStoredJSONIsTheDefaults() {
    for bad in [nil, "", "not json", "[1,2]"] {
      XCTAssertTrue(SkinVirtualConsoleRemap(json: bad).isEmpty)
    }
  }

  func testChoosingTheDefaultStoresNothing() {
    var remap = swapped(family: .nes, padKind: .gameCube)
    XCTAssertFalse(remap.isEmpty)
    remap.set("a", for: "a", family: .nes, padKind: .gameCube)
    remap.set("b", for: "b", family: .nes, padKind: .gameCube)
    XCTAssertTrue(remap.isEmpty)
    XCTAssertEqual(remap.json, "")
  }

  // MARK: Distinct targets

  func testEachFamilyAndTargetPadKeepsItsOwnRemap() {
    var remap = SkinVirtualConsoleRemap()
    remap.set("b", for: "a", family: .nes, padKind: .gameCube)
    XCTAssertEqual(action("a", .gameCube, .nes, remap), .control(.button(id: ID.gcB)))
    XCTAssertEqual(action("a", .wiiClassic, .nes, remap), .control(.button(id: ID.classicA)), "the Classic pad is its own target")
    XCTAssertEqual(action("a", .wiiRemoteSideways, .nes, remap), .control(.button(id: ID.wiiTwo)))
    XCTAssertEqual(action("a", .gameCube, .snes, remap), .control(.button(id: ID.gcA)), "SNES is its own family")
  }

  func testTargetsAreThePadsOwnButtons() {
    let classic = SkinInputMap.remapTargets(padKind: .wiiClassic).map(\.name)
    XCTAssertTrue(classic.contains("zl"))
    XCTAssertFalse(classic.contains("z"))
    let sideways = SkinInputMap.remapTargets(padKind: .wiiRemoteSideways).map(\.name)
    XCTAssertTrue(sideways.contains("one") && sideways.contains("two"))
    XCTAssertTrue(SkinInputMap.remapTargets(padKind: .wiiRemote).isEmpty)
    for padKind in [TouchOverlayPadKind.gameCube, .wiiClassic, .wiiRemoteSideways] {
      let names = SkinInputMap.remapTargets(padKind: padKind).map(\.name)
      XCTAssertEqual(Set(names).count, names.count, "target names are unique on \(padKind)")
    }
  }

  func testEveryDefaultIsAListedTarget() {
    for (family, gameType) in [(SkinFamily.nes, SkinGameType.nes), (.snes, .snes)] {
      for padKind in gameType.padKinds {
        for button in SkinInputMap.remappableButtons(family: family, padKind: padKind) {
          XCTAssertNotNil(SkinInputMap.defaultTarget(for: button, family: family, padKind: padKind), "\(family) \(button) on \(padKind)")
        }
      }
    }
  }

  // MARK: Persistence and reset

  func testSaveAndLoadRoundTrip() {
    let remap = swapped(family: .nes, padKind: .wiiClassic)
    remap.save(to: defaults)
    XCTAssertNotNil(defaults.string(forKey: SkinVirtualConsoleRemap.defaultsKey))
    let loaded = SkinVirtualConsoleRemap.load(from: defaults)
    XCTAssertEqual(loaded, remap)
    XCTAssertEqual(action("a", .wiiClassic, .nes, loaded), .control(.button(id: ID.classicB)))
  }

  func testResetRestoresDefaultsAndClearsStorage() {
    swapped(family: .snes, padKind: .gameCube).save(to: defaults)
    SkinVirtualConsoleRemap.reset(in: defaults)
    XCTAssertNil(defaults.object(forKey: SkinVirtualConsoleRemap.defaultsKey))
    let loaded = SkinVirtualConsoleRemap.load(from: defaults)
    XCTAssertTrue(loaded.isEmpty)
    XCTAssertEqual(action("a", .gameCube, .snes, loaded), .control(.button(id: ID.gcA)))
  }

  func testResetOnePadLeavesTheOthers() {
    var remap = swapped(family: .nes, padKind: .gameCube)
    remap.set("b", for: "a", family: .nes, padKind: .wiiClassic)
    remap.set("b", for: "a", family: .snes, padKind: .gameCube)
    remap.reset(family: .nes, padKind: .gameCube)
    XCTAssertEqual(action("a", .gameCube, .nes, remap), .control(.button(id: ID.gcA)))
    XCTAssertEqual(action("a", .wiiClassic, .nes, remap), .control(.button(id: ID.classicB)))
    XCTAssertEqual(action("a", .gameCube, .snes, remap), .control(.button(id: ID.gcB)))
  }

  func testSavingAnEmptyRemapRemovesTheKey() {
    swapped(family: .nes, padKind: .gameCube).save(to: defaults)
    SkinVirtualConsoleRemap().save(to: defaults)
    XCTAssertNil(defaults.object(forKey: SkinVirtualConsoleRemap.defaultsKey))
  }

  // MARK: Event routing

  private func overlay(_ remap: SkinVirtualConsoleRemap, gameType: SkinGameType, padKind: TouchOverlayPadKind) -> SkinOverlayInput {
    let size = CGSize(width: 400, height: 800)
    let buttons = ["a", "b"].enumerated().map { index, name in
      SkinItem(inputs: .buttons([name]), frame: CGRect(x: 100 * index, y: 100, width: 60, height: 60),
               extendedEdges: .zero, asset: nil, thumbstick: nil)
    }
    let rep = SkinRepresentation(mappingSize: size, items: buttons, screens: [], background: nil, translucent: false, extendedEdges: .zero)
    return SkinOverlayInput(layout: SkinLayout.make(rep, canvas: size), padKind: padKind, gameType: gameType, remap: remap)
  }

  func testTouchingTheSkinsAButtonWritesTheRemappedPadButton() {
    let point = CGPoint(x: 30, y: 130)
    let plain = overlay(SkinVirtualConsoleRemap(), gameType: .nes, padKind: .gameCube)
    let plainHits = plain.hits(at: point, previous: [])
    XCTAssertEqual(plain.writes(now: plainHits, previous: []), [SkinOverlayInput.Write(channel: .button, id: ID.gcA, pressed: true)])

    let remapped = overlay(swapped(family: .nes, padKind: .gameCube), gameType: .nes, padKind: .gameCube)
    let hits = remapped.hits(at: point, previous: [])
    XCTAssertEqual(remapped.writes(now: hits, previous: []), [SkinOverlayInput.Write(channel: .button, id: ID.gcB, pressed: true)])
    XCTAssertEqual(remapped.writes(now: [], previous: hits), [SkinOverlayInput.Write(channel: .button, id: ID.gcB, pressed: false)],
                   "the release goes to the same remapped pad button")
  }

  func testRemapDoesNotTouchAGameCubeSkin() {
    let remapped = overlay(swapped(family: .nes, padKind: .gameCube), gameType: .gameCube, padKind: .gameCube)
    let hits = remapped.hits(at: CGPoint(x: 30, y: 130), previous: [])
    XCTAssertEqual(remapped.writes(now: hits, previous: []), [SkinOverlayInput.Write(channel: .button, id: ID.gcA, pressed: true)])
  }

  func testRemapToAnAnalogTriggerWritesTheAxisChannel() {
    var remap = SkinVirtualConsoleRemap()
    remap.set("r", for: "a", family: .snes, padKind: .gameCube)
    let sut = overlay(remap, gameType: .snes, padKind: .gameCube)
    let hits = sut.hits(at: CGPoint(x: 30, y: 130), previous: [])
    XCTAssertEqual(sut.writes(now: hits, previous: []), [SkinOverlayInput.Write(channel: .axis, id: ID.gcTriggerR, pressed: true)])
  }
}
#endif
