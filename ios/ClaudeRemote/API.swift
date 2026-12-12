import Foundation
import Security

struct APIError: LocalizedError {
    var status: Int
    var code: String?
    var message: String
    var errorDescription: String? { message }
}

/// Talks to the Claude Remote server running on the Mac.
final class API: @unchecked Sendable {
    let base: URL
    let token: String
    private let session: URLSession
    private let streamSession: URLSession

    init(base: URL, token: String) {
        self.base = base
        self.token = token
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 30
        c.waitsForConnectivity = false
        session = URLSession(configuration: c)
        let s = URLSessionConfiguration.default
        s.timeoutIntervalForRequest = 90       // server pings every 20s
        s.timeoutIntervalForResource = 24 * 3600
        streamSession = URLSession(configuration: s)
    }

    private func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) -> URLRequest {
        var r = URLRequest(url: URL(string: path, relativeTo: base)!)
        r.httpMethod = method
        r.setValue(token, forHTTPHeaderField: "x-token")
        // Lets the Mac's app hub know exactly which Omni build is on this phone.
        let info = Bundle.main.infoDictionary
        r.setValue(Bundle.main.bundleIdentifier, forHTTPHeaderField: "x-client-bundle")
        r.setValue(info?["CFBundleVersion"] as? String, forHTTPHeaderField: "x-client-build")
        r.setValue(info?["CFBundleShortVersionString"] as? String, forHTTPHeaderField: "x-client-version")
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "content-type")
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return r
    }

    func get<T: Decodable>(_ path: String, as: T.Type = T.self) async throws -> T {
        try await run(request(path))
    }

    func post<T: Decodable>(_ path: String, _ body: [String: Any] = [:], as: T.Type = T.self) async throws -> T {
        try await run(request(path, method: "POST", body: body))
    }

    /// A file as it is (a picture or PDF from the Files tab).
    func data(_ path: String) async throws -> Data {
        let (data, resp) = try await session.data(for: request(path))
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw APIError(status: status, code: nil, message: obj?["error"] as? String ?? "Couldn't open it (\(status)).")
        }
        return data
    }

    /// A value for the query part of an address.
    static func escape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~/")) ?? ""
    }

    /// Sends a file (a video) to the Mac as-is; returns where the Mac saved it.
    func upload(_ file: URL, ext: String) async throws -> String {
        var r = request("/api/upload?ext=\(ext)", method: "POST")
        r.setValue("application/octet-stream", forHTTPHeaderField: "content-type")
        r.timeoutInterval = 600
        let (data, resp) = try await session.upload(for: r, fromFile: file)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200, let path = obj?["path"] as? String else {
            throw APIError(status: status, code: nil, message: obj?["error"] as? String ?? "The Mac didn't take the file (\(status)).")
        }
        return path
    }

    private func run<T: Decodable>(_ req: URLRequest) async throws -> T {
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let code = obj?["error"] as? String
            let msg = (obj?["message"] as? String) ?? code ?? HTTPURLResponse.localizedString(forStatusCode: status)
            throw APIError(status: status, code: code, message: status == 401 ? "The access key wasn't accepted." : msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// POSTs and reads a reply streamed as one JSON object per line.
    func streamLines(_ path: String, _ body: [String: Any]) -> AsyncThrowingStream<[String: Any], Error> {
        let req = request(path, method: "POST", body: body)
        let s = streamSession
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, resp) = try await s.bytes(for: req)
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        var raw = Data()
                        for try await b in bytes { raw.append(b) }
                        let obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
                        throw APIError(status: status, code: obj?["error"] as? String, message: (obj?["message"] as? String) ?? "Failed (\(status))")
                    }
                    for try await line in bytes.lines {
                        if let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] { continuation.yield(o) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Server-sent events. Yields (event name, JSON data).
    /// `agent`: also follow that sub-agent's own transcript (its events carry the stream id the Mac gave it).
    func events(session sessionId: String?, agent: String? = nil) -> AsyncThrowingStream<(String, Data), Error> {
        var path = "/api/events"
        if let sessionId { path += "?session=\(sessionId)" }
        if let agent, sessionId != nil { path += "&agent=\(agent)" }
        var req = request(path)
        req.setValue("text/event-stream", forHTTPHeaderField: "accept")
        let s = streamSession
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, resp) = try await s.bytes(for: req)
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else { throw APIError(status: status, code: nil, message: "Events failed (\(status))") }
                    continuation.yield(("open", Data("{}".utf8)))
                    var event = "message"
                    // `lines` skips blank lines, so each event is dispatched when its data line arrives.
                    for try await line in bytes.lines {
                        if line.hasPrefix("event:") {
                            event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                        } else if line.hasPrefix("data:") {
                            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                            continuation.yield((event, Data(payload.utf8)))
                            event = "message"
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - Keychain (access key)

enum Keychain {
    private static let service = "app.clauderemote.key"
    /// On a Mac the app has no keychain group entitlement, so it uses the login keychain instead.
    private static func base(_ account: String) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        #if targetEnvironment(macCatalyst)
        q[kSecUseDataProtectionKeychain as String] = false
        #endif
        return q
    }

    static func get(_ account: String) -> String? {
        var q = base(account)
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else {
            #if targetEnvironment(macCatalyst)
            return try? String(contentsOf: fallbackFile(account), encoding: .utf8)
            #else
            return nil
            #endif
        }
        return String(data: d, encoding: .utf8)
    }

    #if targetEnvironment(macCatalyst)
    /// If the Mac's keychain won't take the key, it's kept in a file only this user can read.
    private static func fallbackFile(_ account: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Omni", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("key-" + account.replacingOccurrences(of: "/", with: "_"))
    }
    #endif

    static func set(_ account: String, _ value: String?) {
        let q = base(account)
        SecItemDelete(q as CFDictionary)
        #if targetEnvironment(macCatalyst)
        if value == nil { try? FileManager.default.removeItem(at: fallbackFile(account)) }
        #endif
        guard let value else { return }
        var add = q
        add[kSecValueData as String] = Data(value.utf8)
        #if targetEnvironment(macCatalyst)
        try? FileManager.default.removeItem(at: fallbackFile(account))
        if SecItemAdd(add as CFDictionary, nil) != errSecSuccess {
            let f = fallbackFile(account)
            FileManager.default.createFile(atPath: f.path, contents: Data(value.utf8), attributes: [.posixPermissions: 0o600])
        }
        #else
        add[kSecAttrAccessGroup as String] = SharedKeychain.group   // the widget reads it from here
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
        #endif
    }
}
