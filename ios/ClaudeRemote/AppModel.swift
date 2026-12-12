import Foundation
import SwiftUI
import UIKit
import WidgetKit
import UserNotifications

@Observable
@MainActor
final class AppModel {
    var baseURL: String = UserDefaults.standard.string(forKey: "baseURL") ?? ""
    var token: String = Keychain.get("token") ?? ""
    var api: API?

    var sessions: [ChatSummary] = []
    private(set) var approvalInbox = ApprovalInbox()
    var approvals: [String: Approval] { approvalInbox.pending }
    var hostName = "Mac"
    /// False when the Mac runs Omni Connect for someone else's copy: no Claude sign-in or push-key steps on the phone.
    var macOwner = UserDefaults.standard.object(forKey: "macOwner") as? Bool ?? true
    var connected = false
    var loggedIn: Bool?
    var lastError: String?
    var path: [String] = [] {
        // On a Mac the open chat sits beside the list, so picking another one replaces it.
        didSet {
            #if targetEnvironment(macCatalyst)
            if path.count > 1 { path = [path[path.count - 1]] }
            #endif
        }
    }
    var providers: [ProviderInfo] = []
    var macSync: MacSyncStatus?
    /// Weekly plan usage per app, for the rings around the Claude and Codex icons.
    var usage: [String: AppUsage] = (try? JSONDecoder().decode([String: AppUsage].self, from: UserDefaults.standard.data(forKey: "usage") ?? Data())) ?? [:]
    private var usageAt = Date.distantPast
    var debugShowNew = false   // `-new` launch argument (testing): opens the New chat sheet
    /// `-terminal [folder]` launch argument (testing): opens a terminal there ("" = the Mac's choice), and
    /// `-terminalRun <command>` types a command into it.
    var debugTerminal: String? = {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "-terminal") else { return nil }
        return i + 1 < a.count && !a[i + 1].hasPrefix("-") ? a[i + 1] : ""
    }()
    /// Mac: bumped by New chat (⌘N); the new-chat view on the right takes the cursor.
    var newChatRequest = 0
    /// Which app's chats the list shows: "all", "claude", "codex" or "forge".
    var appFilter: String = UserDefaults.standard.string(forKey: "appFilter") ?? "all" {
        didSet { UserDefaults.standard.set(appFilter, forKey: "appFilter") }
    }
    /// Notify when a chat finishes or needs you (asks iOS for permission the first time).
    var notify: Bool = UserDefaults.standard.object(forKey: "notify") as? Bool ?? true {
        didSet { UserDefaults.standard.set(notify, forKey: "notify"); Task { await setupNotifications() } }
    }
    var notifyAllowed: Bool?
    var push: PushStatus?
    /// The chat on screen, so it doesn't notify about itself.
    var openChat: String?
    /// Chats deleted from Omni (still on the Mac), for Settings › Deleted chats.
    var deletedChats: [ChatSummary] = []
    /// The top switch: "chats" or "apps" (the app hub).
    var mainTab: String = UserDefaults.standard.string(forKey: "mainTab") ?? "chats" {
        didSet { UserDefaults.standard.set(mainTab, forKey: "mainTab") }
    }
    /// The order of the tabs in the top switch (press and hold one to rearrange).
    var tabOrder: [String] = {
        let all = ["chats", "apps", "assistants"]
        let saved = (UserDefaults.standard.stringArray(forKey: "tabOrder") ?? []).filter(all.contains)
        return saved + all.filter { !saved.contains($0) }
    }() {
        didSet { UserDefaults.standard.set(tabOrder, forKey: "tabOrder") }
    }
    /// Which way the screen slides when the tab changes (toward a tab further right = forward).
    var tabForward = true
    func selectTab(_ t: String) {
        guard t != mainTab else { return }
        tabForward = (tabOrder.firstIndex(of: t) ?? 0) > (tabOrder.firstIndex(of: mainTab) ?? 0)
        withAnimation(.snappy(duration: 0.3)) { mainTab = t }
    }
    /// A tap on one of the top icons. The assistant icon goes straight to the default assistant, when there is one.
    /// The tab underneath stays as it was, so Back returns to the chats and never to the assistants list.
    func tapTab(_ t: String) {
        guard t == "assistants", let a = defaultAssistant else { selectTab(t); return }
        if mainTab == "assistants" { mainTab = "chats" }
        if a.isChat || a.opensInside { path = ["assistant:" + a.id] }
        else if let u = a.url.flatMap(URL.init(string:)) { path = []; UIApplication.shared.open(u) }
    }
    /// "Select assistant" in an assistant's menu: it becomes the default and opens in place of the current one.
    func selectAssistant(_ a: AssistantInfo) {
        defaultAssistant = a
        tapTab("assistants")
    }
    /// The full list, to add, remove or reorder them.
    func showAllAssistants() {
        mainTab = "assistants"
        path = []
    }
    /// The assistant the top icon shows and opens; nil for the plain icon and the list. Kept whole, so the icon
    /// is right at launch, before the Mac has answered.
    var defaultAssistant: AssistantInfo? = UserDefaults.standard.data(forKey: "defaultAssistant").flatMap { try? JSONDecoder().decode(AssistantInfo.self, from: $0) } {
        didSet {
            if let d = defaultAssistant { UserDefaults.standard.set(try? JSONEncoder().encode(d), forKey: "defaultAssistant") }
            else { UserDefaults.standard.removeObject(forKey: "defaultAssistant") }
        }
    }
    /// Makes an assistant the default, or stops it being the default.
    func toggleDefault(_ a: AssistantInfo) { defaultAssistant = defaultAssistant?.id == a.id ? nil : a }
    /// Swipe from a screen edge: the tab to the left (-1) or right (+1).
    @discardableResult func stepTab(_ d: Int) -> Bool {
        guard let i = tabOrder.firstIndex(of: mainTab), tabOrder.indices.contains(i + d) else { return false }
        tapTab(tabOrder[i + d]); return true
    }
    /// The app hub: your own apps built on the Mac, newest build of each.
    var hubApps: [HubApp] = []
    var hubArchived: [HubApp] = []

    /// The Assistants tab.
    var assistants: [AssistantInfo] = []
    var assistantsError: String?
    var assistantsLoaded = false
    var hubPhone: String?
    var hubError: String?
    var hubLoaded = false
    /// Which chats the list shows: "all" (recent), "active" or "archived". Chosen in Settings.
    var listFilter: String = UserDefaults.standard.string(forKey: "listFilter") ?? "all" {
        didSet { UserDefaults.standard.set(listFilter, forKey: "listFilter") }
    }
    /// Chats whose sub-chats are shown in the list (they're folded away until you tap "3 sub-chats").
    var expandedChats: Set<String> = []

    /// Terminal (TerminalSession.swift): whether the Mac allows it (nil: this Mac's Omni has no Terminal),
    /// the terminals open there, and where a new one opens (the last folder used, else home).
    var terminalAllowed: Bool?
    var terminals: [TerminalInfo] = []
    var terminalFolder: String?
    /// The panel beside a chat (SidePanel.swift).
    let panel = SidePanel()
    @ObservationIgnored var terminalSessions: [String: TerminalSession] = [:]

    /// Show each command, file read and search in chats. Off: only the conversation, plus one line saying what it's doing.
    var showTools: Bool = UserDefaults.standard.bool(forKey: "showTools") {
        didSet { UserDefaults.standard.set(showTools, forKey: "showTools") }
    }

    /// When each chat was last looked at on this phone (ms). A chat that finished after that shows as unread.
    var seen: [String: Double] = (UserDefaults.standard.dictionary(forKey: "seen") as? [String: Double]) ?? [:]
    /// Text left in a chat's message box, kept until it's sent or cleared.
    var drafts: [String: String] = (UserDefaults.standard.dictionary(forKey: "drafts") as? [String: String]) ?? [:]
    @ObservationIgnored private var newDrafts: [String: String?] = [:]
    @ObservationIgnored private var draftSave: Task<Void, Never>?
    /// Chats marked unread by hand.
    var markedUnread: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "markedUnread") ?? [])

    private var widgetSig = ""
    private var streamTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?

    var isPaired: Bool { api != nil }

    init() {
        panel.attach(self)
        // Testing: `-pair <link>` launch argument pairs without the "Open in…" prompt.
        let args = ProcessInfo.processInfo.arguments
        // The last app list shows instantly; a fresh one replaces it once the Mac answers.
        if let d = try? Data(contentsOf: Self.hubCacheFile), let r = try? JSONDecoder().decode(HubList.self, from: d) {
            hubApps = Self.withOwnBuild(r.apps); hubArchived = r.archived ?? []; hubPhone = r.phone; hubLoaded = true
        }
        // First launch of a new build (e.g. right after updating from the Apps tab): start on Chats.
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        if UserDefaults.standard.string(forKey: "lastLaunchedBuild") != build {
            UserDefaults.standard.set(build, forKey: "lastLaunchedBuild")
            mainTab = "chats"
        }
        // With a default assistant, the list is only for managing them: don't start there.
        if mainTab == "assistants", defaultAssistant != nil { mainTab = "chats" }
        if let t = args.firstIndex(of: "-tab"), t + 1 < args.count { mainTab = args[t + 1] }
        // Testing: `-open <chat id>` opens that chat right away.
        if let t = args.firstIndex(of: "-open"), t + 1 < args.count { mainTab = "chats"; path = [args[t + 1]] }
        // Testing: `-assistant <id>` opens that assistant right away.
        if let t = args.firstIndex(of: "-assistant"), t + 1 < args.count { mainTab = "assistants"; path = ["assistant:" + args[t + 1]] }
        if let i = args.firstIndex(of: "-pair"), i + 1 < args.count {
            pair(with: args[i + 1])
            if let j = args.firstIndex(of: "-open"), j + 1 < args.count { path = [args[j + 1]] }
            debugShowNew = args.contains("-new")
            return
        }
        if args.contains("-signedOut") { return }   // testing: show the sign-in screen without forgetting the Mac
        if !token.isEmpty, let u = URL(string: baseURL) {
            api = API(base: u, token: token)
            // Older installs kept these where only the app could read them; copy them where the widget can.
            if SharedKeychain.get("token") == nil || SharedKeychain.get("baseURL") != baseURL {
                Keychain.set("token", token)
                Keychain.set("baseURL", baseURL)
            }
        }
    }

    // MARK: pairing

    /// Accepts clauderemote://pair?u=…&k=…, or the web pair link http://host:port/#token=…
    @discardableResult
    func pair(with text: String) -> Bool {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var base: String?
        var key: String?
        if let comps = URLComponents(string: s), comps.scheme == "clauderemote" {
            base = comps.queryItems?.first(where: { $0.name == "u" })?.value
            key = comps.queryItems?.first(where: { $0.name == "k" })?.value
        } else if let r = s.range(of: "#token=") {
            base = String(s[..<r.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            key = String(s[r.upperBound...])
        }
        // Omni Connect's QR code carries a one-time code instead of a key: trade it for this phone's own key.
        if let comps = URLComponents(string: s), comps.scheme == "clauderemote", let base,
           let code = comps.queryItems?.first(where: { $0.name == "c" })?.value, !code.isEmpty {
            Task { signInError = await signIn(base: base, code: code) }
            return true
        }
        guard let base, let key, !key.isEmpty else { return false }
        save(base: base, token: key)
        return true
    }

    var signInError: String?

    /// Sign in to Omni Connect on a Mac with its password. `address` can be a Tailscale name ("my-mac"),
    /// a full name, or an IP, with or without a port. Returns an error to show, or nil when signed in.
    func signIn(address: String, password: String) async -> String? {
        let cands = Self.addressCandidates(address)
        guard !cands.isEmpty else { return "Enter your Mac's address." }
        for base in cands {
            guard await Self.hello(base) != nil else { continue }
            return await finishSignIn(base: base, path: "/api/login", body: ["password": password])
        }
        return "Couldn't reach Omni Connect at that address. Check that Tailscale is on, on this phone and the Mac, and that Omni Connect is running."
    }

    func signIn(base: String, code: String) async -> String? {
        await finishSignIn(base: base, path: "/api/pair", body: ["code": code])
    }

    private func finishSignIn(base: String, path: String, body: [String: String]) async -> String? {
        guard let url = URL(string: base + path) else { return "That address doesn't look right." }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        var b = body
        #if targetEnvironment(macCatalyst)
        b["device"] = Self.thisDeviceName
        UserDefaults.standard.set(Self.thisDeviceName, forKey: "signedInDeviceName")
        #else
        b["device"] = UIDevice.current.model + " (" + UIDevice.current.name + ")"
        #endif
        req.httpBody = try? JSONSerialization.data(withJSONObject: b)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard (resp as? HTTPURLResponse)?.statusCode == 200, let token = obj?["token"] as? String else {
                return obj?["error"] as? String ?? "The Mac didn't accept that."
            }
            hostName = "Mac"
            save(base: base, token: token)
            return nil
        } catch {
            return "Couldn't reach the Mac: \(error.localizedDescription)"
        }
    }

    struct Hello: Decodable { var app: String; var name: String?; var login: Bool? }

    static func hello(_ base: String) async -> Hello? {
        guard let url = URL(string: base + "/api/hello") else { return nil }
        guard let (data, resp) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 6)),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let h = try? JSONDecoder().decode(Hello.self, from: data), h.app == "omni" else { return nil }
        return h
    }

    /// "my-mac" → http://my-mac:8790 and :8787 (Omni Connect's port, then the older server's).
    static func addressCandidates(_ address: String) -> [String] {
        var a = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty else { return [] }
        if !a.hasPrefix("http://") && !a.hasPrefix("https://") { a = "http://" + a }
        while a.hasSuffix("/") { a.removeLast() }
        guard let comps = URLComponents(string: a), comps.host != nil else { return [] }
        if comps.port != nil || a.hasPrefix("https://") { return [a] }
        return [a + ":8790", a + ":8787"]
    }

    func save(base: String, token: String) {
        var b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if !b.hasPrefix("http") { b = "http://" + b }
        while b.hasSuffix("/") { b.removeLast() }
        let key = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if b != baseURL || key != self.token {
            approvalInbox = ApprovalInbox()
            sessions = []
            path = []
            hostName = "Mac"
            lastError = nil
        }
        baseURL = b
        self.token = key
        UserDefaults.standard.set(b, forKey: "baseURL")
        Keychain.set("token", self.token)
        Keychain.set("baseURL", b)
        WidgetCenter.shared.reloadAllTimelines()
        api = URL(string: b).map { API(base: $0, token: self.token) }
        restart()
    }

    func forget() {
        stop()
        Keychain.set("token", nil)
        Keychain.set("baseURL", nil)
        WidgetCenter.shared.reloadAllTimelines()
        token = ""
        api = nil
        sessions = []
        approvalInbox = ApprovalInbox()
        path = []
    }

    // MARK: lifecycle

    func restart() {
        stop()
        guard let api else { return }
        #if targetEnvironment(macCatalyst)
        FreezeWatch.shared.start { text in
            Task.detached {
                do { let _: [String: Bool] = try await api.post("/api/client-log", ["text": text]) } catch {
                    // A Mac still on an older Omni Connect: its log for web assistants takes it, in short pieces.
                    struct Known: Decodable { struct A: Decodable { let id: String }; let assistants: [A] }
                    guard let k: Known = try? await api.get("/api/assistants"), let id = k.assistants.first?.id else { return }
                    var piece = ""
                    for line in text.components(separatedBy: "\n") + [""] {
                        if !piece.isEmpty, line.isEmpty || piece.count + line.count > 470 {
                            let _: [String: Bool]? = try? await api.post("/api/assistants/\(id)/weblog", ["line": piece])
                            piece = ""
                        }
                        piece += (piece.isEmpty ? "" : " | ") + line
                    }
                }
            }
        }
        #endif
        Task { await refresh(); await checkAuth(); await loadProviders(); await setupNotifications() }
        Task { await loadApps(); await loadApps(phone: true) }   // cached list first, then what the phone has now
        streamTask = Task { [weak self] in
            var delay: UInt64 = 1, reconnect = false
            while !Task.isCancelled {
                do {
                    for try await (event, data) in api.events(session: nil) {
                        guard let self, !Task.isCancelled, self.api === api else { return }
                        if !self.connected {
                            self.connected = true
                            delay = 1
                            await self.refresh()
                            guard !Task.isCancelled, self.api === api else { return }
                            await self.syncApprovals()
                            // Back after a drop: the Mac's server may have restarted with other apps (say a Claude account turned on).
                            if reconnect { await self.loadProviders() }
                            reconnect = true
                        }
                        guard !Task.isCancelled, self.api === api else { return }
                        self.handleGlobal(event, data)
                    }
                } catch {}
                guard !Task.isCancelled, self?.api === api else { return }
                self?.connected = false
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                delay = min(delay * 2, 15)
            }
        }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                await self?.refresh()
                guard !Task.isCancelled, self?.api === api else { return }
                await self?.syncApprovals()
            }
        }
    }

    func stop() {
        streamTask?.cancel(); streamTask = nil
        pollTask?.cancel(); pollTask = nil
        connected = false
    }

    private var refreshQueued = false
    private func handleGlobal(_ event: String, _ data: Data) {
        let dec = JSONDecoder()
        switch event {
        case "sessions":
            guard !refreshQueued else { return }
            refreshQueued = true
            Task { try? await Task.sleep(nanoseconds: 400_000_000); refreshQueued = false; await refresh() }
        case "approval":
            if let a = try? dec.decode(Approval.self, from: data) { addApproval(a) }
        case "approval_done":
            if let d = try? dec.decode(ApprovalDone.self, from: data) { approvalInbox.finish(d) }
        default: break
        }
    }

    func addApproval(_ approval: Approval) {
        if approvalInbox.receive(approval) { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
    }

    func syncApprovals() async {
        guard let api else { return }
        await approvalInbox.sync(using: api)
    }

    func refresh() async {
        guard let api else { return }
        do {
            let r: SessionsResponse = try await api.get("/api/sessions?fresh=1")
            guard !Task.isCancelled, self.api === api else { return }
            let first = sessions.isEmpty
            let wasWaiting = Set(sessions.filter(\.isWaiting).map(\.id))
            let wasWorking = Set(sessions.filter(\.isWorking).map(\.id))
            // A chat just finished: what it used shows on the next look, not a minute from now.
            if !wasWorking.subtracting(r.sessions.filter(\.isWorking).map(\.id)).isEmpty { usageAt = .distantPast }
            if r.sessions != sessions { sessions = r.sessions }   // the same list again redraws nothing
            // Until the Mac can send real push notifications, Omni notifies by itself while it's open.
            if !first, notify, push?.ready != true {
                for c in sessions where c.id != openChat {
                    if wasWorking.contains(c.id) && !c.isWorking && !c.isWaiting {
                        localNotify(title: c.displayTitle, subtitle: "\(appName(c.app)) finished", body: c.preview ?? "Done. Tap to check in.", chatId: c.id)
                    } else if c.isWaiting && !wasWaiting.contains(c.id) {
                        localNotify(title: c.displayTitle, subtitle: "\(appName(c.app)) needs you", body: waitingText(c.live?.detail, app: c.app), chatId: c.id)
                    }
                }
            }
            // The home-screen widget shows running and open chats; refresh it when that changes.
            let sig = sessions.filter { $0.live != nil && $0.archived != true }
                .map { "\($0.id)=\($0.live?.status ?? "")" }.sorted().joined(separator: ",")
            if sig != widgetSig { widgetSig = sig; WidgetCenter.shared.reloadAllTimelines() }
            if !first, sessions.contains(where: { $0.isWaiting && !wasWaiting.contains($0.id) }) {
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
            if first { settleSeen() }
            lastError = nil
            await loadTerminals()
            if hostName == "Mac", let info: InfoResponse = try? await api.get("/api/info"), self.api === api {
                hostName = info.host.replacingOccurrences(of: ".local", with: "")
                macOwner = info.owner ?? true
                UserDefaults.standard.set(macOwner, forKey: "macOwner")
            }
        } catch {
            guard !Task.isCancelled, self.api === api else { return }
            lastError = error.localizedDescription
        }
        // Own task: a refresh started by a view can be cancelled when that view changes.
        if Date().timeIntervalSince(usageAt) > 60 { usageAt = Date(); Task { await loadUsage() } }
    }

    func loadMacSync() async {
        guard let api else { return }
        if let r: MacSyncStatus = try? await api.get("/api/mac/claude-sync") { macSync = r }
    }

    func setAutoMacSync(_ on: Bool) async {
        guard let api else { return }
        macSync?.auto = on
        if let r: MacSyncStatus = try? await api.post("/api/mac/claude-sync", ["auto": on]) { macSync = r }
    }

    /// Restart the Claude app on the Mac so its windows show what was sent from the phone. Returns what to tell the user.
    func syncMac() async -> String {
        guard let api else { return "Not connected to the Mac." }
        do {
            let r: MacSyncStatus = try await api.post("/api/mac/claude-sync")
            macSync = r
            let n = r.renamed ?? 0
            return "The Claude app on the Mac reopened with your latest messages" + (n > 0 ? " and \(n == 1 ? "the new name" : "\(n) new names")." : ".")
        } catch let e as APIError {
            return e.message
        } catch {
            return error.localizedDescription
        }
    }

    /// The Mac reads Claude's and ChatGPT's weekly usage with its own logins (cached there for 5 minutes).
    func loadUsage(fresh: Bool = false) async {
        guard let api else { return }
        guard let r: [String: AppUsage] = try? await api.get(fresh ? "/api/usage?fresh=1" : "/api/usage") else {
            usageAt = Date().addingTimeInterval(-40)   // try again on a refresh ~20 s from now
            return
        }
        usageAt = Date()
        if r != usage {
            usage = r
            UserDefaults.standard.set(try? JSONEncoder().encode(r), forKey: "usage")
        }
    }

    /// Models and modes for Claude, Codex and Forge, as this Mac has them set up.
    func loadProviders() async {
        guard let api else { return }
        if let r: ProvidersResponse = try? await api.get("/api/providers") {
            AppCatalog.update(r.providers)
            providers = r.providers
            // A tab for an app this Mac no longer has (a removed Claude account) falls back to all chats.
            if appFilter != "all" && !appIds.contains(appFilter) { appFilter = "all" }
        }
    }

    /// The apps' tabs, in the Mac's order. Reading `providers` keeps views up to date when the list arrives.
    var appIds: [String] { providers.isEmpty ? AppCatalog.ids : providers.map(\.id) }

    func provider(_ id: String) -> ProviderInfo? {
        providers.first { $0.id == id } ?? (isClaudeApp(id) ? claudeFallback : nil)
    }

    func checkAuth() async {
        guard let api else { return }
        if let a: AuthResponse = try? await api.get("/api/auth") { loggedIn = a.loggedIn }
    }

    /// `answerLists` has each pick of a question on its own (Codex and Forge want them that way); `content` is a form's values.
    func answer(_ a: Approval, decision: String, message: String? = nil, answers: [String: String]? = nil,
                answerLists: [String: [String]]? = nil, content: [String: JSONValue]? = nil) async {
        guard let api else { return }
        await approvalInbox.submit(a, decision: decision, message: message, answers: answers,
                                   answerLists: answerLists, content: content, using: api)
    }

    func session(_ id: String) -> ChatSummary? { sessions.first { $0.id == id } }

    // MARK: chat state (needs you / working / unread)

    func state(_ s: ChatSummary) -> ChatState {
        if let a = approvals.values.first(where: { $0.sessionId == s.id }) { return .needsYou(approvalText(a)) }
        if s.isWaiting { return .needsYou(waitingText(s.live?.detail, app: s.app)) }
        if s.isWorking { return .working }
        return .idle
    }

    /// Finished something since you last looked at it (here or on the Mac).
    func isUnread(_ s: ChatSummary) -> Bool {
        if s.archived == true || s.isWorking { return false }
        if markedUnread.contains(s.id) { return true }
        let last = max(seen[s.id] ?? 0, s.seenAt ?? 0)
        return s.finishedAt > last + 2000
    }

    func approvalText(_ a: Approval) -> String {
        switch a.boxKind {
        case "question": return "Has a question for you"
        case "plan": return "Plan ready for your OK"
        case "form": return a.title ?? "Needs your answer"
        default: return a.title ?? "Wants to use \(a.tool)"
        }
    }

    // MARK: notifications

    func setupNotifications() async {
        AppDelegate.onToken = { [weak self] t in Task { await self?.sendPushToken(t) } }
        AppDelegate.onOpen = { [weak self] id in self?.mainTab = "chats"; self?.path = [id] }
        AppDelegate.currentChat = { [weak self] in self?.openChat }
        let center = UNUserNotificationCenter.current()
        if notify {
            let ok = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
            notifyAllowed = ok
            if ok { UIApplication.shared.registerForRemoteNotifications() }
        } else if let t = UserDefaults.standard.string(forKey: "pushToken"), let api {
            let r: PushStatus? = try? await api.post("/api/push/register", ["token": t, "enabled": false])
            push = r ?? push
        }
        await loadPushStatus()
    }

    private func sendPushToken(_ t: String) async {
        UserDefaults.standard.set(t, forKey: "pushToken")
        guard let api, notify else { return }
        // TestFlight and App Store builds get Apple's production push service; development builds the sandbox.
        let body: [String: Any] = ["token": t, "env": Self.pushEnvironment, "topic": Bundle.main.bundleIdentifier ?? ""]
        if let r: PushStatus = try? await api.post("/api/push/register", body) { push = r }
    }

    /// Development-signed builds carry a provisioning profile saying "development"; TestFlight/App Store builds don't.
    static let pushEnvironment: String = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .isoLatin1) else { return "production" }
        if let r = text.range(of: "<key>aps-environment</key>"),
           let v = text[r.upperBound...].range(of: "<string>"), let e = text[v.upperBound...].range(of: "</string>") {
            return String(text[v.upperBound..<e.lowerBound]) == "production" ? "production" : "development"
        }
        return "development"
    }()

    func loadPushStatus() async {
        guard let api else { return }
        if let r: PushStatus = try? await api.get("/api/push") { push = r }
        struct HookState: Codable { var enabled: Bool }
        approveFromMac = (try? await api.get("/api/push/approvals", as: HookState.self))?.enabled
        macSettings = try? await api.get("/api/settings", as: MacSettings.self)
    }

    /// Settings kept on the Mac (nil: this Mac's Omni is too old to have them).
    var macSettings: MacSettings?

    func setMacSetting(_ key: String, _ on: Bool) async {
        guard let api else { return }
        let before = macSettings
        if key == "macPromptsAtMac" { macSettings?.macPromptsAtMac = on }
        if key == "suggestions" { macSettings?.suggestions = on }
        do { macSettings = try await api.post("/api/settings", [key: on], as: MacSettings.self) }
        catch { macSettings = before; lastError = error.localizedDescription }
    }

    /// Whether prompts from the Claude app and Terminal on the Mac come to the phone while nobody's at the Mac
    /// (nil: this Mac's Omni is too old to offer it).
    var approveFromMac: Bool?

    func setApproveFromMac(_ on: Bool) async {
        guard let api else { return }
        struct HookState: Codable { var enabled: Bool }
        approveFromMac = on
        do { approveFromMac = try await api.post("/api/push/approvals", ["enabled": on], as: HookState.self).enabled }
        catch { approveFromMac = !on; lastError = error.localizedDescription }
    }

    /// Hands the Apple Push key to the Mac, which keeps it if Apple accepts it. nil = it worked.
    func addPushKey(pem: String, keyId: String) async -> String? {
        guard let api else { return "Not connected to the Mac" }
        do { let r: PushStatus = try await api.post("/api/push/key", ["pem": pem, "keyId": keyId]); push = r; return nil }
        catch let e as APIError where e.status == 404 { return "The Mac's Omni server is restarting to add this. Try again in a minute." }
        catch { return error.localizedDescription }
    }

    func sendTestNotification() async -> String? {
        guard let api else { return "Not connected" }
        do { let r: PushStatus = try await api.post("/api/push/test"); push = r; return nil }
        catch { return error.localizedDescription }
    }

    // MARK: delete / rename

    func deleteChat(_ id: String) async {
        sessions.removeAll { $0.id == id }
        if let api { let _: [String: Bool]? = try? await api.post("/api/sessions/delete", ["id": id]) }
        await refresh()
    }

    func restoreChat(_ id: String) async {
        deletedChats.removeAll { $0.id == id }
        if let api { let _: [String: Bool]? = try? await api.post("/api/sessions/delete", ["id": id, "restore": true]) }
        await refresh()
    }

    func loadDeleted() async {
        guard let api else { return }
        if let r: SessionsResponse = try? await api.get("/api/sessions?deleted=1") { deletedChats = r.sessions }
    }

    func renameChat(_ id: String, _ title: String) async {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let api, !t.isEmpty else { return }
        if let i = sessions.firstIndex(where: { $0.id == id }) { sessions[i].title = t }
        let _: [String: Bool]? = try? await api.post("/api/sessions/\(id)/rename", ["title": t])
        await refresh()
    }

    // MARK: app hub

    static let hubCacheFile = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("hub.json")

    /// Omni knows its own build for certain, so its row never says "Update" for a build that's already running.
    static func withOwnBuild(_ apps: [HubApp]) -> [HubApp] {
        guard let me = Bundle.main.bundleIdentifier, let mine = Bundle.main.infoDictionary?["CFBundleVersion"] as? String else { return apps }
        return apps.map { a in
            guard a.id == me, a.status == "update" || a.status == "unknown" || a.status == "missing",
                  mine.compare(a.build, options: .numeric) != .orderedAscending else { return a }
            var b = a
            b.status = mine == a.build ? "current" : "newer"
            b.installed = .init(build: mine, version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, at: Date().timeIntervalSince1970 * 1000, source: "app")
            return b
        }
    }

    /// `phone`: ask the iPhone what's installed right now (done each time Omni opens, so updates show at once).
    func loadApps(fresh: Bool = false, phone: Bool = false) async {
        guard let api else { return }
        do {
            let r: HubList = try await api.get(fresh ? "/api/apps?fresh=1" : phone ? "/api/apps?phone=1" : "/api/apps")
            hubApps = Self.withOwnBuild(r.apps)
            hubArchived = r.archived ?? []
            hubPhone = r.phone
            hubError = nil
            if let d = try? JSONEncoder().encode(r) { try? d.write(to: Self.hubCacheFile, options: .atomic) }
            IconCache.shared.prefetch((r.apps + (r.archived ?? [])).compactMap { a in iconURL(a).map { (a.id + "-" + a.build, $0) } }, token: api.token)
        } catch let e as APIError where e.status == 404 {
            hubError = "The Mac's Omni server needs a restart to turn on the app hub."
        } catch {
            if hubApps.isEmpty { hubError = error.localizedDescription }
        }
        hubLoaded = true
    }

    /// Mark an app as installed (or not) by hand, for apps put on the phone some other way.
    func markInstalled(_ a: HubApp, _ installed: Bool) async {
        guard let api else { return }
        let _: [String: Bool]? = try? await api.post("/api/apps/\(a.id)/installed", ["installed": installed])
        await loadApps()
    }

    // MARK: assistants

    func loadAssistants() async {
        guard let api else { return }
        do {
            let r: AssistantList = try await api.get("/api/assistants")
            assistants = r.assistants
            assistantsError = nil
            // Renamed, or removed on another device.
            if let d = defaultAssistant, d != assistants.first(where: { $0.id == d.id }) {
                defaultAssistant = assistants.first { $0.id == d.id }
            }
        } catch let e as APIError where e.status == 404 {
            assistantsError = "The Mac's Omni server needs a restart to turn on Assistants."
        } catch {
            if assistants.isEmpty { assistantsError = error.localizedDescription }
        }
        assistantsLoaded = true
    }

    /// Adds or updates an assistant. Returns an error message, or nil when saved.
    func saveAssistant(_ fields: [String: Any]) async -> String? {
        guard let api else { return "Not connected" }
        do {
            let _: [String: String] = try await api.post("/api/assistants", fields)
            await loadAssistants()
            return nil
        } catch { return error.localizedDescription }
    }

    func deleteAssistant(_ a: AssistantInfo) async {
        assistants.removeAll { $0.id == a.id }
        if defaultAssistant?.id == a.id { defaultAssistant = nil }
        guard let api else { return }
        let _: [String: Bool]? = try? await api.post("/api/assistants/\(a.id)/delete")
        await loadAssistants()
    }

    func assistant(_ id: String) -> AssistantInfo? {
        assistants.first { $0.id == id } ?? (defaultAssistant?.id == id ? defaultAssistant : nil)
    }

    /// Press-and-hold reordering in the Assistants list; the order is saved on the Mac.
    func moveAssistants(from: IndexSet, to: Int) {
        assistants.move(fromOffsets: from, toOffset: to)
        let ids = assistants.map(\.id)
        guard let api else { return }
        Task { let _: [String: Bool]? = try? await api.post("/api/assistants/order", ["ids": ids]) }
    }

    /// Moves an app to the Archived list at the bottom of Apps (its build stays on the Mac), or brings it back.
    func archiveApp(_ a: HubApp, restore: Bool = false) async {
        if restore {
            hubArchived.removeAll { $0.id == a.id }
        } else {
            if let x = hubApps.first(where: { $0.id == a.id }) { var y = x; y.archived = "archived"; hubArchived.insert(y, at: 0) }
            hubApps.removeAll { $0.id == a.id }
        }
        guard let api else { return }
        let _: [String: Bool]? = try? await api.post("/api/apps/\(a.id)/archive", ["restore": restore])
        await loadApps()
    }

    func iconURL(_ a: HubApp) -> URL? {
        guard let p = a.icon else { return nil }
        return URL(string: p, relativeTo: URL(string: baseURL))
    }

    /// Called on every key. The sidebar shows drafts and they're written to disk, so both wait for a pause in typing;
    /// emptying the box (sending) counts at once.
    func setDraft(_ id: String, _ text: String) {
        let keep = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        newDrafts[id] = .some(keep)
        draftSave?.cancel()
        guard keep != nil else { return saveDrafts() }
        draftSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { self?.saveDrafts() }
        }
    }

    /// What was left in a box, including what hasn't been saved yet.
    func draft(_ id: String) -> String? {
        if let d = newDrafts[id] { return d }
        return drafts[id]
    }

    func saveDrafts() {
        draftSave?.cancel(); draftSave = nil
        var all = drafts
        for (id, t) in newDrafts { all[id] = t }
        newDrafts = [:]
        guard all != drafts else { return }
        drafts = all
        UserDefaults.standard.set(all, forKey: "drafts")
    }

    func markSeen(_ id: String) {
        seen[id] = Date().timeIntervalSince1970 * 1000
        markedUnread.remove(id)
        saveSeen()
    }

    func markUnread(_ id: String) {
        markedUnread.insert(id)
        saveSeen()
    }

    func markAllSeen() {
        let now = Date().timeIntervalSince1970 * 1000
        for s in sessions { seen[s.id] = now }
        markedUnread = []
        saveSeen()
    }

    private func saveSeen() {
        UserDefaults.standard.set(seen, forKey: "seen")
        UserDefaults.standard.set(Array(markedUnread), forKey: "markedUnread")
    }

    /// First time on this version: count everything as read, so the list doesn't open with every chat unread.
    private func settleSeen() {
        let ids = Set(sessions.map(\.id))
        if !UserDefaults.standard.bool(forKey: "seenReady") {
            for s in sessions where seen[s.id] == nil { seen[s.id] = s.finishedAt }
            UserDefaults.standard.set(true, forKey: "seenReady")
        }
        seen = seen.filter { ids.contains($0.key) }
        markedUnread = markedUnread.filter { ids.contains($0) }
        saveSeen()
    }
}

