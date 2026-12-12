import Foundation
import Observation

// MARK: - Loose JSON (tool inputs can be anything)

enum JSONValue: Codable, Hashable {
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    subscript(key: String) -> JSONValue? { if case .object(let o) = self { return o[key] }; return nil }
    var string: String? { if case .string(let s) = self { return s }; return nil }
    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    var object: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
    var number: Double? { if case .number(let n) = self { return n }; return nil }
}

// MARK: - Chats

struct LiveState: Codable, Hashable {
    var owner: String?
    var status: String?
    var pid: Int?
    var detail: String?    // Claude: what it's waiting for ("dialog open", "input needed"…)
    var since: Double?     // when the status last changed (ms)
    var background: BackgroundWork?   // status "background": the main agent is done, these still run
    var compacting: Bool?  // squeezing the earlier conversation into a summary (status stays "running")
}

struct ChatSummary: Codable, Identifiable, Hashable {
    let id: String
    var title: String?
    var cwd: String?
    var lastActivity: Double?    // its last message, tool or agent step (ms), not when its files were last touched
    var familyActivity: Double?  // the newest lastActivity of it and the chats it started (what the list goes by)
    var archived: Bool?
    var source: String?
    var model: String?
    var chosenModel: String?  // the model picked for this chat under the message box (kept on the Mac)
    var effort: String?       // the effort it runs at, if the Mac knows
    var chosenEffort: String? // and the one picked beside the model
    var ultracode: Bool?
    var permissionMode: String?
    var live: LiveState?
    var provider: String?
    var modelProvider: String?
    var project: String?      // the app's own project name (Claude: the chat's folder; Codex and Forge: sidebar project)
    var repo: String?         // the chat's project: its git repo or folder (Codex: its sidebar project)
    var projectPath: String?  // that project's folder, which tells apart two projects with the same name
    var parentId: String?     // the chat that started or forked this one (nested under it)
    var preview: String?      // Claude desktop: one-line summary of the last turn
    var outcome: String?      // Claude desktop: how the last turn ended ("completed", "needs_input", "blocked"…)
    var needsAction: String?  // Claude desktop: what it needs from you, if anything
    var seenAt: Double?       // Claude desktop: when the chat was last looked at on the Mac (ms)
    var turnEndAt: Double?    // Claude desktop: when the last turn ended (ms)

