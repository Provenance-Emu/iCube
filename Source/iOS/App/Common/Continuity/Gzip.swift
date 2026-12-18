// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Reads a gzip body (RFC 1952) that arrived without `Content-Encoding`, which URLSession would have inflated
/// itself. One member only: what an Emulation Server sends for a whole library.
enum Gzip {
  private static let magic: [UInt8] = [0x1F, 0x8B]
  private static let deflate: UInt8 = 8
  private static let headerLength = 10
  private static let trailerLength = 8

  private struct Flags: OptionSet {
    let rawValue: UInt8
    static let headerCRC = Flags(rawValue: 1 << 1)
    static let extra = Flags(rawValue: 1 << 2)
    static let name = Flags(rawValue: 1 << 3)
    static let comment = Flags(rawValue: 1 << 4)
  }

  /// The body inflated when it is gzip, the body itself when it is not, and nil when it is gzip that does not
  /// inflate.
  static func inflatedIfCompressed(_ data: Data) -> Data? {
    let bytes = [UInt8](data)
    guard bytes.starts(with: magic) else { return data }
    guard bytes.count >= headerLength + trailerLength, bytes[2] == deflate else { return nil }
    let flags = Flags(rawValue: bytes[3])
    var offset = headerLength
    if flags.contains(.extra) {
      guard offset + 2 <= bytes.count else { return nil }
      offset += 2 + Int(bytes[offset]) + Int(bytes[offset + 1]) << 8
    }
    for field in [Flags.name, .comment] where flags.contains(field) {
      guard let end = bytes[min(offset, bytes.count)...].firstIndex(of: 0) else { return nil }
      offset = end + 1
    }
    if flags.contains(.headerCRC) {
      guard offset + 2 <= bytes.count,
            UInt16(truncatingIfNeeded: GameCubeBIOS.crc32(of: Data(bytes[..<offset]))) == littleEndian(bytes, at: offset, count: 2)
      else { return nil }
      offset += 2
    }
    guard offset <= bytes.count - trailerLength else { return nil }
    let payload = Data(bytes[offset ..< bytes.count - trailerLength])
    // Apple's zlib algorithm is raw DEFLATE (RFC 1951), which is what a gzip member carries.
    guard let inflated = try? (payload as NSData).decompressed(using: .zlib) as Data else { return nil }
    let trailer = bytes.count - trailerLength
    guard GameCubeBIOS.crc32(of: inflated) == littleEndian(bytes, at: trailer, count: 4),
          UInt32(truncatingIfNeeded: inflated.count) == littleEndian(bytes, at: trailer + 4, count: 4)
    else { return nil }
    return inflated
  }

  private static func littleEndian<T: FixedWidthInteger>(_ bytes: [UInt8], at offset: Int, count: Int) -> T {
    bytes[offset ..< offset + count].reversed().reduce(0) { $0 << 8 | T($1) }
  }
}
