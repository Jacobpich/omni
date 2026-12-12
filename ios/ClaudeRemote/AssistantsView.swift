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
            #if targetEnvironment(macCatalyst)
            if !app.assistants.isEmpty { ListSectionLabel(name: "Assistants") }
            #endif
            ForEach(app.assistants) { a in
                Button { open(a) } label: { AssistantRow(a: a).contentShape(Rectangle()) }
                    .overlay(alignment: .bottom) { ListRowDivider().opacity(a.id == app.assistants.last?.id ? 0 : 1) }
                    .openRowOutline(app.path.last == "assistant:" + a.id)
                    .buttonStyle(RowPressStyle())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .listRowInsets(SessionListView.rowInsets)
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
                Text("Swipe one right to make it your default: the assistant icon then opens it. Web assistants (Dots, Claude Duet…) are their own site, shown here; sign in once.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 8)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        #if targetEnvironment(macCatalyst)
        .contentMargins(.horizontal, 6, for: .scrollContent)     // as the chat list
        #else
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
            #if targetEnvironment(macCatalyst)
            app.path = ["assistant:" + a.id]     // one open at a time on the right
            #else
            app.path.append("assistant:" + a.id)
            #endif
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
    /// Ready to talk to: the green dot an open chat has.
    private var ready: Bool { a.isChat ? a.status == "ready" : a.opensInside && web.ready[a.id] == true }

    private var detail: (String, Color) {
        if a.opensInside, let r = web.ready[a.id] {
            return r ? ("Connected", .secondary) : ("Sign in to start", .needsYou)
        }
        if a.isChat {
            if a.status == "ready" { return ("Connected" + (a.model.map { " · \($0)" } ?? ""), .secondary) }
            return (a.error ?? "Offline", .secondary)
        }
        if a.opensInside, let u = a.url, let host = URL(string: u)?.host { return ("Chat here · \(host)", .secondary) }
        return ("Opens in its app", .secondary)
    }

    var body: some View {
        // Laid out as SessionRow is.
        HStack(alignment: .top, spacing: 12) {
            AssistantIcon(a: a, size: 36)
                .overlay(alignment: .bottomTrailing) { StatusBadge(state: ready ? .active : .idle).offset(x: 4, y: 4) }
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(title).font(.body.weight(.medium)).lineLimit(1)
                    if app.defaultAssistant?.id == a.id {
                        Image(systemName: "star.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Default")
                    }
                }
                let (t, c) = detail
                Text(t).font(.subheadline).foregroundStyle(c).lineLimit(2)
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 13)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .combine)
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

/// A conversation with a chat assistant, streamed through the Mac. Built from the same parts as a chat (ChatPage,
/// MessageRow, MessageBox), so it looks like one. Aster's messages are drawn as Forge shows them, on the same page.
struct AssistantChatView: View {
    @Environment(AppModel.self) private var app
    let id: String
    @State private var messages: [AssistantMessage] = []
    @State private var loading = true
    @State private var text = ""
    @State private var streaming = false
    /// A reply the Mac is still writing from before this page was opened, as far as it's got.
    @State private var answering: String?
    @State private var error: String?
    @State private var task: Task<Void, Never>?
    /// What Aster is doing while she answers ("Git status", "Looked at TextEdit").
    @State private var step: String?
    /// On a call to Aster (the same call screen as a Forge chat's).
    @State private var calling = false
    @State private var listRefreshed = false
    @State private var scroller = ChatScroller()
    /// How many of the latest messages are laid out, as in a chat; earlier ones are one tap away.
    @State private var window = 80

    private var a: AssistantInfo? { app.assistant(id) }
    /// Aster keeps the look of Forge's own apps (AsterMessageRow); every other assistant is drawn as a chat.
    private var isAster: Bool { a?.isAster == true }
    private var name: String { a?.name ?? "Assistant" }
    private var draftKey: String { "assistant:" + id }
    private var busy: Bool { streaming || answering != nil }
    private var canSend: Bool { !busy && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Known by forge-voice's id where they have one (so a call that's open stays open as more arrive), and whether
    /// a time goes over each (Aster's one long conversation).
    private var rows: [Row] {
        messages.indices.suffix(window).map { i in
            Row(id: messages[i].id ?? "#\(i)", message: messages[i],
                stamp: a?.isAster == true && AssistantFormat.showsStamp(messages[i].date, after: i > 0 ? messages[i - 1].date : nil, first: i == 0))
        }
    }

    private struct Row: Identifiable {
        let id: String
        let message: AssistantMessage
        let stamp: Bool
    }

    var body: some View {
        ChatPage(scroller: scroller) {
            if messages.count > window {
                Button("Show earlier messages") { window += 80 }
                    .font(.footnote).frame(maxWidth: .infinity)
            }
            if loading && messages.isEmpty {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            }
            if isAster {
                // As Forge's own apps show her: bubbles, the time after a quiet while, calls as cards that open.
                // Her rows space themselves, as in Forge; her typing dots stand in for the working line.
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        if row.stamp, let date = row.message.date { AsterStamp(date: date) }
                        AsterMessageRow(message: row.message, step: step)
                    }
                    if let answering, !streaming {
                        if answering.isEmpty { AsterTyping(step: step) } else { AsterBubble(text: answering) }
                    }
                }
            } else {
                ForEach(rows) { row in
                    if row.stamp, let date = row.message.date {
                        Text(AssistantFormat.stamp(date)).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                    }
                    AssistantMessageRow(message: row.message)
                }
                if let answering, !answering.isEmpty { MarkdownView(text: answering) }
                if busy {
                    WorkingRow(text: step.map { "\($0)…" } ?? "\(name) is thinking…")
                }
            }
        } bottom: {
            if let error {
                NoticeView(text: error, canFork: false, dismiss: { self.error = nil }, fork: {})
            }
            composer
        }
        .overlay {
            if messages.isEmpty, !busy, !loading, let a {
                VStack(spacing: 10) {
                    AssistantIcon(a: a, size: 56)
                    Text(a.name).font(.title3.weight(.semibold))
                    if let by = a.by { Text(by).font(.subheadline).foregroundStyle(.secondary) }
                }
                .allowsHitTesting(false)
            }
        }
        .onChange(of: messages) { _, _ in scroller.contentChanged() }
        .onChange(of: answering) { _, _ in scroller.contentChanged() }
        .onChange(of: loading) { _, l in if !l { scroller.pin() } }
        .assistantBar(title: name, subtitle: a?.model ?? a?.by) {
            if a?.isAster == true, a?.voice == true {
                Button { calling = true } label: { Image(systemName: "phone") }
                    .accessibilityLabel("Call \(name)")
                    .accessibilityIdentifier("assistant-call")
            }
        } logo: {
            AssistantBarLogo(a: a)
        } menu: {
            SelectAssistantMenu()
            if a?.isAster != true {
                Button("New conversation", systemImage: "square.and.pencil") { Task { await newConversation() } }
                    .disabled(busy || messages.isEmpty)
            }
        }
        .fullScreenCover(isPresented: $calling) { VoiceCallView { calling = false }.environment(app) }
        // What was said on the call joins the conversation on the Mac when it ends: show it.
        .onChange(of: calling) { _, on in
            guard !on else { return }
            Task {
                await loadHistory(quiet: true)
                try? await Task.sleep(for: .seconds(2))
                await loadHistory(quiet: true)
            }
        }
        .onChange(of: text) { _, t in app.setDraft(draftKey, t) }
        .task {
            if text.isEmpty, let d = app.drafts[draftKey] { text = d }
            if app.assistants.isEmpty { await app.loadAssistants() }
            // Testing: `-assistant aster -call` calls her as soon as the page opens.
            if ProcessInfo.processInfo.arguments.contains("-call"), a?.isAster == true { calling = true }
            await loadHistory()
            // Aster's conversation also gets calls, jobs finishing and texts from Forge's own apps: keep it current.
            // The others only while a reply from before is still coming.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(a?.isAster == true ? 6 : 1))
                if !streaming, a?.isAster == true || answering != nil { await loadHistory(quiet: true) }
            }
        }
        .onDisappear { task?.cancel() }
        // Every assistant's replies are set as Claude's are in the chats; Aster's bubbles set hers as Forge does.
        .environment(\.chatTypography, .claude)
    }

    /// The same box as a chat's. Assistants take text only, so there's no + and no permission shield.
    private var composer: some View {
        MessageBox(text: $text, placeholder: "Message \(name)", attachments: nil,
                   onPicture: { error = "\(name) takes text only here, so the picture wasn't added." },
                   onSubmit: { if canSend { send() } }) {
            // Which of the endpoint's models answers (saved for this assistant).
            if let a, let models = a.models, !models.isEmpty {
                ModelPicker(models: models.map { Choice(id: $0, label: $0) }, selection: a.model ?? "", name: a.model ?? "Default",
                            choose: { m in Task { await setModel(m) } })
                    .padding(.leading, 6)
            }
            Spacer(minLength: 4)
            SendButton(canSend: canSend, stop: busy ? { stop() } : nil) { send() }
        }
    }

    private func loadHistory(quiet: Bool = false) async {
        guard let api = app.api else { loading = false; return }
        do {
            let h: AssistantHistory = try await api.get("/api/assistants/\(id)/history")
            if !streaming {
                if h.messages != messages { messages = h.messages }
                if h.answering != answering { answering = h.answering }
            }
            if quiet, error != nil, !streaming { error = nil }
            loading = false
            // Aster answers now, but the list was loaded while she didn't: load it again once, for the call button.
            if a?.isAster == true, a?.voice != true, !listRefreshed {
                listRefreshed = true
                await app.loadAssistants()
            }
        } catch {
            if !quiet { self.error = error.localizedDescription }
            loading = false
        }
    }

    private func setModel(_ m: String) async {
        guard let a, m != a.model else { return }
        _ = await app.saveAssistant(["id": a.id, "name": a.name, "by": a.by ?? "", "kind": a.kind,
                                     "base": a.base ?? "", "model": m, "system": a.system ?? ""])
    }

    private func send() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !busy, let api = app.api else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        text = ""
        error = nil
        messages.append(AssistantMessage(role: "user", content: t, at: Date().timeIntervalSince1970 * 1000))
        messages.append(AssistantMessage(role: "assistant", content: "", at: nil))
        streaming = true
        scroller.follow()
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

    /// Stops the answer. The Mac keeps writing it unless it's told to stop, so tell it too.
    private func stop() {
        guard let api = app.api else { return }
        Task {
            let _: [String: Bool]? = try? await api.post("/api/assistants/\(id)/stop")
            task?.cancel()
            if !streaming { await loadHistory(quiet: true) }
        }
    }

    private func newConversation() async {
        guard let api = app.api else { return }
        let _: [String: Bool]? = try? await api.post("/api/assistants/\(id)/reset")
        messages = []
        error = nil
    }
}

