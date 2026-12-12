import SwiftUI

// Sub-agents a chat started (Claude's Agent tool, Codex and Forge's spawned agents): a row for each in the chat,
// like the Claude app's agent cards, that opens the agent's own transcript (read only, live while it runs).
// Also the chat's quiet "Waiting on 3 agents" line for when the main agent is done and only they still work.

/// Background work a chat waits on: agents, and tasks (background commands).
struct BackgroundWork: Codable, Hashable {
    var agents: Int?
    var tasks: Int?

    /// "Waiting on 3 agents", "Waiting on 1 agent and 2 tasks".
    var label: String {
        func n(_ k: Int, _ one: String) -> String { "\(k) \(one)\(k == 1 ? "" : "s")" }
        let parts = [(agents ?? 0) > 0 ? n(agents!, "agent") : nil, (tasks ?? 0) > 0 ? n(tasks!, "task") : nil].compactMap { $0 }
        return parts.isEmpty ? "Waiting on background work" : "Waiting on " + parts.joined(separator: " and ")
    }
}

/// One sub-agent, as the Mac reports it.
struct SubAgent: Codable, Hashable, Identifiable {
    var id: String            // the Agent call (Claude) or the agent's thread (Codex, Forge); the chat item's id
    var agentId: String?      // what its transcript is found by (known once it has started)
    var description: String?
    var type: String?         // "Explore", "general-purpose", "web-fetch"…
    var background: Bool?
    var state: String?        // "running", "done", "failed", "stopped"
    var startedAt: Double?    // ms
    var endedAt: Double?
    var summary: String?      // the first line of its report
    var toolUses: Int?
    var last: String?         // the tool it used last, while it runs
    var report: String?       // its whole report (only on its own page)

    var running: Bool { state == "running" }
    var title: String { (description?.isEmpty == false ? description! : "Agent") }
    /// "general-purpose" -> "General purpose", "web-fetch" -> "Web fetch".
    var typeLabel: String {
        let t = (type ?? "agent").replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        return t.prefix(1).uppercased() + t.dropFirst()
    }
    /// How long it ran (or has been running).
    func elapsed(now: Date = Date()) -> String? {
        guard let s = startedAt, s > 0 else { return nil }
        let end = running ? now.timeIntervalSince1970 * 1000 : (endedAt ?? 0)
        guard end > 0 else { return nil }
        let secs = Int(max(0, end - s) / 1000)
        if secs < 60 { return "\(secs)s" }
        if secs < 3600 { return "\(secs / 60)m \(secs % 60)s" }
        return "\(secs / 3600)h \(secs % 3600 / 60)m"
    }
    /// The line under its name: what it's up to while it runs, else how it ended.
    var detail: String {
        var bits = [typeLabel]
        switch state {
        case "running":
            if let l = last { bits.append(activityText(l)) }
            if let n = toolUses, n > 0 { bits.append("\(n) step\(n == 1 ? "" : "s")") }
        case "failed": bits.append("Failed")
        case "stopped": bits.append("Stopped")
        default: if let n = toolUses, n > 0 { bits.append("\(n) step\(n == 1 ? "" : "s")") }
        }
        return bits.joined(separator: " · ")
    }
}

struct AgentsEvent: Codable { var id: String; var agents: [SubAgent] }

struct AgentTranscriptResponse: Codable {
    var agent: SubAgent?
    var items: [Item]
    var total: Int?
    var offset: Int?
    var stream: String?
    var agents: [SubAgent]?
}

/// Spinner while it runs, a check when it's done, an x when it failed or was stopped.
struct AgentStateMark: View {
    let state: String?

    var body: some View {
        switch state {
        case "running": Spinner(size: 14)
        case "done": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Done")
        case "failed": Image(systemName: "xmark.circle.fill").foregroundStyle(.red).accessibilityLabel("Failed")
        case "stopped": Image(systemName: "xmark.circle").foregroundStyle(.secondary).accessibilityLabel("Stopped")
        default: Image(systemName: "circle.dashed").foregroundStyle(.secondary)
        }
    }
}

/// A sub-agent's row in the chat. Tap it to read its own transcript.
struct SubagentRow: View {
    let item: Item
    let agent: SubAgent?
    let chatId: String
    @Environment(AppModel.self) private var app
    @State private var open = false

    private var shown: SubAgent { agent ?? SubAgent(id: item.toolId ?? "", description: item.summary, state: nil) }

