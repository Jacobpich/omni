import Foundation
import SwiftUI
import UIKit

struct PendingImage: Identifiable {
    let id = UUID()
    let preview: UIImage
    let base64: String
    /// For a video: a smaller copy to send to the Mac, how long it runs, and a few stills (JPEG, base64)
    /// that go along as pictures so Claude can see what's in it.
    var video: URL? = nil
    var seconds: Double = 0
    var stills: [String] = []
}

@Observable
@MainActor
final class ChatModel {
    let id: String
    let app: AppModel

    var summary: ChatSummary?
    private var items: [Item] = []        // loaded part of the transcript, from `offset` on
    var rows: [Item] = []                 // what's shown (tool results are folded into their tool row)
    var echoes: [Item] = []               // messages we sent that the Mac hasn't recorded yet, shown after the rows
    var toolResults: [String: Item] = [:]
    var toolItems: [String: Item] = [:]   // every tool step by its id, for the "Ran 3 commands ›" rows
    var offset = 0                        // index of the first loaded item in the full transcript
    var count: Int { items.count }
    var partial = ""
    var runnerState: String?
    var shared = false                    // runs in a shared service (none of the current apps do)
    var permissionMode: String?
    var model: String?
    /// The model picked for this chat (the model button under the message box, or the ⋯ menu); sent with each
    /// message so the next reply uses it. The Mac keeps it for the chat too.
    var chosenModel: String? {
        didSet { Self.keepChosenModel(chosenModel, for: id) }
    }
    static func keepChosenModel(_ model: String?, for id: String) {
        UserDefaults.standard.set(model, forKey: "chatModel." + id)
    }
    /// The model the next reply uses, as far as the phone knows: the one picked, else the one it runs on.
    var currentModel: String? { [chosenModel, model, summary?.model].compactMap { $0 }.first { !$0.isEmpty } }
    /// The effort it runs at here, the one picked beside the model, and Claude Code's Ultracode switch.
    var effort: String?
    var chosenEffort: String?
    var ultracode = false
    var currentEffort: String? { chosenEffort ?? effort ?? summary?.effort }
    var loading = true
    var sending = false
    var notice: String?
    var noticeCanFork = false
    var bump = 0                          // changes whenever content grows; drives auto-scroll
    var activity: String?                 // what it's doing right now, in plain words ("Reading files")
    var sentImages: [String: [UIImage]] = [:]   // photos sent from here, by message text, to show in the bubble
    /// What you'll probably say next, guessed when a reply finishes; gray in the empty message box, swipe right to use it.
    var suggestion: String?
    /// Messages sent while the chat was working on the Mac; they go out when it's done (kept on the Mac).
    var waiting: [WaitingMessage] = []
    /// The chat's sub-agents by their row's id, and what it waits on once the main agent is done.
    var agents: [String: SubAgent] = [:]
    var background: BackgroundWork?
    /// "Waiting on 3 agents" while only background work runs (in this phone's run, or on the Mac): not thinking.
    var waitingOn: String? {
        if runnerState == "background" { return (background ?? BackgroundWork()).label }
        if runnerState == nil, live?.status == "background" { return (live?.background ?? BackgroundWork()).label }
        return nil
    }

    /// Compacting the conversation: in this phone's run (from its state), else on the Mac (from the list).
    var runnerCompacting = false
    var compacting: Bool { runnerState != nil ? runnerCompacting : live?.compacting == true }

    private var streamTask: Task<Void, Never>?
    private var reloadTask: Task<Void, Never>?
    private var suggestTask: Task<Void, Never>?

    init(id: String, app: AppModel) {
        self.id = id
        self.chosenModel = UserDefaults.standard.string(forKey: "chatModel." + id)
        self.app = app
        self.summary = app.session(id)
    }

    /// "claude", "codex" or "forge".
    var appId: String { summary?.app ?? appForId(id) }
    var appTitle: String { appName(appId) }
    var working: Bool { ["running", "starting", "needs_you"].contains(runnerState ?? "") }
    /// The chat's live state from the list (kept fresh), else from when it was opened.
    var live: LiveState? { app.session(id)?.live ?? summary?.live }
    var macWorking: Bool { runnerState == nil && ["running", "starting"].contains(live?.status ?? "") && live?.owner != "remote" }
    /// This phone holds the chat open (Claude and Codex), so it can be handed back to the Mac.
    var held: Bool { runnerState != nil && !shared }

    // MARK: loading

    func start() {
        Task { await load() }
        connect()
    }

