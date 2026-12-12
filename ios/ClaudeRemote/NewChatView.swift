import SwiftUI

// MARK: - New chat

/// Starting a chat, laid out like the Codex app: a nearly empty screen, the keyboard up, and the same message box a
/// chat has. One line just above the box says which app and folder the chat starts in, each its own menu; the box's
/// own row has +, the model (and effort), the permission shield and Send, as inside a chat.
/// On iPhone it covers the list (the chevron or a swipe down closes it, keeping what you typed). On a Mac it fills
/// the chat side of the window whenever no chat is open, and New chat (⌘N) brings it back.
struct NewChatView: View {
    var embedded = false
    /// The panel's side chat: which folder and app it starts in, instead of the last ones used.
    var side: SideChatStart? = nil
    @Environment(\.sideChatOpened) private var sideChatOpened
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var appId = "claude"
    @State private var folder = ""
    @State private var recent: [String] = []
    @State private var home = ""
    @State private var model = ""
    @State private var effort = ""
    @State private var ultracode = false
    @State private var mode = "default"
    @State private var text = ""
    @State private var attachments = PendingAttachments()
    @State private var library = false
    @State private var camera = false
    @State private var browsing = false
    @State private var busy = false
    @State private var error: String?
    @ScaledMetric(relativeTo: .subheadline) private var iconSide: CGFloat = 18

    /// What's typed here is kept, like a chat's draft, in case the screen is closed by mistake.
    private var draftKey: String { side == nil ? "new-chat" : "side-chat" }