    /// "claude", "codex" or "forge".
    var app: String { provider ?? appForId(id) }
    var displayTitle: String { (title?.isEmpty == false ? title! : "Untitled") }
    var shortPath: String { (cwd ?? "").replacingOccurrences(of: #"^/Users/[^/]+"#, with: "~", options: .regularExpression) }
    /// Never in the future: the Mac's clock can be a moment ahead of the phone's ("in 0s").
    var lastDate: Date? { lastActivity.map { min(Date(), Date(timeIntervalSince1970: $0 / 1000)) } }
    var isWorking: Bool { ["running", "starting", "background"].contains(live?.status ?? "") }
    var isWaiting: Bool { live?.status == "needs_you" }
    /// When the chat last finished something worth reading (ms).
    var finishedAt: Double { max(turnEndAt ?? 0, lastActivity ?? 0) }
    /// The last turn ended by asking you for something.
    var endedAsking: Bool {
        if let a = needsAction, !a.isEmpty { return true }
        return ["needs_input", "needs_action", "blocked", "waiting"].contains(outcome ?? "")
    }
    var folderName: String? {
        if let p = project, !p.isEmpty { return p }
        let c = shortPath
        return c.isEmpty ? nil : (c as NSString).lastPathComponent
    }
}

/// What a chat needs from you right now, most urgent first.
enum ChatState: Equatable {
    case needsYou(String)   // stopped on you: an approval, a question, a prompt on the Mac
    case working            // running a turn right now
    case active             // open on the Mac (or this phone), not running
    case idle

    var rank: Int {
        switch self { case .needsYou: 0; case .working: 1; case .active: 2; case .idle: 3 }
    }
}

/// Plain words for what Claude says it's waiting on.
func waitingText(_ detail: String?, app: String) -> String {
    let d = (detail ?? "").trimmingCharacters(in: .whitespaces)
    switch d.lowercased() {
    case "", "dialog open": return "Waiting for your OK"
    case "input needed": return "Has a question for you"
    case "sandbox request": return "Wants to go outside its sandbox"
    case "goal proposal": return "Proposed a goal for you to accept"
    default: return d.prefix(1).uppercased() + d.dropFirst()
    }
}

struct SessionsResponse: Codable { let sessions: [ChatSummary] }

struct Item: Codable, Hashable, Identifiable {
    var localId = UUID()
    var kind: String
    var uuid: String?
    var text: String?
    var images: Int?
    var toolId: String?
    var name: String?
    var summary: String?
    var toolUseId: String?
    var isError: Bool?
    /// Pictures: what a tool step returned (on its result), what you attached, or what a model made (kind "image").
    var imageRefs: [ImageRef]?
    /// Where the chat compacted (a "system" item): drawn as a divider, with the summary it kept.
    var compact: CompactInfo?
    var pending = false       // our own message, still on its way to the Mac
    var echo = false          // our own message, shown until the Mac's copy of it arrives

    var id: UUID { localId }

    enum CodingKeys: String, CodingKey {
        case kind, uuid, text, images, name, summary, toolUseId, isError, imageRefs, compact
        case toolId = "id"
    }
}

/// A compaction: when (ms), "auto" or "manual", how many tokens the conversation had, and its summary
/// (Claude only; Codex and Forge keep none).
struct CompactInfo: Codable, Hashable {
    var at: Double?
    var trigger: String?
    var tokens: Int?
    var summary: String?
}

struct RunnerInfo: Codable, Hashable {
    var state: String?
    var shared: Bool?      // the chat runs in a shared service (none of the current apps do)
    var permissionMode: String?
    var model: String?
    var effort: String?
    var partial: String?
    var background: BackgroundWork?
    var compacting: Bool?
}

struct TranscriptResponse: Codable {
    var session: ChatSummary?
    var items: [Item]
    var total: Int?
    var offset: Int?
    var runner: RunnerInfo?
    var waiting: [WaitingMessage]?
    var agents: [SubAgent]?
}

/// A message sent while the chat was working on the Mac; the Mac sends it when that turn ends.
/// `failed`: it couldn't be sent (`error` says why). It's out of the queue, kept to Retry or dismiss.
struct WaitingMessage: Codable, Identifiable, Hashable {
    var qid: String
    var text: String
    var images: Int?
    var error: String?
    var failed: Bool?
    var id: String { qid }
    var didFail: Bool { failed ?? (error != nil) }
}
struct WaitingEvent: Codable { var id: String; var items: [WaitingMessage] }

struct TranscriptEvent: Codable {
    var id: String
    var from: Int
    var items: [Item]
    var total: Int
}

struct StateEvent: Codable {
    var id: String
    var state: String
    var model: String?
    var effort: String?
    var permissionMode: String?
    var background: BackgroundWork?
    var compacting: Bool?
}

struct PartialEvent: Codable { var id: String; var text: String }
struct ResultEvent: Codable { var id: String; var isError: Bool?; var text: String? }
struct ErrorEvent: Codable { var id: String?; var message: String }

/// Something a chat is waiting on you for: a permission, a question, a plan, or a tool's form.
struct Approval: Codable, Identifiable, Hashable {
    var id: String
    var sessionId: String
    var tool: String
    var input: JSONValue?
    var title: String?
    var blockedPath: String?
    var canAlways: Bool?
    var summary: String?
    /// "permission", "question", "plan" or "form" (older Macs leave it out).
    var kind: String?
    /// More ways to answer than Allow / Always / Deny, e.g. "Always allow commands starting with git status".
    var choices: [ApprovalChoice]?
    /// What Always means here when it isn't always (Codex and Forge: "Allow for this chat").
    var alwaysLabel: String?
}

struct ApprovalChoice: Codable, Hashable { var id: String; var label: String; var deny: Bool? }

extension Approval {
    var app: String { appForId(sessionId) }
    /// The kind of box, also for older Macs that only send the tool.
    var boxKind: String { kind ?? (tool == "AskUserQuestion" ? "question" : tool == "ExitPlanMode" ? "plan" : "permission") }
    /// Questions, plans and forms need the whole box: they're opened, not answered from a menu or notification.
    var needsScreen: Bool { boxKind != "permission" }
}

struct ApprovalsResponse: Codable { var approvals: [Approval] }

struct ApprovalDone: Codable { var id: String; var sessionId: String? }

struct SendResponse: Codable { var id: String; var forked: Bool?; var duplicate: Bool?; var waiting: Bool? }
struct NewChatResponse: Codable { var id: String }
struct FoldersResponse: Codable { var folders: [String]; var home: String? }
struct BrowseResponse: Codable { var dir: String; var parent: String; var dirs: [String] }
struct InfoResponse: Codable { var host: String; var version: String?; var edition: String?; var owner: Bool? }

struct Choice: Codable, Hashable, Identifiable {
    var id: String
    var label: String
    var group: String?
    var description: String?
    /// A Codex model's own effort levels, and the one it uses when none is picked.
    var efforts: [Choice]?
    var defaultEffort: String?
}
struct ProviderInfo: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var available: Bool?
    var error: String?
    var models: [Choice]
    var modes: [Choice]
    var defaultMode: String?
    var defaultModel: String?
    var projects: [ProjectInfo]?
    /// "claude" for every Claude account (a Mac can have several, e.g. Personal and Work).
    var kind: String?
    /// A short name for tight spots, e.g. "Work".
    var short: String?
    /// Forge only: the Mac's Forge voice line answers, so Forge chats can call Aster.
    var voice: Bool?
    /// Effort levels beside the model, the same for every model (Claude). Codex lists them with each model.
    var efforts: [Choice]?
    /// The level Claude uses when none is picked. Only a Mac that can switch effort inside a chat says it.
    var defaultEffort: String?
    /// The effort in the person's own settings on the Mac, which a chat without a pick runs at.
    var effort: String?
    /// Claude Code's Ultracode can be switched on.
    var ultracode: Bool?
}
struct ProjectInfo: Codable, Hashable { var label: String; var path: String? }
struct ProvidersResponse: Codable { var providers: [ProviderInfo] }
struct OKResponse: Codable { var ok: Bool? }
/// Settings the Mac keeps (GET/POST /api/settings). Off unless turned on.
struct MacSettings: Codable {
    /// Prompts from the Mac's Claude app and Terminal come to the phone even while someone's at the Mac.
    var macPromptsAtMac: Bool?
    /// Claude Code guesses your next message after each reply (an extra request on the plan per turn).
    var suggestions: Bool?
}

struct LoginState: Codable { var running: Bool?; var url: String?; var output: String? }
struct AuthResponse: Codable {
    var loggedIn: Bool?
    var method: String?
    var error: String?
    var login: LoginState?
    var url: String?      // returned by /api/auth/login
    var output: String?
}

// MARK: - Display helpers

enum PermissionMode: String, CaseIterable, Identifiable {
    case `default`, acceptEdits, plan, auto, bypassPermissions
    var id: String { rawValue }
    var label: String {
        switch self {
        case .default: "Ask before acting"
        case .acceptEdits: "Auto-accept edits"
        case .plan: "Plan only"
        case .auto: "Auto"
        case .bypassPermissions: "Bypass all (careful)"
        }
    }
}

/// Used until the Mac answers /api/providers (and if it's an older server).
let claudeFallback = ProviderInfo(
    id: "claude", name: "Claude", available: true, error: nil,
    models: [Choice(id: "", label: "Default"), Choice(id: "claude-opus-5-5", label: "Opus 5.5"), Choice(id: "claude-sonnet-5-5", label: "Sonnet 5.5"),
             Choice(id: "claude-haiku-5-5", label: "Haiku 5.5"), Choice(id: "claude-fable-5-2", label: "Fable 5.2")],
    modes: PermissionMode.allCases.map { Choice(id: $0.rawValue, label: $0.label) },
    defaultMode: "default", defaultModel: nil, projects: nil)

/// The apps the Mac offers, in its order, from /api/providers. A Mac can run Claude Code under more than one
/// account (say Personal and Work): each is its own app, "claude" and then "claude-…". Until the Mac answers
/// (or with an older Mac), the usual three. Observable, so icons and names redraw when the list arrives.
@Observable final class AppCatalog {
    static let shared = AppCatalog()
    var ids = ["claude", "codex", "forge"]
    var names: [String: String] = [:]
    var shorts: [String: String] = [:]

