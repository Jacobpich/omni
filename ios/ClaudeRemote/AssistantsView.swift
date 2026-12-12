import SwiftUI

/// Every assistant in one place: Codex Dots and Claude Duet open in their own apps; chat assistants (the Mac's
/// local model, a friend's local-AI harness…) open right here and talk through the Mac.
struct AssistantsView: View {
    @Environment(AppModel.self) private var app
    @Binding var editing: AssistantInfo?
    @Binding var adding: Bool
    @State private var flash: String?

    var body: some View {
        List {
            ForEach(app.assistants) { a in
                Button { open(a) } label: { AssistantRow(a: a).contentShape(Rectangle()) }
                    .buttonStyle(RowPressStyle())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { Task { await app.deleteAssistant(a) } } label: { Label("Remove", systemImage: "trash.fill") }.tint(.red)
                        Button { editing = a } label: { Label("Edit", systemImage: "pencil") }.tint(.orange)
                    }
                    // (No long-press menu: press and hold is for moving the row.)
                    .swipeActions(edge: .leading) {
                        if let s = a.url, let u = URL(string: s) {
                            Button { UIApplication.shared.open(u) } label: { Label("Open in its app", systemImage: "arrow.up.right.square") }.tint(.blue)
                        }
                        Button { app.toggleDefault(a) } label: {
                            if app.defaultAssistant?.id == a.id { Label("Not default", systemImage: "star.slash.fill") }
                            else { Label("Default", systemImage: "star.fill") }
                        }
                        .tint(.indigo)
                    }
            }
            // Press and hold a row, then drag it up or down.
            .onMove { from, to in app.moveAssistants(from: from, to: to) }
            if app.assistantsLoaded && app.assistantsError == nil {
                #if !targetEnvironment(macCatalyst)   // on a Mac it's the top row of the sidebar
                Button { adding = true } label: {
                    Label("Add an assistant", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 4, trailing: 16))
                #endif
                Text("To open one straight from the assistant icon, swipe it right and tap Default, or open it and choose Select assistant from its icon at the top right. Every assistant chats right here. Web assistants like Dots and Claude Duet run their own site inside Omni: sign in once and it stays signed in. Ones with a chat endpoint (a local model, or a harness on your Mac or tailnet) talk through your Mac.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 8)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        #if !targetEnvironment(macCatalyst)
        .background(Color(.systemBackground))
        #endif
        // Web assistants load quietly in the background, so each row can say whether it's signed in.
        .task(id: app.assistants.map(\.id)) { WebPage.warm(app.assistants, api: app.api) }
        .overlay {
            if app.assistants.isEmpty {
                if let e = app.assistantsError {
                    ContentUnavailableView("Assistants aren't available", systemImage: "sparkles", description: Text(e))
                } else if !app.assistantsLoaded {
                    ProgressView()
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let flash {
                Text(flash).font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .glassCapsule().padding(.bottom, 24)
            }
        }
        .refreshable { await app.loadAssistants() }
        .task { await app.loadAssistants() }
    }

    private func open(_ a: AssistantInfo) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if a.isChat || a.opensInside {
            app.path.append("assistant:" + a.id)
        } else if let s = a.url, let u = URL(string: s) {
            UIApplication.shared.open(u) { ok in
                if !ok { withAnimation { flash = "Couldn't open \(a.name)" }; DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { withAnimation { flash = nil } } }
            }
        }
    }
}

/// An assistant's icon: the app it belongs to, or a chip for local models.
struct AssistantIcon: View {
    let a: AssistantInfo
    var size: CGFloat = 46

    var body: some View {
        if let i = a.icon, ["claude", "codex", "forge"].contains(i) {
            AppIcon(app: i, size: size, showsAccount: false)
        } else if a.icon == "aster" {
            Image("Aster")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .padding(size * 0.1)
                .frame(width: size, height: size)
                .background(LinearGradient(colors: [Color(white: 0.22), Color(white: 0.08)], startPoint: .top, endPoint: .bottom),
                            in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
                .accessibilityLabel("Aster")
        } else if a.opensInside, let host = a.url.flatMap(URL.init(string:))?.host {
            SiteIcon(domain: host, name: a.name, size: size)
        } else {
            let hue = Double(a.id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff } % 360) / 360
            Image(systemName: a.icon == "local" ? "cpu" : "sparkles")
                .font(.system(size: size * 0.45, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(LinearGradient(colors: [Color(hue: hue, saturation: 0.5, brightness: 0.7), Color(hue: hue, saturation: 0.65, brightness: 0.42)],
                                           startPoint: .top, endPoint: .bottom),
                            in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        }
    }
}

/// In every assistant's own menu: pick which one the top icon opens. The new one takes over right away.
struct SelectAssistantMenu: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        Menu("Select assistant", systemImage: "sparkles") {
            ForEach(app.assistants) { a in
                // Toggles show a checkmark on the current one, and picking it again still opens it.
                Toggle(a.opensInside ? WebStatus.shared.names[a.id] ?? a.name : a.name,
                       isOn: Binding(get: { app.defaultAssistant?.id == a.id }, set: { _ in app.selectAssistant(a) }))
            }
            Divider()
            Button("All assistants", systemImage: "list.bullet") { app.showAllAssistants() }
        }
    }
}

private struct AssistantRow: View {
    let a: AssistantInfo
    @Environment(AppModel.self) private var app

    private var web: WebStatus { WebStatus.shared }
    /// A dot's own name (e.g. "Codey") once its page has been opened; otherwise the assistant's name.
    private var title: String { a.opensInside && web.ready[a.id] != false ? (web.names[a.id] ?? a.name) : a.name }
    private var subtitle: String? {
        let by = a.by
        if title != a.name { return [a.name, by].compactMap { $0 }.joined(separator: " · ") }
        return by
    }
    private var dot: Color? {
        if a.isChat { return a.status == "ready" ? .active : Color.secondary.opacity(0.5) }
        if a.opensInside, let r = web.ready[a.id] { return r ? .active : .orange }
        return nil
    }

    private var detail: (String, Color) {
        if a.opensInside, let r = web.ready[a.id] {
            return r ? ("Connected", .active) : ("Sign in to start", .orange)
        }
        if a.isChat {
            if a.status == "ready" { return ("Connected" + (a.model.map { " · \($0)" } ?? ""), .active) }
            return (a.error ?? "Offline", .secondary)
        }
        if a.opensInside, let u = a.url, let host = URL(string: u)?.host { return ("Chat here · \(host)", .secondary) }
        return ("Opens in its app", .secondary)
    }

    var body: some View {
        HStack(spacing: 14) {
            AssistantIcon(a: a)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(title).font(.body.weight(.semibold)).lineLimit(1)
                    if app.defaultAssistant?.id == a.id {
                        Image(systemName: "star.fill").font(.caption2).foregroundStyle(.indigo).accessibilityLabel("Default")
                    }
                }
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                let (t, c) = detail
                HStack(spacing: 5) {
                    if let dot { Circle().fill(dot).frame(width: 7, height: 7) }
                    Text(t).font(.caption.weight(.medium)).foregroundStyle(c).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Image(systemName: a.isChat || a.opensInside ? "bubble.left.and.bubble.right" : "arrow.up.right")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 10).padding(.horizontal, 8)
    }
}

/// Add or edit an assistant.
struct AssistantEditor: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    var existing: AssistantInfo?
    @State private var name = ""
    @State private var by = ""
    @State private var kind = "chat"
    @State private var url = ""
    @State private var base = ""
    @State private var model = ""
    @State private var key = ""
    @State private var system = ""
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    TextField("From (optional)", text: $by, prompt: Text("Made by, e.g. “Sam's harness”"))
                    if kind != "aster" {
                        Picker("Type", selection: $kind) {
                            Text("Chat here").tag("chat")
                            Text("Website").tag("link")
                        }
                        .pickerStyle(.segmented)
                    }
                } footer: {
                    if kind == "aster" { Text("Aster is Forge's assistant on your Mac. Omni finds her address and key in Forge's own settings, so there's nothing else to fill in.") }
                }
                if kind == "aster" {
                } else if kind == "link" {
                    Section {
                        TextField("https://… or an app link", text: $url)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    } footer: { Text("Web addresses open inside Omni (sign in once). Other app links open that app.") }
                } else {
                    Section {
                        TextField("http://127.0.0.1:8090/v1", text: $base)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("Model (optional)", text: $model)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField(existing?.hasKey == true ? "API key (saved; type to replace)" : "API key (optional)", text: $key)
                    } header: { Text("Endpoint") } footer: {
                        Text("Any OpenAI-compatible chat endpoint (llama.cpp, Ollama, LM Studio, vLLM, most local-AI harnesses). The address is as seen from your Mac, so 127.0.0.1 means the Mac itself and tailnet addresses work too. The key stays on the Mac.")
                    }
                    Section("Instructions (optional)") {
                        TextField("How it should behave", text: $system, axis: .vertical).lineLimit(2...6)
                    }
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
            }
            .navigationTitle(existing == nil ? "Add assistant" : "Edit assistant")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") { save() }.disabled(saving || name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear {
                guard let e = existing else { return }
                name = e.name; by = e.by ?? ""; kind = e.kind; url = e.url ?? ""; base = e.base ?? ""; model = e.model ?? ""; system = e.system ?? ""
            }
        }
    }

    private func save() {
        saving = true
        var f: [String: Any] = ["name": name, "by": by, "kind": kind, "url": url, "base": base, "model": model, "system": system]
        if let e = existing { f["id"] = e.id }
        if !key.isEmpty { f["key"] = key }
        Task {
            error = await app.saveAssistant(f)
            saving = false
            if error == nil { dismiss() }
        }
    }
}

