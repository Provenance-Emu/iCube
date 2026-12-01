// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import ContinuityKit
import ImageIO
import SwiftUI

/// A host can share titles and artwork with the LAN without granting file access.
struct ICubeReadOnlyLibraryView: View {
  let peer: ContinuityV2Bonjour.Peer
  @State private var artworkClient: ContinuityV2AnonymousCatalogueClient?
  @State private var entries: [ContinuityV2CatalogueEntry] = []
  @State private var cursor: String?
  @State private var request = UUID()
  @State private var loading = true
  @State private var failure: String?
  @State private var currentVersion: String?
  @State private var seenCursors: Set<String> = []

  var body: some View {
    List {
      ForEach(entries, id: \.key) { entry in
        HStack {
          if entry.hasArtwork, let artworkClient {
            ICubeCatalogueArtwork(client: artworkClient, key: entry.key)
              .id(currentVersion)
          }
          Text(entry.identity.title)
        }
      }
      if loading {
        ProgressView()
      } else if let failure {
        Text(failure)
        Button(L("Retry")) { request = UUID() }
      } else if cursor != nil {
        Button(L("Load More")) { request = UUID() }
      } else if entries.isEmpty {
        Text(L("No compatible games found."))
      }
    }
    .navigationTitle(peer.name)
    .task(id: request) { await load() }
  }

  @MainActor private func load() async {
    loading = true
    failure = nil
    defer { if !Task.isCancelled { loading = false } }
    let record = peer.advertisement
    guard let key = record.publicKey else { failure = URLError(.userAuthenticationRequired).localizedDescription
      return
    }
    let host = ContinuityV2AuthPeer(pid: record.peerID, app: record.app.rawValue, name: peer.name, publicKey: key)
    for origin in record.origins {
      do {
        try Task.checkCancellation()
        let connection = try ContinuityV2PeerConnection(origin: origin, peer: host)
        let client = ContinuityV2AnonymousCatalogueClient(connection: connection, peer: host)
        let page = try await client.page(systems: ["com.provenance.gamecube", "com.provenance.wii"], after: cursor)
        try Task.checkCancellation()
        guard currentVersion == nil || currentVersion == page.catalogVersion else { throw ContinuityV2AnonymousCatalogueClient.Failure.catalogueChanged }
        if let next = page.nextCursor, !seenCursors.insert(next).inserted { throw URLError(.badServerResponse) }
        var seen = Set(entries.map(\.key))
        entries.append(contentsOf: page.entries.filter { seen.insert($0.key).inserted })
        artworkClient = client
        currentVersion = page.catalogVersion
        cursor = page.nextCursor
        failure = nil
        return
      } catch ContinuityV2AnonymousCatalogueClient.Failure.catalogueChanged {
        guard !Task.isCancelled else { return }
        entries.removeAll()
        seenCursors.removeAll()
        cursor = nil
        currentVersion = nil
        failure = L("The library changed. Reload to see its current games.")
        return
      } catch {
        guard !Task.isCancelled else { return }
        failure = error.localizedDescription
      }
    }
    if failure == nil { failure = URLError(.cannotConnectToHost).localizedDescription }
  }
}

private struct ICubeCatalogueArtwork: View {
  let client: ContinuityV2AnonymousCatalogueClient
  let key: String
  @State private var image: CGImage?

  var body: some View {
    Group {
      if let image {
        Image(decorative: image, scale: 1)
          .resizable()
          .aspectRatio(contentMode: .fit)
      } else {
        Color.clear
      }
    }
    .frame(width: 44, height: 60)
    .accessibilityHidden(true)
    .task(id: key) {
      image = nil
      guard case let .image(data, _) = try? await client.artwork(key: key), !Task.isCancelled else { return }
      let thumbnail = await Task.detached(priority: .utility) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil as CGImage? }
        let options: [CFString: Any] = [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: 192
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
      }.value
      guard !Task.isCancelled else { return }
      image = thumbnail
    }
  }
}