    static func update(_ providers: [ProviderInfo]) {
        guard !providers.isEmpty else { return }
        let c = shared
        let ids = providers.map(\.id)
        let names = Dictionary(providers.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let shorts = Dictionary(providers.compactMap { p in p.short.map { (p.id, $0) } }, uniquingKeysWith: { a, _ in a })
        if c.ids != ids { c.ids = ids }
        if c.names != names { c.names = names }
        if c.shorts != shorts { c.shorts = shorts }
    }
    static var ids: [String] { shared.ids }
    /// More than one Claude account on this Mac.
    static var severalClaudes: Bool { shared.ids.filter(isClaudeApp).count > 1 }
}

var appIds: [String] { AppCatalog.ids }

/// Any Claude account ("claude", "claude-work"…).
func isClaudeApp(_ app: String) -> Bool { app == "claude" || app.hasPrefix("claude-") }

/// Chat ids from the other apps carry a prefix: "codex:<id>", "forge:<id>", "claude-work:<id>".
/// The first Claude account's chats have none.
func appForId(_ id: String) -> String {
    if let i = id.firstIndex(of: ":") {
        let p = String(id[..<i])
        if p == "codex" || p == "forge" || p.hasPrefix("claude-") { return p }
    }
    return "claude"
}

func appName(_ app: String) -> String {
    if let n = AppCatalog.shared.names[app] { return n }
    switch app {
    case "codex": return "Codex"
    case "forge": return "Forge"
    default: return "Claude"
    }
}

/// The app's short name ("Work"), or its name.
func appShortName(_ app: String) -> String { AppCatalog.shared.shorts[app] ?? appName(app) }

/// Where a chat was started, as a short tag.
func sourceTag(_ s: ChatSummary) -> String? {
    switch s.app {
    case let a where isClaudeApp(a): return s.source == "desktop" ? "Desktop" : s.source == "remote" ? "Remote" : "CLI"
    case "codex", "forge":
        switch s.source {
        case "app": return s.app == "forge" ? "Forge app" : "Codex app"
        case "cli": return "CLI"
        case "exec": return "Exec"
        case "remote": return "Remote"
        default: return nil
        }
    default: return nil
    }
}

func statusLabel(_ live: LiveState?) -> String {
    if live?.compacting == true { return "Compacting" }
    return switch live?.status {
    case "running": "Working"
    case "needs_you": "Needs you"
    case "starting": "Starting"
    case "background": (live?.background ?? BackgroundWork()).label
    case nil: ""
    default: "Active"
    }
}

func ownerLabel(_ owner: String?) -> String {
    switch owner {
    case "desktop": "Mac app"
    case "cli": "Terminal"
    case "remote": "Remote"
    case "codex-app": "Codex app"
    case "forge-app": "Forge"
    case "shared": "Mac"
    default: ""
    }
}

// MARK: - App hub

/// One of your own iPhone apps, as the Mac's app hub sees it: its newest build and whether this phone has it.
struct HubApp: Codable, Identifiable, Hashable {
    struct Installed: Codable, Hashable { var build: String; var version: String?; var at: Double?; var source: String? }
    struct ChatRef: Codable, Hashable { var id: String; var title: String?; var postedAt: Double? }
    let id: String            // bundle id
    var name: String
    var version: String
    var build: String
    var builtAt: Double       // ms
    var publishedAt: Double?  // when this build first appeared on the Mac (ms)
    var linkAt: Double?       // when a chat last posted this app's install link (ms); the list is newest first
    var linkChat: ChatRef?    // the chat that posted it
    var archived: String?     // in the archived list: "archived" or "chat deleted"
    var installable: Bool
    var note: String?
    var expires: Double?      // signing runs out (ms)
    var status: String        // "current", "update", "missing", "unknown"
    var installed: Installed?
    var icon: String?         // path on the Mac server
    var install: String?      // itms-services:// link
    var page: String?         // https install page
    var project: String?
    var chats: [ChatRef]
    var olderBuilds: Int?

