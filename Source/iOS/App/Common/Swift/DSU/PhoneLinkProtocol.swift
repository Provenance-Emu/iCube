// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// One message of the phone and TV link: the control channel beside a phone's DSU server.
///
/// On the wire each message is one JSON object on one line, ending in a newline. `v` is the
/// protocol version and `t` the type; the other keys are the type's fields, all optional. A reader
/// ignores a type or a key it does not know and drops a value it cannot read, so either side can
/// be the newer build. The field names are listed in
/// `docs/superpowers/specs/2026-12-07-input-routing-redesign-design.md` ("Link protocol").
enum PhoneLinkMessage: Equatable {
  /// The version this build writes. A higher version is read the same way: later versions only add.
  static let version = 1

  case hello(Hello)
  /// Phone to TV: how the phone's remote screen is set up.
  case phoneState(PhoneState)
  /// TV to phone: change the remote screen. Carries only the fields to change.
  case setPhone(PhoneState)
  /// TV to phone: what the phone is for the TV now.
  case role(Role)
  /// Phone to TV: what the phone asks to be.
  case setRole(Role)
  /// TV to phone: the TV settings the phone may show and change.
  case tvSettings(TVSettings)
  /// Phone to TV: change those settings. Carries only the fields to change.
  case setTV(TVSettings)

  /// What a phone can feed.
  enum Capability: String, CaseIterable {
    case buttons, gyro, accel, touch
  }

  /// The remote screen's layout, in the values the Bonjour record's `layout` key uses.
  enum Layout: String {
    case appleVirtual
    case gamecube = "gc"
    case wii
    case pointer
  }

  enum Pointer: String {
    case gyro, touchFollow, touchDrag
  }

  /// Whether the phone holds a player slot of its own or feeds another player's.
  enum Attachment: String {
    case attached, player
  }

  /// A role's part a phone can feed for a player.
  enum Feed: String, CaseIterable {
    case buttons, pointer, remoteMotion, nunchukMotion
  }

  struct Hello: Equatable {
    /// The app's version string.
    var app: String?
    /// The device's name as its user knows it.
    var name: String?
    /// The phone's stable id, the `pid` of its Bonjour record. The TV sends none.
    var pid: String?
    /// The TV sends none.
    var capabilities: [Capability] = []
  }

  struct PhoneState: Equatable {
    var layout: Layout?
    /// The extension shown with a Wii layout, for example "classic". Empty means none.
    var ext: String?
    var sideways: Bool?
    var pointer: Pointer?
    var mirrorButtons: Bool?

    /// This state with every field `patch` carries replaced.
    func merging(_ patch: PhoneState) -> PhoneState {
      PhoneState(layout: patch.layout ?? layout, ext: patch.ext ?? ext, sideways: patch.sideways ?? sideways,
                 pointer: patch.pointer ?? pointer, mirrorButtons: patch.mirrorButtons ?? mirrorButtons)
    }
  }

  struct Role: Equatable {
    /// The player number, 1 to 4.
    var player: Int?
    var attachment: Attachment?
    /// What the phone feeds. `nil` in a request leaves it to the TV.
    var feeds: [Feed]?
  }

  struct TVSettings: Equatable {
    var pointerSensitivity: Double?
    var invertX: Bool?
    var invertY: Bool?
    /// Only in `setTV`: recenter the pointer now.
    var recenter: Bool?
    /// Only in `tvSettings`: the running game's title. Empty means no game is running.
    var game: String?

    func merging(_ patch: TVSettings) -> TVSettings {
      TVSettings(pointerSensitivity: patch.pointerSensitivity ?? pointerSensitivity,
                 invertX: patch.invertX ?? invertX, invertY: patch.invertY ?? invertY,
                 recenter: nil, game: patch.game ?? game)
    }
  }
}

// MARK: - Wire format

