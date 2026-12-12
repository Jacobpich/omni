import Foundation

// MARK: - Shapes the server answers with (all optional where the server may leave a field out)

struct Hello: Decodable { let app: String?; let name: String?; let login: Bool?; let edition: String? }

struct AdminStatus: Decodable {
    struct Tailscale: Decodable { let ip: String?; let dns: String? }
    struct Push: Decodable { let ready: Bool?; let devices: Int?; let error: String?; let keyId: String?; let teamId: String? }
    struct Claude: Decodable { let path: String?; let loggedIn: Bool?; let method: String?; let error: String? }
    let name: String?
    let edition: String?
    let port: Int?
    let tailscale: Tailscale?
    let hasPassword: Bool?
    let url: String?
    let dnsUrl: String?
    let devices: [Device]?
    let push: Push?
    let claude: Claude?
    let providers: [String]?
    let localModels: [Assistant]?
    let tools: [Tool]?
    let address: String?
    let terminal: TerminalSetting?
}

/// "Allow Terminal, Files and Browser from paired devices", and how many terminals are open right now.
struct TerminalSetting: Decodable { let on: Bool; let open: Int? }

/// An AI tool as the server sees it (found where the server will actually run it from).
struct Tool: Decodable, Identifiable {
    let id: String
    let name: String
    let found: Bool
    let path: String?
    let ready: Bool
    let note: String?
}

struct Device: Decodable, Identifiable {
    let id: String
    let name: String?
    let how: String?
    let createdAt: Double?
    let lastSeen: Double?
}

struct Assistant: Decodable, Identifiable {
    let id: String
    let name: String?
    let kind: String?
    let base: String?
    let model: String?
    let hasKey: Bool?
    let status: String?
    let error: String?
}

struct PairCode: Decodable { let code: String; let expiresAt: Double; let url: String?; let link: String }

/// One Claude Code sign-in on this Mac: its folder (CLAUDE_CONFIG_DIR) and, if it has one, its Claude app's folder.
struct ClaudeAccount: Codable, Equatable {
    var name: String
    var short: String?
    var dir: String
    var appDir: String?
}

/// A Claude Code folder the server found on this Mac, with a name to start from.
struct FoundClaude: Decodable, Hashable {
    let dir: String
    let appDir: String?
    let name: String?
    let short: String?
}

/// "Separate Claude accounts" as saved in config.json; the server goes by it from its next start.
struct ClaudeAccountsSetting: Decodable {
    let on: Bool
    let accounts: [ClaudeAccount]
    let found: [FoundClaude]?
}

struct APIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Talks to the Omni server on this Mac with its main key (read from config.json, never shown).
struct AdminAPI {
    let port: Int

    private var base: URL { URL(string: "http://127.0.0.1:\(port)")! }

    static func mainKey() -> String? {
        guard let data = try? Data(contentsOf: Paths.configFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["token"] as? String
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.connectionProxyDictionary = [:]
        return URLSession(configuration: c)
    }()

    private func request(_ path: String, method: String = "GET", body: [String: Any]? = nil, admin: Bool = true, timeout: TimeInterval = 30) async throws -> Data {
        var r = URLRequest(url: base.appendingPathComponent(path))
        r.httpMethod = method
        r.timeoutInterval = timeout
        if admin {
            guard let key = Self.mainKey() else { throw APIError(message: "The server hasn't finished starting yet.") }
            r.setValue(key, forHTTPHeaderField: "x-token")
        }
        if let body {
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "content-type")
        }
        let (data, resp) = try await Self.session.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw APIError(message: (obj?["message"] as? String) ?? (obj?["error"] as? String) ?? "The server answered \(code).")
        }
        return data
    }

    private func decode<T: Decodable>(_ t: T.Type, _ data: Data) throws -> T { try JSONDecoder().decode(T.self, from: data) }

    func hello() async throws -> Hello { try decode(Hello.self, try await request("api/hello", admin: false, timeout: 3)) }
    func status() async throws -> AdminStatus { try decode(AdminStatus.self, try await request("api/admin/status")) }
    func setPassword(_ pw: String) async throws { _ = try await request("api/admin/password", method: "POST", body: ["password": pw]) }
    func setName(_ name: String) async throws { _ = try await request("api/admin/name", method: "POST", body: ["name": name]) }
    func pairCode() async throws -> PairCode { try decode(PairCode.self, try await request("api/admin/pair-code", method: "POST")) }
    func revoke(_ id: String) async throws { _ = try await request("api/admin/devices/\(id)/revoke", method: "POST") }
    /// Turning it off also closes every open terminal.
    func setTerminal(on: Bool) async throws -> TerminalSetting {
        try decode(TerminalSetting.self, try await request("api/admin/terminal", method: "POST", body: ["on": on]))
    }

    /// Returns the server's error text when Apple or the server refuses the key.
    func pushKey(pem: String, keyId: String, teamId: String) async throws {
        _ = try await request("api/admin/push-key", method: "POST", body: ["pem": pem, "keyId": keyId, "teamId": teamId], timeout: 45)
    }

    func addAssistant(name: String, base: String, model: String, key: String) async throws {
        var b: [String: Any] = ["name": name, "kind": "chat", "base": base, "url": base, "model": model]
        if !key.isEmpty { b["key"] = key }
        _ = try await request("api/assistants", method: "POST", body: b)
    }

    func removeAssistant(_ id: String) async throws { _ = try await request("api/assistants/\(id)/delete", method: "POST") }

    func claudeAccounts() async throws -> ClaudeAccountsSetting {
        try decode(ClaudeAccountsSetting.self, try await request("api/admin/claude-accounts"))
    }

    /// Saves the setting; the server checks it and answers with what it saved.
    func setClaudeAccounts(on: Bool, accounts: [ClaudeAccount]) async throws -> ClaudeAccountsSetting {
        let list: [[String: Any]] = accounts.map { a in
            var d: [String: Any] = ["name": a.name, "dir": a.dir]
            if let s = a.short, !s.isEmpty { d["short"] = s }
            if let s = a.appDir, !s.isEmpty { d["appDir"] = s }
            return d
        }
        return try decode(ClaudeAccountsSetting.self, try await request("api/admin/claude-accounts", method: "POST", body: ["on": on, "accounts": list]))
    }
}
