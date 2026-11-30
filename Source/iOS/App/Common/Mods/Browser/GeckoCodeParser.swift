// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// One Gecko code as written in a Dolphin game ini (`[Gecko]` section) or a bare codes `.txt`.
struct GeckoCodeEntry: Equatable {
  var name: String
  var creator: String
  var notes: [String]
  /// `XXXXXXXX XXXXXXXX` lines, upper-cased.
  var lines: [String]
  /// Listed under `[Gecko_Enabled]` in the same file.
  var isEnabled: Bool

  var codeText: String { lines.joined(separator: "\n") }
  var notesText: String { notes.joined(separator: "\n") }
}

enum ModCodeFormat: String, CaseIterable {
  case gecko
  case actionReplay = "actionreplay"
}

enum GeckoCodeParser {
  /// Parses Dolphin's Gecko format:
  /// ```
  /// [Gecko]
  /// $Name [Creator]
  /// *a note
  /// 0415D3A0 3C008000
  /// [Gecko_Enabled]
  /// $Name
  /// ```
  /// Bare named blocks default to Gecko unless they contain an encrypted Action Replay-shaped line.
  /// Explicit Action Replay sections must contain a valid code line before they are offered for import.
  static func parse(_ text: String, format: ModCodeFormat = .gecko) -> [GeckoCodeEntry] {
    let rawLines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    let hasSections = rawLines.contains { $0.hasPrefix("[") && $0.hasSuffix("]") && !$0.hasPrefix("$") }
    let keepWholeBlock = format == .actionReplay || !hasSections
    var section = hasSections ? "" : format.rawValue
    var codes: [GeckoCodeEntry] = []
    var enabledNames: Set<String> = []

    for line in rawLines where !line.isEmpty {
      if line.hasPrefix("["), line.hasSuffix("]") {
        section = line.dropFirst().dropLast().lowercased()
      } else if section == format.rawValue + "_enabled" {
        if line.hasPrefix("$") { enabledNames.insert(String(line.dropFirst())) }
      } else if section == format.rawValue {
        if line.hasPrefix("$") {
          codes.append(header(String(line.dropFirst()), format: format))
        } else if line.hasPrefix("*") {
          if !codes.isEmpty { codes[codes.count - 1].notes.append(String(line.dropFirst()).trimmingCharacters(in: .whitespaces)) }
        } else if keepWholeBlock, !codes.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";") {
          // Retain the block for Action Replay detection and validation.
          let code = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace).joined(separator: " ")
          if !code.isEmpty { codes[codes.count - 1].lines.append(code) }
        } else if let code = codeLine(line), !codes.isEmpty {
          codes[codes.count - 1].lines.append(code)
        }
      }
    }
    if hasSections, format == .actionReplay {
      // Keep malformed entries in a recognized file so installation can report their rejection.
      guard codes.contains(where: { $0.lines.contains(where: isActionReplayLine) }) else { return [] }
    }

    return codes.compactMap { entry in
      var entry = entry
      if !hasSections {
        // Route mistyped encrypted lines to Action Replay too, so Gecko cannot drop them.
        let hasEncryptedShape = entry.lines.contains(where: hasEncryptedActionReplayShape)
        guard hasEncryptedShape == (format == .actionReplay) else { return nil }
        if format == .gecko {
          entry.lines = entry.lines.compactMap(codeLine)
        }
      }
      if format == .actionReplay, entry.lines.contains(where: isActionReplayLine) {
        entry.notes.append(contentsOf: entry.lines.filter { !looksLikeActionReplayCommand($0) })
        entry.lines = entry.lines.filter(looksLikeActionReplayCommand)
      }
      guard !entry.lines.isEmpty else { return nil }
      entry.isEnabled = enabledNames.contains(entry.name)
      return entry
    }
  }

  private static func header(_ text: String, format: ModCodeFormat) -> GeckoCodeEntry {
    var name = text.trimmingCharacters(in: .whitespaces)
    var creator = ""
    if format == .gecko, name.hasSuffix("]"), let open = name.lastIndex(of: "[") {
      creator = String(name[name.index(after: open) ..< name.index(before: name.endIndex)])
      name = String(name[..<open]).trimmingCharacters(in: .whitespaces)
    }
    return GeckoCodeEntry(name: name, creator: creator, notes: [], lines: [], isEnabled: false)
  }

  private static func looksLikeActionReplayCommand(_ line: String) -> Bool {
    let groups = line.split(separator: "-", omittingEmptySubsequences: false)
    if groups.count == 3, !line.contains(" "),
       zip(groups, [4, 4, 5]).filter({ $0.0.count == $0.1 }).count >= 2 {
      return true
    }
    let words = line.split(separator: " ")
    if words.count == 1, let word = words.first {
      return word.count == 8 && word.allSatisfy(\.isHexDigit)
    }
    guard words.count >= 2 else { return false }
    // Preserve extra fields and near-hex typos so the bridge can reject the original line.
    let fields = words.prefix(2)
    return fields.allSatisfy { $0.count == 8 && $0.filter(\.isHexDigit).count >= 7 } ||
      fields.contains { $0.count == 8 && $0.allSatisfy(\.isHexDigit) }
  }

  private static func isActionReplayLine(_ line: String) -> Bool {
    let words = line.split(separator: " ")
    return (words.count == 2 && codeLine(line) != nil) || isEncryptedActionReplayLine(line)
  }

  private static func hasEncryptedActionReplayShape(_ line: String) -> Bool {
    !line.contains(" ") && line.split(separator: "-", omittingEmptySubsequences: false).map(\.utf8.count) == [4, 4, 5]
  }

  private static func isEncryptedActionReplayLine(_ line: String) -> Bool {
    let groups = line.split(separator: "-", omittingEmptySubsequences: false)
    guard hasEncryptedActionReplayShape(line) else { return false }
    // Match Dolphin's decryption alphabet, including its I/L, O and S aliases.
    let alphabet = "0123456789ABCDEFGHJKMNPQRTUVWXYZILOS".utf8
    return groups.allSatisfy { group in
      group.utf8.allSatisfy { byte in
        alphabet.contains(byte) || ((97 ... 122).contains(byte) && alphabet.contains(byte - 32))
      }
    }
  }

  private static func codeLine(_ line: String) -> String? {
    let parts = line.split(whereSeparator: \.isWhitespace)
    guard parts.count >= 2, parts[0].count == 8, parts[1].count == 8,
          parts[0].allSatisfy(\.isHexDigit), parts[1].allSatisfy(\.isHexDigit) else { return nil }
    return "\(parts[0]) \(parts[1])".uppercased()
  }
}
