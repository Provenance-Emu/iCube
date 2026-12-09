// Copyright 2026 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later
//
// PGO capture over the debug API, for a core built with DOL_PGO=generate. Lets a script or an agent
// run named captures and pull the .profraw files over HTTP instead of copying the app container.
// Every route answers 409 on a core that is not instrumented.
//
// Routes:
//   GET  /api/debug/pgo               -> {available, capture, directory, files:[{name,bytes,modified}]}
//   POST /api/debug/pgo/capture       body {"name":N, "reset":Bool=true} -> later flushes write
//                                     <name>-%m.profraw; reset zeroes the counters first
//   POST /api/debug/pgo/flush         -> write the counters to the capture's file, then zero them
//   POST /api/debug/pgo/reset         -> zero the counters without writing
//   POST /api/debug/pgo/clear         -> delete every .profraw in the directory
//   GET  /api/debug/pgo/file?name=F   -> the file's bytes (application/octet-stream)
//
// A flush also publishes a "pgo.flushed" event on /ws/events.

import Foundation

enum DebugPGORoutes {
  /// The capture a launch starts in. Matches the path DolphinCoreService sets at launch.
  static let defaultCapture = "icube"
  private static let fileExtension = "profraw"
  private static let notInstrumented = "core is not instrumented (build it with DOL_PGO=generate)"

  /// Current capture name. Server queue only.
  private nonisolated(unsafe) static var capture = defaultCapture

  private static var directory: URL {
    URL(fileURLWithPath: UserFolderUtil.getSoftwareFolder(), isDirectory: true)
      .appendingPathComponent("pgo", isDirectory: true)
  }

  /// A capture or file name: one path component of letters, digits, dot, dash and underscore.
  static func isValidName(_ name: String) -> Bool {
    guard (1 ... 64).contains(name.count), !name.hasPrefix(".") else { return false }
    return name.unicodeScalars.allSatisfy {
      CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" || $0 == "_"
    } && name.allSatisfy(\.isASCII)
  }

  private static func files() -> [[String: Any]] {
    let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
    let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
    return urls.filter { $0.pathExtension == fileExtension }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
      .map { url in
        let values = try? url.resourceValues(forKeys: Set(keys))
        return ["name": url.lastPathComponent, "bytes": values?.fileSize ?? 0,
                "modified": values?.contentModificationDate?.timeIntervalSince1970 ?? 0]
      }
  }

  private static func status() -> [String: Any] {
    ["available": ICubePGOAvailable() != 0, "capture": capture,
     "directory": directory.path, "files": files()]
  }

  private static func unavailable() -> [String: Any]? {
    ICubePGOAvailable() != 0 ? nil : ["ok": false, "status": 409, "error": notInstrumented]
  }

  static func register(on server: NativeWebServer) {
    server.addCustomHandler(forMethod: "GET", path: "/api/debug/pgo") { _, _, _, _ in
      ["ok": true, "data": status()]
    }

    server.addCustomHandler(forMethod: "POST", path: "/api/debug/pgo/capture") { _, _, _, body in
      if let error = unavailable() { return error }
      guard let body, !body.isEmpty,
            let dict = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
            let name = dict["name"] as? String, isValidName(name) else {
        return ["ok": false, "status": 400,
                "error": "body must contain 'name': 1-64 letters, digits, '.', '-' or '_'"]
      }
      do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      } catch {
        return ["ok": false, "status": 500, "error": "cannot create \(directory.path): \(error.localizedDescription)"]
      }
      // %m: flushes from later launches of the same build merge into the one file.
      ICubePGOSetPath(directory.appendingPathComponent("\(name)-%m.\(fileExtension)").path)
      capture = name
      if (dict["reset"] as? Bool) ?? true { ICubePGOReset() }
      return ["ok": true, "data": status()]
    }

    server.addCustomHandler(forMethod: "POST", path: "/api/debug/pgo/flush") { _, _, _, _ in
      if let error = unavailable() { return error }
      let result = ICubePGOFlush()
      guard result == 0 else {
        return ["ok": false, "status": 500, "error": "profile write failed (\(result))"]
      }
      let data = status()
      DebugEventBus.shared.publish("pgo.flushed", ["capture": capture, "files": data["files"] ?? []])
      return ["ok": true, "data": data]
    }

    server.addCustomHandler(forMethod: "POST", path: "/api/debug/pgo/reset") { _, _, _, _ in
      if let error = unavailable() { return error }
      ICubePGOReset()
      return ["ok": true, "data": status()]
    }

    server.addCustomHandler(forMethod: "POST", path: "/api/debug/pgo/clear") { _, _, _, _ in
      let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
      var removed: [String] = []
      for url in urls where url.pathExtension == fileExtension {
        if (try? FileManager.default.removeItem(at: url)) != nil { removed.append(url.lastPathComponent) }
      }
      var data = status()
      data["removed"] = removed.sorted()
      return ["ok": true, "data": data]
    }

    server.addRawHandler(forMethod: "GET", path: "/api/debug/pgo/file") { request, _ in
      guard let name = request.queryParameters["name"], isValidName(name),
            name.hasSuffix(".\(fileExtension)") else {
        return .error("query must contain 'name': a .\(fileExtension) file from GET /api/debug/pgo", status: 400)
      }
      guard let data = try? Data(contentsOf: directory.appendingPathComponent(name), options: .mappedIfSafe) else {
        return .error("no such profile '\(name)'", status: 404)
      }
      return NativeWebServer.RawResponse(status: 200, contentType: "application/octet-stream", body: data)
    }
  }
}