    private var provider: ProviderInfo? { app.provider(appId) }
    private var unavailable: Bool { provider?.available == false }
    /// "Claude" for every Claude account: the placeholder says "Ask Claude".
    private var who: String { isClaudeApp(appId) ? "Claude" : appName(appId) }
    private var canSend: Bool {
        attachments.preparing == 0 && !folder.isEmpty && !unavailable
            && !(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.items.isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !embedded { topBar }
            // The empty space: a swipe down on it closes the screen on iPhone.
            Color.clear
                .contentShape(Rectangle())
                .overlay { if embedded { heading } }
                .gesture(DragGesture(minimumDistance: 24).onEnded { v in
                    if !embedded, v.translation.height > 80, v.translation.height > abs(v.translation.width) { dismiss() }
                })
            VStack(alignment: .leading, spacing: 8) {
                if let note {
                    Text(note.text).font(.footnote).foregroundStyle(note.color)
                        .padding(.horizontal, 10)
                        .transition(.opacity)
                }
                contextLine.padding(.horizontal, 6)
                MessageBox(text: $text, placeholder: "Ask \(who)", attachments: attachments,
                           focus: embedded && side == nil ? app.newChatRequest : 0,
                           onSubmit: { Task { await start() } }) {
                    AddMenu(attachments: attachments, library: $library, camera: $camera)
                    modelPicker
                    Spacer(minLength: 4)
                    PermissionMenu(modes: provider?.modes ?? [], current: mode, app: appId) { mode = $0 }
                    SendButton(canSend: canSend, busy: busy) { Task { await start() } }
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, embedded ? 14 : 8)
            .readingColumn()
        }
        .floatingCards()
        .background(Color(.systemBackground))
        .modifier(AttachmentDrop(attachments: attachments))
        .modifier(AttachmentSources(attachments: attachments, library: $library, camera: $camera))
        .sheet(isPresented: $browsing) {
            FolderBrowser(start: folder.isEmpty ? home : folder, home: home) { picked in
                folder = picked
                if !recent.contains(picked) { recent.insert(picked, at: 0) }
            }
            .environment(app)
        }
        .animation(.snappy(duration: 0.2), value: note?.text)
        #if targetEnvironment(macCatalyst)
        .navigationBarTitleDisplayMode(.inline)
        .macTitleBar()
        .toolbar { if side == nil { ToolbarItem(placement: .topBarTrailing) { if app.terminalAllowed != nil { PanelButton() } } } }
        .onChange(of: folder, initial: true) { _, f in if side == nil { app.panel.newChatFolder = f } }
        #endif
        .onChange(of: appId) { _, id in pickDefaults(id) }
        .onChange(of: text) { _, t in app.setDraft(draftKey, t) }
        // Mac: the app picked in the sidebar is the one a new chat starts in, until something's typed.
        .onChange(of: app.appFilter) { _, f in
            if f != "all", app.appIds.contains(f), text.isEmpty, attachments.isEmpty { appId = f }
        }
        .onChange(of: app.newChatRequest) { _, _ in Task { await loadFolders() } }
        .task {
            attachments.onError = { message in error = message }
            if text.isEmpty, let d = app.draft(draftKey) { text = d }
            followList()
            if app.providers.isEmpty { await app.loadProviders(); followList() }
            await loadFolders()
            if ProcessInfo.processInfo.arguments.contains("-browse") { browsing = true }   // testing: the folder browser
        }
    }

    /// iPhone: just a round chevron at the top left that closes the screen, as in the Codex app.
    private var topBar: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .glassCircle()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    /// Mac: the empty side of the window says what this is.
    private var heading: some View {
        VStack(spacing: 14) {
            AppIcon(app: appId, size: 44)
            Text("What should \(who) do?").font(.title2.weight(.semibold))
        }
        .padding(.bottom, 40)
        .accessibilityElement(children: .combine)
    }

    /// Something to know before sending: the app can't be reached, or the chat didn't start.
    private var note: (text: String, color: Color)? {
        if let error { return (error, .red) }
        if unavailable, let p = provider {
            return ("\(p.name) isn't reachable on the Mac right now.\(p.error.map { " \($0)" } ?? "")", .orange)
        }
        return nil
    }

    // MARK: App and folder

    /// The line above the box, like the Codex app's "Studio · cwd": "<icon> Claude Personal ⌃⌄ · omni ⌃⌄". The app and
    /// the folder are separate menus, each with its own chevron. When the two don't fit on one line (very large text or
    /// a long folder name), the folder goes on its own line under the app.
    private var contextLine: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                appMenu
                Text("·").foregroundStyle(.secondary).accessibilityHidden(true)
                folderMenu(withIcon: false)
            }
            VStack(alignment: .leading, spacing: 0) {
                appMenu
                folderMenu(withIcon: true)
            }
        }
        .font(.subheadline.weight(.medium))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Which app the chat starts in.
    private var appMenu: some View {
        Menu {
            Picker("App", selection: $appId) {
                ForEach(app.appIds, id: \.self) { id in
                    Text(app.provider(id)?.available == false ? "\(appName(id)) (not reachable)" : appName(id)).tag(id)
                }
            }
        } label: {
            menuLabel {
                // A little room for the account letter at the icon's corner.
                AppIcon(app: appId, size: iconSide).padding(.trailing, 2)
                Text(appName(appId))
            }
        }
        .accessibilityLabel("App")
        .accessibilityValue(appName(appId))
    }

    /// Which folder it runs in: a recent one, or any other folder on the Mac.
    private func folderMenu(withIcon: Bool) -> some View {
        Menu {
            Picker("Folder", selection: $folder) {
                Section("Recent Folders") {
                    ForEach(folderChoices, id: \.self) { f in
                        Text(folderName(f)).tag(f)
                    }
                }
            }
            Button { browsing = true } label: { Label("Other Folder…", systemImage: "folder") }
        } label: {
            menuLabel {
                if withIcon {
                    Image(systemName: "folder").foregroundStyle(.secondary).frame(width: iconSide)
                }
                Text(folder.isEmpty ? "Choose a folder" : folderName(folder)).truncationMode(.middle)
            }
        }
        .accessibilityLabel("Folder")
        .accessibilityValue(folder.isEmpty ? "None" : shortPath(folder))
    }

    /// A menu's face on the line: what's picked, then a small ⌃⌄.
    private func menuLabel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 6) {
            content()
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .foregroundStyle(.primary)
        .lineLimit(1)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    /// Recent folders (where most chats ran first), with the one picked from elsewhere on top.
    private var folderChoices: [String] {
        var list = Array(recent.prefix(10))
        if !folder.isEmpty, !list.contains(folder) { list.insert(folder, at: 0) }
        return list
    }

    /// A folder's own name; its parent too when another recent folder has the same name.
    private func folderName(_ f: String) -> String {
        if f == home || f.isEmpty { return "~" }
        let name = (f as NSString).lastPathComponent
        let twins = folderChoices.filter { ($0 as NSString).lastPathComponent == name }.count > 1
        return twins ? "\(((f as NSString).deletingLastPathComponent as NSString).lastPathComponent)/\(name)" : name
    }

    private func loadFolders() async {
        guard let api = app.api, let f: FoldersResponse = try? await api.get("/api/folders") else { return }
        recent = f.folders
        home = f.home ?? home
        if folder.isEmpty, let s = side?.folder, !s.isEmpty { folder = s }
        if folder.isEmpty { folder = f.folders.first ?? f.home ?? "" }
    }

    // MARK: Model

    /// The models and efforts of the app picked above. "Default" is only listed while the Mac doesn't say which
    /// model that is.
    private var modelPicker: some View {
        let p = provider
        let standardModel = p?.defaultModel.flatMap { modelChoice($0, in: switchableModels(p)) }
        let picked = model.isEmpty ? standardModel : p?.models.first { $0.id == model }
        let levels = effortLevels(p, model: picked, started: false)
        let standard = picked?.defaultEffort ?? p?.defaultEffort
        return ModelPicker(models: (p?.models ?? []).filter { !$0.id.isEmpty || standardModel == nil },
                           selection: picked?.id ?? model, name: modelName, choose: { model = $0 },
                           effort: EffortOptions(levels: levels,
                                                 current: fitEffort(effort.isEmpty ? p?.effort ?? standard : effort, in: levels),
                                                 standard: standard, standardTag: isClaudeApp(appId) ? "Recommended" : "Default",
                                                 ultracode: levels.isEmpty || p?.ultracode != true ? nil : ultracode,
                                                 choose: { effort = $0 }, setUltracode: { ultracode = $0 }))
    }

    /// The model's name for the box: the app's default by name when the Mac says which it is.
    private var modelName: String {
        let models = provider?.models ?? []
        if model.isEmpty {
            return provider?.defaultModel.map { modelShortName($0, in: switchableModels(provider)) } ?? "Default"
        }
        if model.hasPrefix("profile:") { return "\(model.dropFirst("profile:".count)) profile" }
        return models.first { $0.id == model }?.label ?? model
    }

    /// Start in the app the list shows (a second Claude account is only known once the Mac lists its apps).
    private func followList() {
        if let a = side?.app, app.appIds.contains(a) { appId = a }
        else if app.appFilter != "all", app.appIds.contains(app.appFilter) { appId = app.appFilter }
        pickDefaults(appId)
    }

    private func pickDefaults(_ id: String) {
        let p = app.provider(id)
        model = p?.models.first?.id ?? ""
        effort = ""
        ultracode = false
        mode = p?.defaultMode ?? p?.modes.first?.id ?? "default"
        error = nil
    }

    // MARK: Start

    private func start() async {
        guard let api = app.api, canSend, !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let payload = try await messagePayload(t, attachments.items, api: api)
            var body: [String: Any] = ["provider": appId, "cwd": folder, "text": payload.text, "permissionMode": mode]
            if !payload.images.isEmpty { body["images"] = payload.images }
            if !model.isEmpty { body["model"] = model }
            if !effort.isEmpty { body["effort"] = effort }
            if ultracode { body["ultracode"] = true }
            let r: NewChatResponse = try await api.post("/api/sessions/new", body)
            // The model picked here stays the chat's model (the model under its message box shows it).
            if !model.isEmpty, !model.hasPrefix("profile:") { ChatModel.keepChosenModel(model, for: r.id) }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            text = ""
            attachments.items = []
            app.setDraft(draftKey, "")
            await app.refresh()
            if !embedded { dismiss() }
            if let sideChatOpened { sideChatOpened(r.id); return }
            app.panel.adoptNewChat(r.id)
            app.path = [r.id]
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// A path with the home folder as ~.
func shortPath(_ p: String) -> String {
    p.replacingOccurrences(of: #"^/Users/[^/]+"#, with: "~", options: .regularExpression)
}

// MARK: - Folder browser

/// Any folder on the Mac, for a new chat: a list of folders to tap into, opened at the chat's current folder (Back
/// goes up a level). Choose takes the folder you're looking at.
struct FolderBrowser: View {
    let pick: (String) -> Void
    private let root: String
    @State private var path: [String]
    @Environment(\.dismiss) private var dismiss

    init(start: String, home: String, pick: @escaping (String) -> Void) {
        self.pick = pick
        let inHome = !home.isEmpty && (start == home || start.hasPrefix(home + "/"))
        root = inHome ? home : "/"
        // Each folder between the top and the current one, so Back walks up through them.
        var levels: [String] = []
        var cur = root == "/" ? "" : root
        for part in start.dropFirst(cur.count).split(separator: "/") {
            cur += "/" + part
            levels.append(cur)
        }
        _path = State(initialValue: levels)
    }

    var body: some View {
        NavigationStack(path: $path) {
            FolderList(dir: root, isTop: true, pick: choose, cancel: { dismiss() })
                .navigationDestination(for: String.self) { d in
                    FolderList(dir: d, isTop: false, pick: choose, cancel: { dismiss() })
                }
        }
    }

    private func choose(_ dir: String) {
        pick(dir)
        dismiss()
    }
}

private struct FolderList: View {
    let dir: String
    let isTop: Bool
    let pick: (String) -> Void
    let cancel: () -> Void
    @Environment(AppModel.self) private var app
    @State private var dirs: [String]?
    @State private var failed: String?

    var body: some View {
        List {
            Section {
                ForEach(dirs ?? [], id: \.self) { name in
                    NavigationLink(value: (dir == "/" ? "" : dir) + "/" + name) {
                        Label(name, systemImage: "folder")
                    }
                }
            } header: {
                Text(shortPath(dir))
            }
        }
        .overlay {
            if let failed {
                ContentUnavailableView("Can't open this folder", systemImage: "exclamationmark.triangle", description: Text(failed))
            } else if dirs == nil {
                ProgressView()
            } else if dirs?.isEmpty == true {
                ContentUnavailableView("No folders inside", systemImage: "folder")
            }
        }
        .navigationTitle(dir == "/" ? "Mac" : (dir as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isTop {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Choose") { pick(dir) }.disabled(failed != nil)
            }
        }
        .task {
            guard dirs == nil, let api = app.api else { return }
            let q = dir.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? dir
            do {
                let r: BrowseResponse = try await api.get("/api/browse?dir=\(q)")
                dirs = r.dirs
            } catch {
                failed = error.localizedDescription
            }
        }
    }
}
