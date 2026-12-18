// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import zlib

/// Reads a gzip body (RFC 1952) that arrived without `Content-Encoding`, which URLSession would have inflated
/// itself. One member only: what an Emulation Server sends for a whole library.
enum Gzip {
  private static let magic: [UInt8] = [0x1F, 0x8B]
  private static let deflate: UInt8 = 8
  private static let headerLength = 10
  private static let trailerLength = 8
  /// Larger than any real library's snapshot; a body that inflates past it is refused, so a few kilobytes of
  /// crafted DEFLATE cannot fill memory.
  static let maximumInflatedSize = 256 << 20

  private struct Flags: OptionSet {
    let rawValue: UInt8
    static let headerCRC = Flags(rawValue: 1 << 1)
    static let extra = Flags(rawValue: 1 << 2)
    static let name = Flags(rawValue: 1 << 3)
    static let comment = Flags(rawValue: 1 << 4)
  }

  /// The body inflated when it is gzip, the body itself when it is not, and nil when it is gzip that does not
  /// inflate or would inflate past `limit` bytes.
  static func inflatedIfCompressed(_ data: Data, limit: Int = maximumInflatedSize) -> Data? {
    let bytes = [UInt8](data)
    guard bytes.starts(with: magic) else { return data }
    guard bytes.count >= headerLength + trailerLength, bytes[2] == deflate else { return nil }
    let flags = Flags(rawValue: bytes[3])
    var offset = headerLength
    if flags.contains(.extra) {
      guard offset + 2 <= bytes.count else { return nil }
      offset += 2 + (Int(bytes[offset]) | Int(bytes[offset + 1]) << 8)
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
    let trailer = bytes.count - trailerLength
    // The size the member says it inflates to (modulo 2^32): refuse a large one before inflating anything.
    let declaredSize: UInt32 = littleEndian(bytes, at: trailer + 4, count: 4)
    guard Int(declaredSize) <= limit, let inflated = inflateRaw(Data(bytes[offset ..< trailer]), limit: limit)
    else { return nil }
    guard GameCubeBIOS.crc32(of: inflated) == littleEndian(bytes, at: trailer, count: 4),
          UInt32(truncatingIfNeeded: inflated.count) == littleEndian(bytes, at: trailer + 4, count: 4)
    else { return nil }
    return inflated
  }

  /// Inflates raw DEFLATE (RFC 1951), which is what a gzip member carries, a chunk at a time, stopping once the
  /// output passes `limit`.
  private static func inflateRaw(_ payload: Data, limit: Int) -> Data? {
    var stream = z_stream()
    guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
    defer { _ = inflateEnd(&stream) }
    var output = Data()
    var chunk = [UInt8](repeating: 0, count: 64 << 10)
    var status = Z_OK
    payload.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
      stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
      stream.avail_in = uInt(input.count)
      while status == Z_OK {
        chunk.withUnsafeMutableBufferPointer { buffer in
          stream.next_out = buffer.baseAddress
          stream.avail_out = uInt(buffer.count)
          status = inflate(&stream, Z_NO_FLUSH)
          output.append(buffer.baseAddress!, count: buffer.count - Int(stream.avail_out))
        }
        if output.count > limit { status = Z_DATA_ERROR }
      }
      stream.next_in = nil
    }
    return status == Z_STREAM_END ? output : nil
  }

  private static func littleEndian<T: FixedWidthInteger>(_ bytes: [UInt8], at offset: Int, count: Int) -> T {
    bytes[offset ..< offset + count].reversed().reduce(0) { $0 << 8 | T($1) }
  }
}
