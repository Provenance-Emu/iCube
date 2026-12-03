import Foundation
import PVHashing

public struct DiscHeader: Equatable, Sendable {
  public let gameID: String
  public let makerCode: String
  public let discNumber: Int
  public let revision: Int
  public let title: String
  public let platform: LibraryPlatform

  /// 4th character of the game id: E=USA, P=Europe, J=Japan, K=Korea, ...
  public var regionCode: Character? {
    guard gameID.count >= 4 else { return nil }
    return gameID[gameID.index(gameID.startIndex, offsetBy: 3)]
  }
}

public typealias SnapshotDiscContainer = NintendoDiscContainer

/// Adapts the shared disc metadata to iCube's snapshot platform.
public enum DiscHeaderReader {
  public static func container(of data: Data) -> SnapshotDiscContainer {
    NintendoDiscHeaderReader.container(of: data)
  }

  public static func read(url: URL) -> DiscHeader? {
    NintendoDiscHeaderReader.read(url: url).map(metadata)
  }

  static func parseDiscHeader(_ data: Data) -> DiscHeader? {
    NintendoDiscHeaderReader.parseDiscHeader(data).map(metadata)
  }

  private static func metadata(_ header: NintendoDiscHeader) -> DiscHeader {
    let platform: LibraryPlatform = switch header.platform {
    case .gamecube: .gamecube
    case .wii: .wii
    }
    return DiscHeader(gameID: header.gameID, makerCode: header.makerCode, discNumber: header.discNumber,
                      revision: header.revision, title: header.title, platform: platform)
  }
}
