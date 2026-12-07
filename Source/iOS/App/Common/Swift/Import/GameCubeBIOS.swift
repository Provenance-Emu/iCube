// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import zlib

/// Finds GameCube BIOS (IPL) dumps the user imported like a game and files them where the core
/// looks: `User/GC/<USA|EUR|JAP>/IPL.bin`. A dump is recognised by its size and CRC32 alone, the
/// same hashes `CBoot::Load_BS2` accepts, so the file's name does not matter.
enum GameCubeBIOS {
  enum Kind: Equatable {
    case ntsc, pal, mpal

    /// The folders this dump serves. An NTSC console ROM is the same for USA and Japan.
    var regions: [Region] {
      switch self {
      case .ntsc: return [.usa, .japan]
      case .pal: return [.europe]
      case .mpal: return [.usa]
      }
    }
  }

  enum Region: String, CaseIterable {
    case usa = "USA", europe = "EUR", japan = "JAP"

    var title: String {
      switch self {
      case .usa: return L("USA")
      case .europe: return L("Europe")
      case .japan: return L("Japan")
      }
    }
  }

  /// Every official dump is exactly 2 MiB.
  static let dumpSize = 2 * 1024 * 1024
  static let fileName = "IPL.bin"

  /// CRC32 of the whole file, as listed in `Source/Core/Core/Boot/Boot.cpp`.
  static func kind(forCRC32 crc: UInt32) -> Kind? {
    switch crc {
    case 0x6DAC_1F2A, 0xD5E6_FEEA, 0xD235_E3F9, 0x8657_3808: return .ntsc
    case 0x4F31_9F43, 0xAD1B_7F16: return .pal
    case 0x667D_0B64: return .mpal
    default: return nil
    }
  }

  static func crc32(of data: Data) -> UInt32 {
    data.withUnsafeBytes { buffer in
      UInt32(truncatingIfNeeded: zlib.crc32(0, buffer.bindMemory(to: UInt8.self).baseAddress, uInt(buffer.count)))
    }
  }

  /// The kind of dump at `url`, or nil. Reads the file only when its size already matches.
  static func kind(ofFileAt url: URL, fileManager: FileManager = .default) -> Kind? {
    guard let size = (try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? Int, size == dumpSize,
          let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
    return kind(forCRC32: crc32(of: data))
  }

  static func destination(for region: Region, userDirectory: URL) -> URL {
    userDirectory.appendingPathComponent("GC", isDirectory: true)
      .appendingPathComponent(region.rawValue, isDirectory: true)
      .appendingPathComponent(fileName)
  }

  static func installedRegions(userDirectory: URL, fileManager: FileManager = .default) -> [Region] {
    Region.allCases.filter { fileManager.fileExists(atPath: destination(for: $0, userDirectory: userDirectory).path) }
  }

  /// Files every dump found at the top level of `folder`. A region that already has a BIOS is
  /// left alone and nothing is overwritten. A dump leaves `folder` once it has been filed and every
  /// region it serves has a BIOS, so it stops showing up among the games; one that was not needed,
  /// or whose copy failed for a region, stays where it is for the next scan.
  /// - Returns: The regions that gained a BIOS.
  @discardableResult
  static func adoptDumps(in folder: URL, userDirectory: URL, fileManager: FileManager = .default) -> [Region] {
    let candidates = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey],
                                                           options: [.skipsHiddenFiles])) ?? []
    var gained: [Region] = []
    for url in candidates {
      guard let kind = kind(ofFileAt: url, fileManager: fileManager) else { continue }
      var filed = false
      for region in kind.regions {
        let target = destination(for: region, userDirectory: userDirectory)
        guard !fileManager.fileExists(atPath: target.path) else { continue }
        do {
          try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
          // Staged beside the target and renamed in: the core takes any file at `target` as a BIOS.
          let staged = target.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).importing")
          try fileManager.copyItem(at: url, to: staged)
          do {
            try fileManager.moveItem(at: staged, to: target)
          } catch {
            try? fileManager.removeItem(at: staged)
            throw error
          }
          gained.append(region)
          filed = true
        } catch {
          continue
        }
      }
      let served = kind.regions.allSatisfy { fileManager.fileExists(atPath: destination(for: $0, userDirectory: userDirectory).path) }
      if filed, served { try? fileManager.removeItem(at: url) }
    }
    return gained
  }
}

/// The app's own folders, for callers that cannot pass them (Objective-C, the settings screen).
@objc(DOLGameCubeBIOSInstaller)
final class GameCubeBIOSInstaller: NSObject {
  /// Files any BIOS dump sitting in the Software folder. Returns whether a region gained one.
  @objc @discardableResult
  static func adoptFromSoftwareFolder() -> Bool {
    guard let user = DolphinPaths.userDirectoryURL() else { return false }
    let software = URL(fileURLWithPath: UserFolderUtil.getSoftwareFolder(), isDirectory: true)
    return !GameCubeBIOS.adoptDumps(in: software, userDirectory: user).isEmpty
  }

  static func installedRegions() -> [GameCubeBIOS.Region] {
    guard let user = DolphinPaths.userDirectoryURL() else { return [] }
    return GameCubeBIOS.installedRegions(userDirectory: user)
  }
}