    func stop() {
        streamTask?.cancel(); streamTask = nil
    }

    func load(limit: Int = 300) async {
        guard let api = app.api else { return }
        do {
            let r: TranscriptResponse = try await api.get("/api/sessions/\(id)?limit=\(limit)")
            if let s = r.session { summary = s }
            // Picked on another device or the web page: the Mac's copy is the latest.
            if let m = r.session?.chosenModel, !m.isEmpty, m != chosenModel { chosenModel = m }
            if let s = r.session { chosenEffort = s.chosenEffort; ultracode = s.ultracode == true }
            offset = r.offset ?? 0
            setItems(r.items)
            waiting = r.waiting ?? []
            agents = Dictionary((r.agents ?? []).map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            if let run = r.runner {
                runnerState = run.state
                shared = run.shared == true
                permissionMode = run.permissionMode
                model = run.model
                effort = run.effort
                partial = run.partial ?? ""
                background = run.background
                runnerCompacting = run.compacting == true
            } else {
                runnerState = nil
                runnerCompacting = false
            }
            loading = false
            bump += 1
            scheduleSuggestion()
        } catch {
            loading = false
            // A load cut off by a newer one (or by leaving the chat) isn't worth showing.
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            notice = error.localizedDescription
        }
    }

    func loadEarlier() async {
        await load(limit: offset + count + 300)
    }

    private func setItems(_ new: [Item]) {
        items = new
        rebuild()
    }

    /// Rows and tool results come from `items`; unchanged items keep their identity, so only changed rows redraw.
    /// Tool steps are left out unless Settings says to show them.
    /// The Mac's copy of a message we sent: the same text (a video adds where it was put), or pictures alone.
    static func isCopy(_ real: Item, of echo: Item) -> Bool {
        guard real.kind == "user" else { return false }
        let mine = (echo.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if mine.isEmpty { return (real.images ?? 0) > 0 }
        return (real.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(mine)
    }

    func rebuild() {
        var r: [Item] = [], res: [String: Item] = [:], byId: [String: Item] = [:]
        r.reserveCapacity(items.count)
        let tools = app.showTools
        // Like Claude: each run of tool steps between messages becomes one quiet "Ran 3 commands ›" row.
        var run: [Item] = []
        func closeRun() {
            guard let first = run.first else { return }
            var g = Item(kind: "toolgroup")
            g.localId = first.localId                       // stable identity, so the row doesn't redraw
            g.text = toolGroupLabel(run.map { $0.name })
            g.summary = run.compactMap(\.toolId).joined(separator: "\n")
            r.append(g)
            run = []
        }
        for it in items {
            if it.kind == "tool_result" {
                if let t = it.toolUseId { res[t] = it }
            } else if it.kind == "tool" {
                if let t = it.toolId { byId[t] = it }
                if tools { r.append(it) } else { run.append(it) }
            } else {
                closeRun()
                r.append(it)
            }
        }
        closeRun()
        // Our messages the Mac hasn't recorded yet show after the reply being written, where they'll land.
        var tail: [Item] = []
        while let last = r.last, last.echo { tail.insert(r.removeLast(), at: 0) }
        rows = r
        echoes = tail
        toolResults = res
        toolItems = byId
        // The last step, if it's a tool still going, says what it's up to.
        if let last = items.last(where: { $0.kind != "tool_result" && !$0.echo }), last.kind == "tool",
           let tid = last.toolId, res[tid] == nil {
            activity = activityText(last.name)
        } else {
            activity = nil
        }
    }

    /// Asks the Mac for Claude Code's guess at your next message once a reply has finished (the Mac keeps the latest one).
    func scheduleSuggestion(after delay: Double = 0.4) {
        suggestTask?.cancel()
        // Only Claude Code hands these over (Codex and Forge don't), for chats Omni has run.
        guard app.api != nil, isClaudeApp(appId), !working, !macWorking, items.last?.kind == "assistant" else { return }
        suggestTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, let api = self.app.api else { return }
            let r: SuggestionResponse? = try? await api.get("/api/sessions/\(self.id)/suggestion")
            guard !Task.isCancelled, !self.working, self.items.last?.kind == "assistant" else { return }
            // Nothing back leaves one that came as an event: it's cleared as soon as you (or the Mac) send again.
            let t = r?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !t.isEmpty { self.suggestion = t }
        }
    }

    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            await self?.load(limit: max(300, (self?.count ?? 0) + 20))
        }
    }

    // MARK: live updates