    var builtDate: Date { Date(timeIntervalSince1970: builtAt / 1000) }
    var linkDate: Date? { linkAt.map { Date(timeIntervalSince1970: $0 / 1000) } }
    var versionText: String { version.isEmpty ? "Build \(build)" : "\(version) (\(build))" }
    var expiresSoon: Bool { (expires ?? .infinity) / 1000 < Date().addingTimeInterval(14 * 86400).timeIntervalSince1970 }
}

struct HubList: Codable { var phone: String?; var apps: [HubApp]; var archived: [HubApp]? }

// MARK: - Assistants

/// An assistant in the Assistants tab: one that opens elsewhere ("link") or one Omni chats with through the Mac ("chat").
struct AssistantInfo: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    var by: String?
    var kind: String          // "link", "chat", or "aster" (Forge's assistant, through the Mac)
    var url: String?          // link assistants: where they live
    var base: String?         // chat assistants: OpenAI-compatible endpoint, as seen from the Mac
    var model: String?
    var system: String?
    var icon: String?         // "codex", "claude", "local"…
    var note: String?
    var hasKey: Bool?
    var status: String?       // chat assistants: "ready" / "offline"
    var models: [String]?     // chat assistants: the models its endpoint offers
    var error: String?
    /// Aster only: her voice line answers, so she can be called (the same call as from a Forge chat).
    var voice: Bool?