#if targetEnvironment(macCatalyst)
// MARK: - Mac: this Mac as the host

struct HostSignIn { var address: String?; var ip: String?; var password: String?; var hasPassword: Bool }
struct HostDevice: Identifiable { let id: String; let name: String; let how: String?; let lastSeen: Date? }

extension AppModel {
    private static var hostDataDir: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/Omni Connect")
    }

    /// Omni Connect (the host: the background server plus its menu-bar settings), inside this app or installed.
    static var hostApp: URL? {
        let fm = FileManager.default
        let candidates = [Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LoginItems/Omni Connect.app"),
                          URL(fileURLWithPath: "/Applications/Omni Connect.app")]
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    /// The host's own key and port, readable only on this Mac.
    private static func hostConfig() -> (token: String, port: Int)? {
        guard let d = try? Data(contentsOf: hostDataDir.appendingPathComponent("config.json")),
              let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let t = j["token"] as? String else { return nil }
        return (t, (j["port"] as? Int) ?? 8790)
    }

    /// Opens Omni Connect, which installs and starts the background server (and shows its settings).
    static func openHostApp() -> Bool {
        guard let url = hostApp,
              let ws = (NSClassFromString("NSWorkspace") as? NSObject.Type)?.value(forKey: "sharedWorkspace") as? NSObject
        else { return false }
        _ = ws.perform(NSSelectorFromString("openURL:"), with: url)
        return true
    }

    /// Signed in to the server on this same Mac (this Mac is the host).
    var isThisMacHost: Bool {
        guard let h = URL(string: baseURL)?.host else { return false }
        return h == "127.0.0.1" || h == "localhost" || h == "::1"
    }

    /// What another device types to sign in to this Mac: its Tailscale name and IP, and the password if this
    /// Mac knows it. Asked of the server's Mac-only admin route, with the key only this Mac can read.
    func hostSignIn() async -> HostSignIn? {
        guard let c = Self.hostConfig(),
              let url = URL(string: "http://127.0.0.1:\(c.port)/api/admin/status") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue(c.token, forHTTPHeaderField: "x-token")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let ts = j["tailscale"] as? [String: Any]
        return HostSignIn(address: j["address"] as? String, ip: ts?["ip"] as? String,
                          password: j["password"] as? String, hasPassword: j["hasPassword"] as? Bool ?? false)
    }

    /// Calls one of the host server's Mac-only admin routes (loopback, with the master key only this Mac can read).
    private func hostAdmin(_ path: String, post: Bool = false) async -> [String: Any]? {
        guard let c = Self.hostConfig(), let url = URL(string: "http://127.0.0.1:\(c.port)" + path) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        if post { req.httpMethod = "POST" }
        req.setValue(c.token, forHTTPHeaderField: "x-token")
        guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// A fresh one-time code (and the link its QR holds) for adding a phone or laptop.
    func newPairCode() async -> (code: String, link: String, expires: Date)? {
        guard let j = await hostAdmin("/api/admin/pair-code", post: true),
              let code = j["code"] as? String, let link = j["link"] as? String else { return nil }
        let exp = (j["expiresAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date().addingTimeInterval(300)
        return (code, link, exp)
    }

    /// Every phone and laptop signed in to this Mac.
    func hostDevices() async -> [HostDevice]? {
        guard let j = await hostAdmin("/api/admin/status"), let list = j["devices"] as? [[String: Any]] else { return nil }
        return list.compactMap { d in
            guard let id = d["id"] as? String else { return nil }
            return HostDevice(id: id, name: d["name"] as? String ?? "A device", how: d["how"] as? String,
                              lastSeen: (d["lastSeen"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) })
        }
    }

    func revokeDevice(_ id: String) async { _ = await hostAdmin("/api/admin/devices/\(id)/revoke", post: true) }

    /// What this app calls itself when it signs in (so Connections can mark it "This Mac").
    static var thisDeviceName: String {
        // The Mac's own name (as in System Settings › General › About), not its network host name, which
        // changes with the network ("mac.lan").
        let prefs = NSDictionary(contentsOfFile: "/Library/Preferences/SystemConfiguration/preferences.plist")
        let system = (prefs?["System"] as? [String: Any])?["System"] as? [String: Any]
        let n = system?["ComputerName"] as? String ?? UIDevice.current.name
        let name = n.isEmpty || ["mac", "ipad", "iphone"].contains(n.lowercased())
            ? (ProcessInfo.processInfo.hostName.components(separatedBy: ".").first ?? "Mac") : n
        return "Mac (" + name + ")"
    }

    /// The name this app signed in with, if it remembers (older sign-ins fall back to `thisDeviceName`).
    static var signedInDeviceName: String { UserDefaults.standard.string(forKey: "signedInDeviceName") ?? thisDeviceName }

    /// Sets the password other devices sign in with. Returns an error to show, or nil.
    func setHostPassword(_ pw: String) async -> String? {
        guard let c = Self.hostConfig(),
              let url = URL(string: "http://127.0.0.1:\(c.port)/api/admin/password") else { return "Omni Connect isn't running on this Mac." }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue(c.token, forHTTPHeaderField: "x-token")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["password": pw])
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return "Couldn't reach Omni Connect." }
        if (resp as? HTTPURLResponse)?.statusCode == 200 { return nil }
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? String ?? "That didn't save."
    }

    /// Use this Mac as the host: start Omni's server here if it isn't running, then sign in to it directly.
    func useThisMac() async -> String? {
        var cfg = Self.hostConfig()
        var up = false
        if let c = cfg { up = await Self.hello("http://127.0.0.1:\(c.port)") != nil }
        if !up {
            guard Self.openHostApp() else {
                return "Omni Connect isn't on this Mac. Put Omni Connect in Applications, open it once, then try again."
            }
            for _ in 0..<45 {
                try? await Task.sleep(for: .seconds(1))
                cfg = Self.hostConfig()
                if let c = cfg, await Self.hello("http://127.0.0.1:\(c.port)") != nil { up = true; break }
            }
        }
        guard up, let c = cfg else { return "Omni Connect didn't start. Open it from Applications and check its window." }
        // A one-time code from the host (only this Mac may ask for one), traded for this app's own key.
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(c.port)/api/admin/pair-code")!, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue(c.token, forHTTPHeaderField: "x-token")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let code = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["code"] as? String
        else { return "Couldn't get a sign-in code from Omni Connect." }
        let err = await signIn(base: "http://127.0.0.1:\(c.port)", code: code)
        if err == nil { UserDefaults.standard.set(true, forKey: "macIsHost"); hostName = "This Mac" }
        return err
    }
}
#endif