extension View {
    /// The bar over every assistant: the same one a chat has (its name on iPhone, nothing but the buttons on a Mac),
    /// with the assistant's own logo opening its options. A web assistant gives its page's color, so the two meet
    /// without a seam.
    func assistantBar<Extra: View, Logo: View, Items: View>(
        title: String, subtitle: String?, color: Color? = nil,
        @ViewBuilder extra: () -> Extra, @ViewBuilder logo: () -> Logo, @ViewBuilder menu: () -> Items
    ) -> some View {
        let extra = extra(), logo = logo(), menu = menu()
        return self
            .navigationBarTitleDisplayMode(.inline)
            #if targetEnvironment(macCatalyst)
            .macTitleBar(color ?? Color(.systemBackground))
            #else
            .modifier(PageColorBar(color: color))
            #endif
            .toolbar {
                #if !targetEnvironment(macCatalyst)
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(title).font(.subheadline.bold()).lineLimit(1)
                        if let subtitle, !subtitle.isEmpty { Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                    }
                }
                #endif
                ToolbarItemGroup(placement: .topBarTrailing) {
                    extra
                    Menu { menu } label: { logo }
                    .accessibilityLabel("Options")
                    .accessibilityIdentifier("assistant-options")
                }
            }
    }
}

/// An assistant's logo as the bar's options button. Drawn to a picture of a set size first: a bar stretches a button
/// whose picture could be any size.
struct AssistantBarLogo: View {
    let a: AssistantInfo?
    /// A web assistant's own picture (a dot's avatar), in place of its logo.
    var picture: UIImage? = nil
    @State private var loaded = 0
    @Environment(\.displayScale) private var scale
    static let side: CGFloat = 26