    var isChat: Bool { kind == "chat" || kind == "aster" }
    /// Forge's Aster: one ongoing conversation kept on the Mac (texts, calls and jobs).
    var isAster: Bool { kind == "aster" }
    /// Web assistants (Dots, Duet…) run inside Omni in a built-in browser.
    var opensInside: Bool { kind == "link" && (url?.lowercased().hasPrefix("http") ?? false) }
}

struct AssistantList: Codable { var assistants: [AssistantInfo] }

struct AssistantMessage: Codable, Hashable {
    var role: String
    var content: String
    var at: Double?
    /// Aster's messages also say what they are, so they show as in Forge's own apps (AsterConversation.swift):
    /// forge-voice's id, "text", "call" or "job", the call itself, and the steps she took for a text or job.
    /// Older Macs leave them out, and `content` says it all.
    var id: String?
    var kind: String?
    var call: AsterCall?
    var tools: [VoiceToolUse]?
}

struct AssistantHistory: Codable {
    var messages: [AssistantMessage]
    /// A reply still being written on the Mac (you left and came back), as far as it's got. Nil when there's none.
    var answering: String?
}

/// Plan usage for one app ("claude", "codex"): this week's and this 5-hour session's share used, 0–100.
struct UsageWindow: Codable, Equatable { var used: Double?; var resetsAt: String? }
struct AppUsage: Codable, Equatable {
    var week: UsageWindow?
    var session: UsageWindow?
    /// When the Mac read these (ms). An older Mac doesn't say.
    var at: Double?
    /// Minutes since they were read, once that's long enough to mention (the Mac couldn't reach the app's service).
    var staleMinutes: Int? { at.map { Int((Date().timeIntervalSince1970 - $0 / 1000) / 60) }.flatMap { $0 >= 15 ? $0 : nil } }
}

/// The Mac's Claude app catches up on phone turns when it restarts; Omni can do that for you.
struct MacSyncStatus: Codable { var auto: Bool; var behind: Bool?; var lastAt: Double?; var running: Bool?; var error: String?; var ok: Bool?; var renamed: Int? }
