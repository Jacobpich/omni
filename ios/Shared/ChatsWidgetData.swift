import Foundation
import Security

/// Shared between the app and its widget: the Mac's address and access key live in a Keychain group both can read.
enum SharedKeychain {
    /// "<TEAM>.<bundle>.shared", filled in at build time from Config/Omni.xcconfig (see Info.plist OmniKeychainGroup).
    static let group = Bundle.main.object(forInfoDictionaryKey: "OmniKeychainGroup") as? String ?? ""
    static let service = "app.clauderemote.key"

    static func get(_ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecAttrAccessGroup as String: group,
                                kSecReturnData as String: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
}

/// One chat in the widget: what's needed to draw a row.
struct WidgetChat: Codable, Hashable, Identifiable {
    enum Kind: Int, Codable { case needsYou = 0, running = 1, active = 2 }
    var id: String
    var title: String
    var app: String          // "claude", "codex", "forge"
    var kind: Kind
    var detail: String       // the line under the title
    var last: Date?
}

/// What the widget shows: chats that need you, running chats, then the rest, each group newest first.
struct WidgetSnapshot: Codable, Hashable {
    var chats: [WidgetChat]
    var fetched: Date
    var error: String?

    var needs: Int { chats.filter { $0.kind == .needsYou }.count }
    var running: Int { chats.filter { $0.kind == .running }.count }
    var active: Int { chats.filter { $0.kind == .active }.count }

    static let sample = WidgetSnapshot(chats: [
        WidgetChat(id: "1", title: "ScoreBoard data audit", app: "forge", kind: .running, detail: "Running in Forge · 12m", last: Date()),
        WidgetChat(id: "2", title: "Claude remote access controller", app: "claude", kind: .running, detail: "Running from this phone", last: Date().addingTimeInterval(-60)),
        WidgetChat(id: "3", title: "Chat Status", app: "claude", kind: .active, detail: "ScoreBoard Qwen accuracy run; records fix confirmed", last: Date().addingTimeInterval(-300)),
        WidgetChat(id: "4", title: "Stockdesk", app: "claude", kind: .active, detail: "Studio covered: memory guard + auto-recovery", last: Date().addingTimeInterval(-7200)),
        WidgetChat(id: "5", title: "Truckstart", app: "claude", kind: .active, detail: "Paused; ready to resume", last: Date().addingTimeInterval(-80000)),
    ], fetched: Date(), error: nil)
}

// MARK: - Loading from the Mac

private struct RawLive: Decodable { var owner: String?; var status: String?; var detail: String?; var since: Double? }
private struct RawChat: Decodable {
    var id: String
    var title: String?
    var cwd: String?
    var lastActivity: Double?
    var archived: Bool?
    var provider: String?
    var project: String?
    var preview: String?
    var live: RawLive?
}
private struct RawResponse: Decodable { var sessions: [RawChat] }

enum WidgetLoader {
    /// Fetches the chat list from the Mac. On failure, returns the last good list marked with the error.
    static func load(base: String? = nil, token: String? = nil) async -> WidgetSnapshot {
        let cached = cache()
        guard let base = base ?? SharedKeychain.get("baseURL"), let token = token ?? SharedKeychain.get("token"),
              let url = URL(string: base + "/api/sessions") else {
            return WidgetSnapshot(chats: cached?.chats ?? [], fetched: cached?.fetched ?? Date(), error: "Open Omni once to connect")
        }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue(token, forHTTPHeaderField: "x-token")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let raw = try JSONDecoder().decode(RawResponse.self, from: data)
            let snap = WidgetSnapshot(chats: rows(raw.sessions), fetched: Date(), error: nil)
            save(snap)
            return snap
        } catch {
            return WidgetSnapshot(chats: cached?.chats ?? [], fetched: cached?.fetched ?? Date(), error: "Can't reach your Mac")
        }
    }

    private static func rows(_ list: [RawChat]) -> [WidgetChat] {
        var out: [WidgetChat] = []
        for c in list where c.archived != true {
            let live = c.live ?? RawLive()
            var app = c.provider ?? (c.id.hasPrefix("codex:") ? "codex" : c.id.hasPrefix("forge:") ? "forge" : "claude")
            if app.hasPrefix("claude-") { app = "claude" }   // every Claude account shows Claude's icon
            let kind: WidgetChat.Kind
            var detail: String
            switch live.status {
            case "needs_you":
                kind = .needsYou
                detail = waitingWords(live.detail) + " " + whereWords(live.owner)
            case "running", "starting":
                kind = .running
                detail = "Running " + whereWords(live.owner)
                if let d = since(live.since) { detail += " · \(d)" }
            default:
                kind = .active   // just a chat: shown under "Chats", newest first
                detail = c.preview ?? c.project ?? ""
            }
            let title = (c.title?.isEmpty == false ? c.title! : "Untitled")
            out.append(WidgetChat(id: c.id, title: title, app: app, kind: kind, detail: detail,
                                  last: c.lastActivity.map { Date(timeIntervalSince1970: $0 / 1000) }))
        }
        // Needs you, then running, then every other chat; newest first within each.
        return Array(out.sorted { a, b in
            a.kind != b.kind ? a.kind.rawValue < b.kind.rawValue : (a.last ?? .distantPast) > (b.last ?? .distantPast)
        }.prefix(30))
    }

    private static func waitingWords(_ d: String?) -> String {
        switch (d ?? "").lowercased() {
        case "", "dialog open": return "Waiting for your OK"
        case "input needed": return "Has a question for you"
        default: return (d ?? "").prefix(1).uppercased() + (d ?? "").dropFirst()
        }
    }

    private static func whereWords(_ owner: String?) -> String {
        switch owner {
        case "remote": "from your phone"
        case "desktop": "in the Mac app"
        case "cli": "in a terminal"
        case "codex-app": "in the Codex app"
        case "forge-app": "in Forge"
        case "shared": "on the Mac"
        default: "on the Mac"
        }
    }

    private static func since(_ ms: Double?) -> String? {
        guard let ms, ms > 0 else { return nil }
        let s = Date().timeIntervalSince1970 - ms / 1000
        if s < 60 { return nil }
        if s < 3600 { return "\(Int(s / 60))m" }
        if s < 86400 { return "\(Int(s / 3600))h" }
        return "\(Int(s / 86400))d"
    }

    // The last good list, so the widget still shows something when the Mac can't be reached.
    private static let cacheKey = "widgetSnapshot"
    /// The last list fetched, for drawing right away (resizing, the gallery) without waiting on the Mac.
    static func cached() -> WidgetSnapshot? { cache() }
    private static func cache() -> WidgetSnapshot? {
        UserDefaults.standard.data(forKey: cacheKey).flatMap { try? JSONDecoder().decode(WidgetSnapshot.self, from: $0) }
    }
    private static func save(_ s: WidgetSnapshot) {
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: cacheKey) }
    }
}

/// Opens a chat in the app: clauderemote://open?id=<chat id>.
func chatLink(_ id: String) -> URL {
    var c = URLComponents()
    c.scheme = "clauderemote"
    c.host = "open"
    c.queryItems = [URLQueryItem(name: "id", value: id)]
    return c.url!
}