extension PhoneLinkMessage {
  private enum Key {
    static let version = "v"
    static let type = "t"
    static let app = "app"
    static let name = "name"
    static let pid = "pid"
    static let capabilities = "caps"
    static let layout = "layout"
    static let ext = "ext"
    static let sideways = "sideways"
    static let pointer = "pointer"
    static let mirrorButtons = "mirror"
    static let player = "player"
    static let attachment = "mode"
    static let feeds = "feeds"
    static let pointerSensitivity = "sens"
    static let invertX = "invertX"
    static let invertY = "invertY"
    static let recenter = "recenter"
    static let game = "game"
  }

  private enum TypeName {
    static let hello = "hello"
    static let phoneState = "phoneState"
    static let setPhone = "setPhone"
    static let role = "role"
    static let setRole = "setRole"
    static let tvSettings = "tvSettings"
    static let setTV = "setTV"
  }

  private static let newline = UInt8(ascii: "\n")

  /// The message as one line, newline included.
  func encoded() -> Data {
    var object = fields()
    object[Key.version] = Self.version
    object[Key.type] = typeName
    // Sorted keys so the same message is always the same bytes. JSONSerialization escapes line
    // breaks inside strings, so the object never spans lines.
    var data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    data.append(Self.newline)
    return data
  }

  /// The message on `line` (with or without its newline). `nil` for anything that is not a
  /// versioned message of a known type.
  static func decode(_ line: Data) -> PhoneLinkMessage? {
    guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
          let version = integer(object[Key.version]), version >= 1,
          let type = object[Key.type] as? String
    else { return nil }
    switch type {
    case TypeName.hello: return .hello(hello(object))
    case TypeName.phoneState: return .phoneState(phoneState(object))
    case TypeName.setPhone: return .setPhone(phoneState(object))
    case TypeName.role: return .role(role(object))
    case TypeName.setRole: return .setRole(role(object))
    case TypeName.tvSettings: return .tvSettings(tvSettings(object))
    case TypeName.setTV: return .setTV(tvSettings(object))
    default: return nil
    }
  }

  private var typeName: String {
    switch self {
    case .hello: return TypeName.hello
    case .phoneState: return TypeName.phoneState
    case .setPhone: return TypeName.setPhone
    case .role: return TypeName.role
    case .setRole: return TypeName.setRole
    case .tvSettings: return TypeName.tvSettings
    case .setTV: return TypeName.setTV
    }
  }

  private func fields() -> [String: Any] {
    var object: [String: Any] = [:]
    switch self {
    case .hello(let hello):
      object[Key.app] = hello.app
      object[Key.name] = hello.name
      object[Key.pid] = hello.pid
      if !hello.capabilities.isEmpty { object[Key.capabilities] = hello.capabilities.map(\.rawValue) }
    case .phoneState(let state), .setPhone(let state):
      object[Key.layout] = state.layout?.rawValue
      object[Key.ext] = state.ext
      object[Key.sideways] = state.sideways
      object[Key.pointer] = state.pointer?.rawValue
      object[Key.mirrorButtons] = state.mirrorButtons
    case .role(let role), .setRole(let role):
      object[Key.player] = role.player
      object[Key.attachment] = role.attachment?.rawValue
      object[Key.feeds] = role.feeds?.map(\.rawValue)
    case .tvSettings(let settings), .setTV(let settings):
      object[Key.pointerSensitivity] = settings.pointerSensitivity
      object[Key.invertX] = settings.invertX
      object[Key.invertY] = settings.invertY
      object[Key.recenter] = settings.recenter
      object[Key.game] = settings.game
    }
    return object
  }

  private static func hello(_ object: [String: Any]) -> Hello {
    Hello(app: object[Key.app] as? String, name: object[Key.name] as? String, pid: object[Key.pid] as? String,
          capabilities: strings(object[Key.capabilities])?.compactMap(Capability.init(rawValue:)) ?? [])
  }

  /// The players a role may name.
  static let playerRange = 1 ... 4

