import PVLibrarySnapshot

// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later
import UIKit

private let fileLog = ICubeLog.logger("CoverMirror")

/// Writes 1280 px JPEG mirrors of cover art into the App Group so extensions can read
/// them. tvOS `.poster` @2x is 808×1216; anything smaller renders blank tiles.
struct CoverMirror {
  static let maxEdge: CGFloat = 1280
  static let jpegQuality: CGFloat = 0.85
  private static let unavailableLogged: Void = {
    fileLog.debug("[Snapshot] App Group container unavailable; cover mirroring skipped")
  }()

  private let directory: URL?

  init(directory: URL? = ICubeSnapshot.appGroup.mediaDirectory) {
    self.directory = directory
    guard let directory else {
      _ = Self.unavailableLogged
      return
    }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  func mirror(gameID: String, image: UIImage) {
    guard let directory else { return }
    let url = directory.appendingPathComponent(LibrarySnapshotAppGroup.coverFilename(gameID: gameID))
    guard !FileManager.default.fileExists(atPath: url.path), let data = Self.jpegData(image) else { return }
    try? data.write(to: url, options: .atomic)
  }

  static func jpegData(_ image: UIImage) -> Data? {
    let size = image.size
    let scale = min(1, maxEdge / max(size.width * image.scale, size.height * image.scale))
    let target = CGSize(width: (size.width * image.scale * scale).rounded(),
                        height: (size.height * image.scale * scale).rounded())
    guard target.width > 0, target.height > 0 else { return nil }
    let format = UIGraphicsImageRendererFormat.preferred()
    format.scale = 1
    format.opaque = true
    let rendered = UIGraphicsImageRenderer(size: target, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: target))
    }
    return rendered.jpegData(compressionQuality: jpegQuality)
  }
}