    var body: some View {
        let a = shown
        Button { open = true } label: {
            HStack(alignment: .top, spacing: 10) {
                AgentStateMark(state: a.state).font(.system(size: 15)).frame(width: 18, height: 18)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(a.title).font(.subheadline.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                        Spacer(minLength: 4)
                        // Ticks along while it runs.
                        TimelineView(.periodic(from: .now, by: 1)) { t in
                            Text(a.elapsed(now: t.date) ?? "").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    Text(a.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if !a.running, let s = a.summary, !s.isEmpty {
                        Text(s).font(.caption).foregroundStyle(.primary.opacity(0.8)).lineLimit(2)
                    }
                }
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary).padding(.top, 3)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Color(.secondarySystemBackground).opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.quaternary))
        .disabled(a.agentId == nil)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows what this agent did")
        .sheet(isPresented: $open) {
            if let aid = a.agentId { SubagentSheet(chatId: chatId, agentId: aid, initial: a).environment(app) }
        }
    }
}

/// The chat's quiet status line while only its background work runs: no spinner, since it isn't thinking.
/// With agents among that work, tapping it lists them (what each is doing, and for how long); picking one
/// opens its transcript, as its row in the chat does.
struct BackgroundStatusRow: View {
    let text: String
    var agents: [SubAgent] = []
    var open: (SubAgent) -> Void = { _ in }