    func connect() {
        streamTask?.cancel()
        guard let api = app.api else { return }
        streamTask = Task { [weak self] in
            var delay: UInt64 = 1
            while !Task.isCancelled {
                do {
                    for try await (event, data) in api.events(session: self?.id) {
                        delay = 1
                        self?.handle(event, data)
                    }
                } catch {}
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                delay = min(delay * 2, 10)
                await self?.load(limit: max(300, (self?.count ?? 0) + 20))
            }
        }
    }

    private func handle(_ event: String, _ data: Data) {
        let dec = JSONDecoder()
        switch event {
        case "transcript":
            guard let d = try? dec.decode(TranscriptEvent.self, from: data), d.id == id else { return }
            // `from` is the first item that changed; everything from there on is replaced,
            // so tool rows update in place (running -> done) and our own echo of a sent message is swapped for the real one.
            let rel = d.from - offset
            if rel >= 0 && rel <= items.count {
                // A message sent mid-turn reaches the transcript only once Claude takes it in; until then it stays at the end.
                let kept = items[rel...].filter { e in e.echo && !d.items.contains { Self.isCopy($0, of: e) } }
                items.replaceSubrange(rel..., with: d.items + kept)
                rebuild()
                if d.items.contains(where: { $0.kind == "assistant" }) { partial = "" }
                if d.items.contains(where: { $0.kind == "user" }) { suggestion = nil }
                bump += 1
                scheduleSuggestion(after: 1.0)
            } else {
                scheduleReload()
            }
        case "partial":
            // The same text again isn't new output: older Macs send an empty one for every step a sub-agent takes,
            // which made the chat jump while it waited on its agents.
            guard let d = try? dec.decode(PartialEvent.self, from: data), d.id == id, d.text != partial else { return }
            partial = d.text
            bump += 1
        case "state":
            guard let d = try? dec.decode(StateEvent.self, from: data), d.id == id else { return }
            runnerState = d.state == "closed" ? nil : d.state
            if working { suggestTask?.cancel(); suggestion = nil } else { scheduleSuggestion() }
            // The turn is over, so the Mac has every message we sent: settle any we still show on what it has.
            if !working && items.contains(where: \.echo) { scheduleReload() }
            if d.state == "closed" { shared = false }
            if let m = d.model { model = m }
            if let e = d.effort { effort = e }
            if let p = d.permissionMode { permissionMode = p }
            background = d.background
            runnerCompacting = d.compacting == true && d.state != "closed"
            if d.state == "closed" { Task { await app.refresh(); summary = app.session(id) } }
        case "result":
            guard let d = try? dec.decode(ResultEvent.self, from: data), d.id == id else { return }
            if d.isError == true, let t = d.text { notice = "\(appTitle) stopped: \(t)" }
            partial = ""
        case "error":
            guard let d = try? dec.decode(ErrorEvent.self, from: data), d.id == nil || d.id == id else { return }
            notice = d.message
            Task { await app.checkAuth() }
        case "waiting":
            guard let d = try? dec.decode(WaitingEvent.self, from: data), d.id == id else { return }
            withAnimation(.snappy) { waiting = d.items }
            bump += 1
        case "suggestion":
            guard let d = try? dec.decode(PartialEvent.self, from: data), d.id == id, !working else { return }
            let t = d.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { suggestion = t }
        case "agents":
            guard let d = try? dec.decode(AgentsEvent.self, from: data), d.id == id else { return }
            agents = Dictionary(d.agents.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        case "approval":
            if let a = try? dec.decode(Approval.self, from: data) { app.addApproval(a) }
        case "approval_done":
            if let d = try? dec.decode(ApprovalDone.self, from: data) { app.approvals[d.id] = nil }
        default: break
        }
    }

    // MARK: actions

    /// Returns the chat id to show afterwards (a copy gets a new id).
    func send(_ text: String, images: [PendingImage], fork: Bool = false, clientId: String) async -> String? {
        guard let api = app.api else { return nil }
        sending = true
        defer { sending = false }
        suggestTask?.cancel()
        suggestion = nil
        // Show the message right away; the Mac's copy replaces it when it arrives.
        var echo: UUID?
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !images.isEmpty { sentImages[key] = images.map(\.preview) }
        if !fork {
            var it = Item(kind: "user", text: text, images: images.isEmpty ? nil : images.count)
            it.pending = true
            it.echo = true
            echo = it.localId
            items.append(it)
            rebuild()
            bump += 1
        }
        func dropEcho() {
            if let e = echo, let i = items.firstIndex(where: { $0.localId == e }) { items.remove(at: i); rebuild() }
        }
        // Videos go to the Mac as files first; the message says where, and carries a few stills as pictures.
        let payload: (text: String, images: [[String: String]])
        do {
            payload = try await messagePayload(text, images, api: api)
        } catch {
            dropEcho()
            notice = "Couldn't send the video: \(error.localizedDescription)"
            noticeCanFork = false
            return nil
        }
        var body: [String: Any] = [
            "text": payload.text,
            "images": payload.images,
            "clientId": clientId,
            "takeover": true,
        ]
        if fork { body["fork"] = true }
        if let p = permissionMode ?? summary?.permissionMode { body["permissionMode"] = p }
        if let m = chosenModel, !m.isEmpty { body["model"] = m }
        if let e = chosenEffort { body["effort"] = e }
        do {
            let r: SendResponse = try await api.post("/api/sessions/\(id)/send", body)
            notice = nil
            if r.id != id { dropEcho(); return r.id }
            // Busy on the Mac: it waits there (shown below the chat) instead of as a sent message.
            if r.waiting == true {
                dropEcho()
                let mine: TranscriptResponse? = try? await api.get("/api/sessions/\(id)?limit=1")
                if let w = mine?.waiting { waiting = w }
                bump += 1
                return id
            }
            if let e = echo, let i = items.firstIndex(where: { $0.localId == e }) { items[i].pending = false; rebuild() }
            if runnerState == nil || runnerState == "idle" { runnerState = "running" }
            bump += 1
            return id
        } catch let e as APIError where e.status == 409 {
            dropEcho()
            notice = e.message
            noticeCanFork = true
            return nil
        } catch {
            dropEcho()
            notice = error.localizedDescription
            noticeCanFork = false
            return nil
        }
    }

    /// "now" stops the Mac's turn and sends what's waiting; "retry" tries a failed one again; "cancel" drops one.
    func waitingAction(_ action: String, qid: String? = nil) async {
        guard let api = app.api else { return }
        var body: [String: Any] = ["do": action]
        if let qid { body["qid"] = qid }
        do {
            let _: OKResponse = try await api.post("/api/sessions/\(id)/waiting", body)
        } catch {
            // Why it's still waiting (Codex still has the chat open on the Mac): the message stays queued, so
            // no "send as a separate copy" here.
            notice = error.localizedDescription
            noticeCanFork = false
        }
    }

    func interrupt() async {
        guard let api = app.api else { return }
        let _: OKResponse? = try? await api.post("/api/sessions/\(id)/interrupt")
    }

    /// Picks the model for this chat; it answers from the next message on. The Mac keeps the pick for the chat,
    /// so the web page and other devices use it too (an older Mac gets it with each message instead).
    func chooseModel(_ m: String) {
        guard !m.isEmpty else { return }
        chosenModel = m
        model = m
        guard let api = app.api else { return }
        Task { let _: OKResponse? = try? await api.post("/api/sessions/\(id)/model", ["model": m]) }
    }

    /// Picks how hard it thinks, and Ultracode: from the next message on, kept for the chat on the Mac.
    func chooseEffort(_ e: String) {
        chosenEffort = e
        postEffort(["effort": e])
    }
    func setUltracode(_ on: Bool) {
        ultracode = on
        postEffort(["ultracode": on])
    }
    private func postEffort(_ body: [String: Any]) {
        guard let api = app.api else { return }
        Task {
            do { let _: OKResponse = try await api.post("/api/sessions/\(id)/effort", body) }
            catch {
                notice = "Couldn't switch the effort: \(error.localizedDescription)"
                noticeCanFork = false
                await load()
            }
        }
    }

    func setMode(_ mode: String) async {
        permissionMode = mode
        // The Mac remembers it for this chat (it survives restarts), and switches a running chat right away.
        guard let api = app.api else { return }
        let _: OKResponse? = try? await api.post("/api/sessions/\(id)/mode", ["permissionMode": mode])
    }

    func release() async {
        guard let api = app.api else { return }
        let _: OKResponse? = try? await api.post("/api/sessions/\(id)/release")
        runnerState = nil
    }

    func rename(_ title: String) async {
        guard let api = app.api else { return }
        let _: OKResponse? = try? await api.post("/api/sessions/\(id)/rename", ["title": title])
        summary?.title = title
        await app.refresh()
    }
}

struct SuggestionResponse: Decodable { let text: String? }