  private static func phoneState(_ object: [String: Any]) -> PhoneState {
    PhoneState(layout: (object[Key.layout] as? String).flatMap(Layout.init(rawValue:)),
               ext: object[Key.ext] as? String,
               sideways: boolean(object[Key.sideways]),
               pointer: (object[Key.pointer] as? String).flatMap(Pointer.init(rawValue:)),
               mirrorButtons: boolean(object[Key.mirrorButtons]))
  }

  private static func role(_ object: [String: Any]) -> Role {
    // A number that is not a player is dropped like any other value that cannot be read.
    Role(player: integer(object[Key.player]).flatMap { playerRange.contains($0) ? $0 : nil },
         attachment: (object[Key.attachment] as? String).flatMap(Attachment.init(rawValue:)),
         feeds: strings(object[Key.feeds])?.compactMap(Feed.init(rawValue:)))
  }

  private static func tvSettings(_ object: [String: Any]) -> TVSettings {
    TVSettings(pointerSensitivity: number(object[Key.pointerSensitivity]),
               invertX: boolean(object[Key.invertX]), invertY: boolean(object[Key.invertY]),
               recenter: boolean(object[Key.recenter]), game: object[Key.game] as? String)
  }

  // JSON numbers and booleans both arrive as NSNumber, which bridges to either: tell them apart
  // by type, so `"sideways": 3` is not read as a boolean and `"player": true` is not player 1.

  private static func isBoolean(_ value: Any?) -> Bool {
    guard let number = value as? NSNumber else { return false }
    return CFGetTypeID(number) == CFBooleanGetTypeID()
  }

  private static func boolean(_ value: Any?) -> Bool? {
    isBoolean(value) ? (value as? NSNumber)?.boolValue : nil
  }

  private static func number(_ value: Any?) -> Double? {
    guard !isBoolean(value), let number = (value as? NSNumber)?.doubleValue, number.isFinite else { return nil }
    return number
  }

  private static func integer(_ value: Any?) -> Int? {
    guard let number = number(value), number == number.rounded(), abs(number) < 1e9 else { return nil }
    return Int(number)
  }

  /// The strings of an array; entries of another type are left out.
  private static func strings(_ value: Any?) -> [String]? {
    (value as? [Any])?.compactMap { $0 as? String }
  }
}

/// Cuts a byte stream into the link's lines.
struct PhoneLinkFramer {
  /// A line longer than this is not a link message: the stream is refused.
  static let maximumLineBytes = 16 * 1024
  private static let newline = UInt8(ascii: "\n")

  private var buffer = Data()

  /// The lines `data` completes, without their newlines. `nil` once a line has outgrown
  /// `maximumLineBytes`; the caller closes the connection.
  mutating func append(_ data: Data) -> [Data]? {
    buffer.append(data)
    var lines: [Data] = []
    while let end = buffer.firstIndex(of: Self.newline) {
      let line = Data(buffer[buffer.startIndex ..< end])
      buffer = Data(buffer[buffer.index(after: end)...])
      if !line.isEmpty { lines.append(line) }
    }
    guard buffer.count <= Self.maximumLineBytes, !lines.contains(where: { $0.count > Self.maximumLineBytes })
    else { return nil }
    return lines
  }
}

/// How many lines a peer may send in a stretch of time. The link's own traffic is a few lines when
/// something changes; a peer far past that is broken or hostile, and its connection is closed.
struct PhoneLinkRateLimiter {
  /// Lines per window: far above anything the remote screen or the TV sends, a slider included.
  static let defaultLimit = 120
  static let defaultWindow: TimeInterval = 1

  let limit: Int
  let window: TimeInterval
  private var windowStart: TimeInterval?
  private var count = 0

  init(limit: Int = PhoneLinkRateLimiter.defaultLimit, window: TimeInterval = PhoneLinkRateLimiter.defaultWindow) {
    self.limit = limit
    self.window = window
  }

  /// Counts one line at `now` (any steadily rising clock, in seconds). False once the window's
  /// share is used up.
  mutating func allow(at now: TimeInterval) -> Bool {
    if let start = windowStart, now - start < window, now >= start {
      count += 1
    } else {
      windowStart = now
      count = 1
    }
    return count <= limit
  }
}