    var body: some View {
        if agents.isEmpty {
            line(menu: false)
        } else {
            Menu {
                Section("Still working") {
                    ForEach(agents) { a in
                        Button { open(a) } label: {
                            Text(a.title)
                            Text(a.menuDetail())
                        }
                        .disabled(a.agentId == nil)
                    }
                }
            } label: {
                line(menu: true)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .accessibilityHint("Lists the agents still working")
        }
    }

    /// One line, the same height either way (a menu's label is laid out like the plain line).
    private func line(menu: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "hourglass").font(.footnote).foregroundStyle(.secondary)
            Text(text).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            if menu {
                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .padding(.top, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

extension SubAgent {
    /// Its line in the status menu: what it's doing now, and how long it has been at it.
    func menuDetail(now: Date = Date()) -> String {
        [last.map(activityText) ?? "Working", elapsed(now: now)].compactMap { $0 }.joined(separator: " · ")
    }
}

extension ChatModel {
    /// The chat's sub-agents still at work, in the order they started.
    var runningAgents: [SubAgent] {
        agents.values.filter(\.running).sorted { ($0.startedAt ?? 0, $0.id) < ($1.startedAt ?? 0, $1.id) }
    }
}

// MARK: - An agent's own transcript

@Observable
@MainActor
final class SubagentModel {
    let chatId: String
    let agentId: String
    let app: AppModel
    var agent: SubAgent?
    var items: [Item] = []
    var offset = 0
    var rows: [Item] = []
    var toolResults: [String: Item] = [:]
    var toolItems: [String: Item] = [:]
    var nested: [String: SubAgent] = [:]   // agents this agent started
    var loading = true
    var error: String?
    var bump = 0
    private var stream: String?
    private var task: Task<Void, Never>?

    init(chatId: String, agentId: String, app: AppModel, initial: SubAgent?) {
        self.chatId = chatId; self.agentId = agentId; self.app = app; self.agent = initial
    }

    private var path: String { "/api/sessions/\(chatId)/agents/\(agentId)" }

    func load() async {
        guard let api = app.api else { return }
        do {
            let r: AgentTranscriptResponse = try await api.get(path + "?limit=400")
            if let a = r.agent { agent = a }
            stream = r.stream
            offset = r.offset ?? 0
            items = r.items
            nested = Dictionary((r.agents ?? []).map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            rebuild()
            error = nil
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            self.error = error.localizedDescription
        }
        loading = false
        bump += 1
    }

    func start() {
        task?.cancel()
        task = Task { [weak self] in
            await self?.load()
            var delay: UInt64 = 1
            while !Task.isCancelled {
                guard let self, let api = self.app.api else { return }
                do {
                    for try await (event, data) in api.events(session: self.chatId, agent: self.agentId) {
                        delay = 1
                        self.handle(event, data)
                    }
                } catch {}
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                delay = min(delay * 2, 10)
                await self.load()
            }
        }
    }

    func stop() { task?.cancel(); task = nil }

    private func handle(_ event: String, _ data: Data) {
        let dec = JSONDecoder()
        switch event {
        case "transcript":
            guard let d = try? dec.decode(TranscriptEvent.self, from: data), d.id == stream else { return }
            let rel = d.from - offset
            if rel >= 0 && rel <= items.count {
                items.replaceSubrange(rel..., with: d.items)
                rebuild()
                bump += 1
            } else {
                Task { await load() }
            }
        case "agents":
            guard let d = try? dec.decode(AgentsEvent.self, from: data) else { return }
            if d.id == chatId, let a = d.agents.first(where: { $0.agentId == agentId }) {
                let report = agent?.report
                agent = a
                if agent?.report == nil { agent?.report = report }
                // It just finished: its report is on the Mac now.
                if !a.running, report == nil { Task { await load() } }
            } else if d.id == stream {
                nested = Dictionary(d.agents.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            }
        default: break
        }
    }

    /// Same rows as the chat: each run of tool steps is one "Ran 3 commands ›" line (unless tool steps are shown).
    private func rebuild() {
        var r: [Item] = [], res: [String: Item] = [:], byId: [String: Item] = [:], run: [Item] = []
        let tools = app.showTools
        func closeRun() {
            guard let first = run.first else { return }
            var g = Item(kind: "toolgroup")
            g.localId = first.localId
            g.text = toolGroupLabel(run.map { $0.name })
            g.summary = run.compactMap(\.toolId).joined(separator: "\n")
            r.append(g)
            run = []
        }
        for it in items {
            if it.kind == "tool_result" { if let t = it.toolUseId { res[t] = it } }
            else if it.kind == "tool" {
                if let t = it.toolId { byId[t] = it }
                if tools { r.append(it) } else { run.append(it) }
            } else { closeRun(); r.append(it) }
        }
        closeRun()
        rows = r; toolResults = res; toolItems = byId
    }
}

/// An agent's transcript: what it was asked, each step it took, and its report. Read only.
struct SubagentSheet: View {
    let chatId: String
    let agentId: String
    let initial: SubAgent?
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var model: SubagentModel?

    var body: some View {
        NavigationStack {
            Group {
                if let model { SubagentTranscript(model: model, chatId: chatId) } else { ProgressView() }
            }
            .environment(\.chatTypography, ChatTypography(app: appForId(chatId)))
            .navigationTitle(model?.agent?.title ?? initial?.title ?? "Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task {
            if model == nil {
                let m = SubagentModel(chatId: chatId, agentId: agentId, app: app, initial: initial)
                model = m
                m.start()
            }
        }
        .onDisappear { model?.stop() }
    }
}

private struct SubagentTranscript: View {
    @Bindable var model: SubagentModel
    let chatId: String
    @State private var position = ScrollPosition(edge: .top)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let a = model.agent { header(a) }
                if let e = model.error {
                    Text(e).font(.footnote).foregroundStyle(.secondary)
                }
                if model.loading && model.rows.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 30)
                }
                if model.offset > 0 {
                    Text("Earlier steps aren't shown.").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                }
                ForEach(model.rows) { item in
                    if item.kind == "toolgroup" {
                        ToolGroupRow(label: item.text ?? "",
                                     steps: (item.summary ?? "").split(separator: "\n").compactMap { model.toolItems[String($0)] },
                                     results: model.toolResults)
                    } else if item.kind == "agent" {
                        SubagentRow(item: item, agent: item.toolId.flatMap { model.nested[$0] }, chatId: chatId)
                    } else {
                        MessageRow(item: item, result: item.toolId.flatMap { model.toolResults[$0] })
                    }
                }
                if model.agent?.running == true {
                    HStack(spacing: 8) {
                        Spinner(size: 14)
                        Text(model.agent?.last.map { "\(activityText($0))…" } ?? "Working…").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let r = extraReport {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Report").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                        MarkdownView(text: r)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                Color.clear.frame(height: 1).id("bottom")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .readingColumn()
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
    }

    /// The agent's report, unless its transcript already ends with it (its last message usually is the report).
    private var extraReport: String? {
        guard let a = model.agent, !a.running, let r = a.report, !r.isEmpty else { return nil }
        func squash(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let last = squash(model.rows.last { $0.kind == "assistant" }?.text ?? "")
        return !last.isEmpty && last.contains(squash(r)) ? nil : r
    }

    private func header(_ a: SubAgent) -> some View {
        HStack(alignment: .top, spacing: 10) {
            AgentStateMark(state: a.state).font(.system(size: 17)).frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(stateText(a)).font(.subheadline.weight(.semibold))
                TimelineView(.periodic(from: .now, by: 1)) { t in
                    Text([a.typeLabel, a.background == true ? "Background" : nil, a.elapsed(now: t.date)].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.bottom, 2)
    }

    private func stateText(_ a: SubAgent) -> String {
        switch a.state {
        case "running": "Working"
        case "done": "Done"
        case "failed": "Failed"
        case "stopped": "Stopped"
        default: "Agent"
        }
    }
}