/// A conversation with a chat assistant, streamed through the Mac.
struct AssistantChatView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let id: String
    @State private var messages: [AssistantMessage] = []
    @State private var text = ""
    @State private var streaming = false
    @State private var error: String?
    @State private var task: Task<Void, Never>?
    /// What Aster is doing while she answers ("Git status", "Looked at TextEdit").
    @State private var step: String?
    /// On a call to Aster (the same call screen as a Forge chat's).
    @State private var calling = false
    @State private var listRefreshed = false
    @FocusState private var focused: Bool

    private var a: AssistantInfo? { app.assistant(id) }
    private var isAster: Bool { a?.isAster == true }

    /// Aster's messages, known by forge-voice's id where they have one (so a call that's open stays open as more
    /// arrive), and whether a time goes over each.
    private var asterRows: [AsterRowRef] {
        messages.indices.map { i in
            AsterRowRef(id: messages[i].id ?? "#\(i)", index: i,
                        stamp: AsterFormat.showsStamp(messages[i].date, after: i > 0 ? messages[i - 1].date : nil, first: i == 0))
        }
    }

    private struct AsterRowRef: Identifiable {
        let id: String
        let index: Int
        let stamp: Bool
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Aster's rows space themselves, as in Forge.
                LazyVStack(alignment: .leading, spacing: isAster ? 0 : 14) {
                    if messages.isEmpty && !streaming {
                        VStack(spacing: 10) {
                            if let a { AssistantIcon(a: a, size: 56) }
                            Text(a?.name ?? "Assistant").font(.title3.weight(.semibold))
                            if let by = a?.by { Text(by).font(.subheadline).foregroundStyle(.secondary) }
                        }
                        .frame(maxWidth: .infinity).padding(.top, 80)
                    }
                    if isAster {
                        // As Forge's own apps show her: bubbles, the time after a quiet while, calls as cards that open.
                        ForEach(asterRows) { row in
                            let m = messages[row.index]
                            if row.stamp, let date = m.date { AsterStamp(date: date) }
                            AsterMessageRow(message: m, step: step)
                        }
                    } else {
                        ForEach(Array(messages.enumerated()), id: \.offset) { _, m in bubble(m) }
                    }
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.red)
                            .padding(.top, isAster ? 8 : 0)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: messages.last?.content) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
        }
        .safeAreaInset(edge: .bottom) { composer }
        // Same bar as every other assistant: back on the left, its logo (settings and options) on the right.
        .safeAreaInset(edge: .top, spacing: 0) {
            AssistantTopBar(title: a?.name ?? "Assistant", call: a?.isAster == true && a?.voice == true ? { calling = true } : nil, back: { dismiss() }) {
                if let a { AssistantIcon(a: a, size: 30) } else { Image(systemName: "cpu") }
            } menu: {
                // Which of the endpoint's models answers (saved for this assistant).
                if let a, let models = a.models, !models.isEmpty {
                    Picker("Model", systemImage: "cpu", selection: Binding(
                        get: { a.model ?? "" },
                        set: { m in Task { await setModel(m) } })) {
                        ForEach(models, id: \.self) { Text($0).tag($0) }
                    }
                    .pickerStyle(.menu)
                }
                SelectAssistantMenu()
                if a?.isAster != true {
                    Button("New conversation", systemImage: "square.and.pencil") { Task { await newConversation() } }
                        .disabled(streaming || messages.isEmpty)
                }
            }
        }
        .edgeSwipeBack { dismiss() }
        .navigationTitle(a?.name ?? "Assistant")
        .toolbar(.hidden, for: .navigationBar)
        .fullScreenCover(isPresented: $calling) { VoiceCallView() }
        // What was said on the call joins the conversation on the Mac when it ends: show it.
        .onChange(of: calling) { _, on in
            guard !on else { return }
            Task {
                await loadHistory(quiet: true)
                try? await Task.sleep(for: .seconds(2))
                await loadHistory(quiet: true)
            }
        }
        .task {
            if app.assistants.isEmpty { await app.loadAssistants() }
            // Testing: `-assistant aster -call` calls her as soon as the page opens.
            if ProcessInfo.processInfo.arguments.contains("-call"), a?.isAster == true { calling = true }
            await loadHistory()
            // Aster's conversation also gets calls, jobs finishing and texts from Forge's own apps: keep it current.
            while a?.isAster == true, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(6))
                if !streaming { await loadHistory(quiet: true) }
            }
        }
        .onDisappear { task?.cancel() }
    }

    private func loadHistory(quiet: Bool = false) async {
        guard let api = app.api else { return }
        do {
            let h: AssistantHistory = try await api.get("/api/assistants/\(id)/history")
            if h.messages != messages { messages = h.messages }
            if quiet, error != nil, !streaming { error = nil }
            // Aster answers now, but the list was loaded while she didn't: load it again once, for the call button.
            if a?.isAster == true, a?.voice != true, !listRefreshed {
                listRefreshed = true
                await app.loadAssistants()
            }
        } catch {
            if !quiet { self.error = error.localizedDescription }
        }
    }

    private func setModel(_ m: String) async {
        guard let a, m != a.model else { return }
        _ = await app.saveAssistant(["id": a.id, "name": a.name, "by": a.by ?? "", "kind": a.kind,
                                     "base": a.base ?? "", "model": m, "system": a.system ?? ""])
    }

    @ViewBuilder private func bubble(_ m: AssistantMessage) -> some View {
        if m.role == "user" {
            Text(m.content)
                .lineSpacing(4)
                .padding(.horizontal, 18).padding(.vertical, 13)
                .background(Color.userBubble, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 48)
                .textSelection(.enabled)
        } else {
            Group {
                if m.content.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                        if let step { Text(step).font(.footnote).foregroundStyle(.secondary) }
                    }
                    .padding(.vertical, 6)
                }
                // Set as Forge sets Aster's replies (headings, lists and code included).
                else { MarkdownView(text: m.content).environment(\.chatTypography, .forge) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("Message \(a?.name ?? "")", text: $text, axis: .vertical)
                .lineLimit(1...6)
                .focused($focused)
                .padding(.horizontal, 16).padding(.vertical, 12)
            Button {
                if streaming { stop() } else { send() }
            } label: {
                Image(systemName: streaming ? "stop.fill" : "arrow.up")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(Color(.systemBackground))
                    .frame(width: 34, height: 34)
                    .background(Color.primary.opacity(streaming || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 1 : 0.25), in: Circle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 8).padding(.bottom, 7)
            .disabled(!streaming && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityLabel(streaming ? "Stop" : "Send")
        }
        .glassCapsule()
        .padding(.horizontal, 12).padding(.bottom, 8)
    }

    private func send() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let api = app.api else { return }
        text = ""
        error = nil
        messages.append(AssistantMessage(role: "user", content: t, at: Date().timeIntervalSince1970 * 1000))
        messages.append(AssistantMessage(role: "assistant", content: "", at: nil))
        streaming = true
        task = Task {
            do {
                for try await o in api.streamLines("/api/assistants/\(id)/chat", ["text": t]) {
                    if let d = o["d"] as? String { messages[messages.count - 1].content += d }
                    if let r = o["replace"] as? String { messages[messages.count - 1].content = r }
                    if let s = o["step"] as? String { step = s }
                    if let e = o["error"] as? String { error = e }
                }
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
            if messages.last?.role == "assistant" && messages.last?.content.isEmpty == true { messages.removeLast() }
            streaming = false
            step = nil
        }
    }

    /// Stops the answer. Aster keeps answering on the Mac unless she's told to stop, so tell her too.
    private func stop() {
        task?.cancel()
        if a?.isAster == true, let api = app.api {
            Task { let _: [String: Bool]? = try? await api.post("/api/assistants/\(id)/stop") }
        }
    }

    private func newConversation() async {
        guard let api = app.api else { return }
        let _: [String: Bool]? = try? await api.post("/api/assistants/\(id)/reset")
        messages = []
        error = nil
    }
}
