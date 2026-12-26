// Compatibility copy of EmulatorContentClient/ContentServerHTTPS.swift.
// Remove when the app pins an SDK containing the resolver.
import Foundation

/// Resolve once per connection. Keep the original origin as the key for saved
/// credentials, downloads and history. Never retry an authenticated request.
actor ContentServerHTTPS {
    private var resolutions: [URL: Task<URL, Never>] = [:]

    init() {}

    func endpoint(for origin: URL) async -> URL {
        if let resolution = resolutions[origin] { return await resolution.value }
        let task = Task { await Self.preferred(origin) }
        resolutions[origin] = task
        return await task.value
    }

    private struct Capabilities: Decodable {
        struct Version: Decodable { let major: Int }
        struct Listener: Decodable { let port: Int; let fingerprint: String }
        let `protocol`: Version
        let serverId: UUID?
        let secureAccess: Listener?
    }

    /// Pass Bonjour fields only for a newly discovered server, never for a
    /// saved address. A TXT host must never redirect an existing credential.
    static func preferred(_ origin: URL, id: UUID? = nil, https: String? = nil,
                                 httpsHost: String? = nil) async -> URL {
        await resolve(origin, id: id, https: https, httpsHost: httpsHost) { try await probe($0) }
    }

    static func resolve(_ origin: URL, id: UUID? = nil, https: String? = nil,
                        httpsHost: String? = nil, fetch: @Sendable (URL) async throws -> Data) async -> URL {
        guard var parts = URLComponents(url: origin, resolvingAgainstBaseURL: false),
              parts.scheme == "http", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { return origin }

        func capabilities(_ url: URL) async -> Capabilities? {
            guard !Task.isCancelled, let data = try? await fetch(url),
                  let result = try? JSONDecoder().decode(Capabilities.self, from: data),
                  result.protocol.major == 1 else { return nil }
            return result
        }

        var baseline: Capabilities?
        let port: Int
        if id != nil, let https, !https.isEmpty, https.utf8.count <= 5,
           https.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(https),
           (1...65535).contains(number) {
            port = number
        } else {
            guard id == nil, let plain = await capabilities(origin),
                  let listener = plain.secureAccess, (1...65535).contains(listener.port) else { return origin }
            baseline = plain
            port = listener.port
        }

        parts.scheme = "https"
        parts.port = port == 443 ? nil : port
        var names = [host]
        if id != nil, let hint = httpsHost, hint.lowercased() != host.lowercased(),
           !hint.isEmpty, hint.utf8.count <= 253,
           hint.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
               (97...122).contains($0) || [45, 46, 58].contains($0) }) {
            names.append(hint.contains(":") ? "[\(hint)]" : hint)
        }
        for name in names {
            parts.host = name
            guard let candidate = parts.url, candidate.host != nil,
                  let secure = await capabilities(candidate) else { continue }
            if let expected = id ?? baseline?.serverId {
                if secure.serverId == expected { return candidate }
                if secure.serverId != nil || baseline?.serverId != nil { continue }
            }
            // Older servers lack serverId. Only accept the original hostname,
            // with matching listener details over independently trusted TLS.
            guard name == host, let listener = secure.secureAccess, listener.port == port,
                  !listener.fingerprint.isEmpty else { continue }
            if baseline == nil { baseline = await capabilities(origin) }
            if let plain = baseline, plain.serverId == nil, secure.serverId == nil,
               plain.secureAccess?.port == port, plain.secureAccess?.fingerprint == listener.fingerprint {
                return candidate
            }
        }
        return origin
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func probe(_ origin: URL) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 4
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let url = origin.appending(path: "api/v1/capabilities")
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url
        else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 65536 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }
}