    var body: some View {
        Group {
            if let img = drawn(loaded) { Image(uiImage: img).renderingMode(.original) } else { Image(systemName: "ellipsis.circle") }
        }
        .task(id: a?.url) {
            // A site's icon that isn't saved yet: draw it once it's here.
            guard let a, a.opensInside, let host = a.url.flatMap(URL.init(string:))?.host, IconCache.shared.memory("site-" + host) == nil else { return }
            if await IconCache.shared.site(host) != nil { loaded += 1 }
        }
    }

    private func drawn(_ pass: Int) -> UIImage? {
        guard let a else { return nil }
        let r = ImageRenderer(content: Group {
            if let picture { Image(uiImage: picture).resizable().scaledToFill().frame(width: Self.side, height: Self.side) }
            else { AssistantIcon(a: a, size: Self.side) }
        }.clipShape(Circle()))
        r.scale = scale
        return r.uiImage?.withRenderingMode(.alwaysOriginal)   // or the bar tints it to a blank disc
    }
}

/// iPhone: a web page's own color behind the bar over it.
private struct PageColorBar: ViewModifier {
    let color: Color?
    func body(content: Content) -> some View {
        if let color {
            content
                .toolbarBackground(color, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbarColorScheme(color.isDark ? .dark : .light, for: .navigationBar)
        } else { content }
    }
}
