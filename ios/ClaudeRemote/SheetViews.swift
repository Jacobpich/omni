import SwiftUI
import UniformTypeIdentifiers

// MARK: - New chat

struct NewChatView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var folder = ""
    @State private var recent: [String] = []
    @State private var browseDir: BrowseResponse?
    @State private var appId = "claude"
    @State private var model = ""
    @State private var mode = "default"
    @State private var message = ""
    @State private var busy = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("App", selection: $appId) {
                        ForEach(app.appIds, id: \.self) { id in
                            Text(appShortName(id)).tag(id)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    if let p = app.provider(appId), p.available == false {
                        Text("\(p.name) isn't reachable on the Mac right now.\(p.error.map { " \($0)" } ?? "")")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                }
                Section("Message") {
                    TextField("What should \(appName(appId)) do?", text: $message, axis: .vertical)
                        .lineLimit(3...10)
                        .focused($focused)
                }
                Section {
                    LabeledContent("Folder") {
                        Text(shortPath(folder)).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                    }
                    if let b = browseDir {
                        if b.dir != "/" {
                            Button { Task { await browse(b.parent) } } label: { Label(shortPath(b.parent), systemImage: "arrow.up") }
                        }
                        ForEach(b.dirs, id: \.self) { d in
                            Button { Task { await browse((b.dir == "/" ? "" : b.dir) + "/" + d) } } label: {
                                Label(d, systemImage: "folder")
                            }
                        }
                        Button("Show recent folders") { browseDir = nil }
                    } else {
                        ForEach(recent, id: \.self) { f in
                            Button { folder = f } label: {
                                HStack {
                                    Label(shortPath(f), systemImage: "folder")
                                    Spacer()
                                    if f == folder { Image(systemName: "checkmark") }
                                }
                            }
                        }
                        Button { Task { await browse(folder.isEmpty ? "/" : folder) } } label: {
                            Label("Browse…", systemImage: "magnifyingglass")
                        }
                    }
                } header: { Text("Where") }
                Section("Options") {
                    let p = app.provider(appId)
                    Picker("Model", selection: $model) {
                        ForEach(p?.models ?? []) { Text($0.label).tag($0.id) }
                    }
                    .pickerStyle(.navigationLink)
                    if let modes = p?.modes, !modes.isEmpty {
                        Picker("Permissions", selection: $mode) {
                            ForEach(modes) { Text($0.label).tag($0.id) }
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("New chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") { Task { await start() } }
                        .disabled(busy || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || folder.isEmpty || app.provider(appId)?.available == false)
                }
            }
            .onChange(of: appId) { _, id in pickDefaults(id) }
            .task {
                if app.appFilter != "all" { appId = app.appFilter }
                pickDefaults(appId)
                if app.providers.isEmpty { await app.loadProviders(); pickDefaults(appId) }
                guard let api = app.api, let f: FoldersResponse = try? await api.get("/api/folders") else { return }
                recent = f.folders
                if folder.isEmpty { folder = f.folders.first ?? f.home ?? "" }
                focused = true
            }
        }
    }

    private func pickDefaults(_ id: String) {
        let p = app.provider(id)
        model = p?.models.first?.id ?? ""
        mode = p?.defaultMode ?? p?.modes.first?.id ?? "default"
    }

    private func shortPath(_ p: String) -> String {
        p.replacingOccurrences(of: #"^/Users/[^/]+"#, with: "~", options: .regularExpression)
    }

    private func browse(_ dir: String) async {
        guard let api = app.api else { return }
        let q = dir.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? dir
        if let r: BrowseResponse = try? await api.get("/api/browse?dir=\(q)") {
            browseDir = r
            folder = r.dir
        }
    }

    private func start() async {
        guard let api = app.api else { return }
        busy = true
        defer { busy = false }
        var body: [String: Any] = ["provider": appId, "cwd": folder, "text": message, "permissionMode": mode]
        if !model.isEmpty { body["model"] = model }
        do {
            let r: NewChatResponse = try await api.post("/api/sessions/new", body)
            await app.refresh()
            dismiss()
            app.path = [r.id]
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Settings

/// Where notifications are switched on: the iPhone's Settings app, or a Mac's System Settings.
#if targetEnvironment(macCatalyst)
let settingsAppName = "System Settings"
#else
let settingsAppName = "iPhone Settings"
#endif

struct SettingsView: View {
    @State private var macSyncing = false
    @State private var macSyncResult: String?
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var auth: AuthResponse?
    @State private var loginURL: String?
    @State private var code = ""
    @State private var working = false
    @State private var loginMessage: String?
    @State private var base = ""
    @State private var key = ""
    @State private var testResult: String?
    @State private var pickKey = false
    @State private var keyResult: String?
    @State private var keyBusy = false

    private func addKey(_ url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let pem = try? String(contentsOf: url, encoding: .utf8) else { keyResult = "Couldn't read that file."; return }
        let name = url.deletingPathExtension().lastPathComponent
        let keyId = name.range(of: #"[A-Z0-9]{10}$"#, options: .regularExpression).map { String(name[$0]) } ?? ""
        keyBusy = true
        defer { keyBusy = false }
        keyResult = "Checking the key with Apple…"
        keyResult = await app.addPushKey(pem: pem, keyId: keyId) ?? "Done — notifications now reach you anywhere. Try “Send a test notification”."
    }

    private var pushText: String {
        if app.notifyAllowed == false { return "Turned off for Omni in \(settingsAppName)" }
        guard let p = app.push else { return "Checking…" }
        if !p.ready { return "Only while Omni is open" }
        return p.devices > 0 ? "On" : "Connecting…"
    }

    var body: some View {
        NavigationStack {
            Form {
                #if targetEnvironment(macCatalyst)
                if app.isThisMacHost { HostSignInSection() }
                #endif
                Section {
                    Toggle("Chat finished or needs you", isOn: Binding(get: { app.notify }, set: { app.notify = $0 }))
                        .tint(.green)
                    // Not only with push: with Omni open, prompts from the Mac show here even without notifications.
                    if let on = app.approveFromMac {
                        Toggle("Also prompts from the Mac's Claude app", isOn: Binding(get: { on }, set: { v in Task { await app.setApproveFromMac(v) } }))
                            .tint(.green)
                        if on, let s = app.macSettings {
                            Toggle("Send Mac prompts to the phone even while I'm at the Mac", isOn: Binding(get: { s.macPromptsAtMac ?? false }, set: { v in Task { await app.setMacSetting("macPromptsAtMac", v) } }))
                                .tint(.green)
                        }
                    }
                    if app.notify {
                        LabeledContent("Status", value: pushText)
                        if app.notifyAllowed == false {
                            Button("Open \(settingsAppName)") { if let u = URL(string: UIApplication.openSettingsURLString) { openURL(u) } }
                        }
                        if app.push?.ready == true {
                            Button("Send a test notification") {
                                Task { testResult = await app.sendTestNotification() ?? "Sent. It should arrive in a few seconds." }
                            }
                        }
                        if let t = testResult { Text(t).font(.footnote).foregroundStyle(.secondary) }
                        // One-time setup so notifications arrive with the phone locked or in another app.
                        if app.push?.ready == false && app.macOwner {
                            Button("1. Make the key on Apple's site", systemImage: "safari") {
                                if let u = URL(string: "https://developer.apple.com/account/resources/authkeys/add") { openURL(u) }
                            }
                            Button {
                                pickKey = true
                            } label: {
                                HStack {
                                    Label("2. Add the downloaded key", systemImage: "key")
                                    if keyBusy { Spacer(); ProgressView() }
                                }
                            }
                            .disabled(keyBusy)
                        }
                        if let k = keyResult { Text(k).font(.footnote).foregroundStyle(app.push?.ready == true ? Color.active : .orange) }
                    }
                } header: { Text("Notifications") } footer: {
                    if app.notify && app.push?.ready == false && !app.macOwner {
                        Text("Right now Omni can only notify you while it's open. For notifications on the lock screen and in other apps, add the push key in Omni Connect › Notifications on the Mac. With the Mac's Claude app switched on, prompts from Claude chats in the Mac app or Terminal also show in Omni while it's open, once nobody's using the Mac.")
                    } else if app.notify && app.push?.ready == false {
                        Text("Right now Omni can only notify you while it's open. To get notifications on the lock screen and in other apps, the Mac needs an Apple Push key (one time): tap 1, name it Omni, tick Apple Push Notifications service (APNs), Continue, Register, then Download. Then tap 2 and pick the AuthKey file from Downloads. (Downloading it on the Mac works too — Omni picks it up by itself.) With the Mac's Claude app switched on, prompts from Claude chats in the Mac app or Terminal also show in Omni while it's open, once nobody's using the Mac.")
                    } else {
                        Text("You get one notification when a chat stops running, and one when it needs your answer. Tap it to open the chat, or long-press a permission prompt to Approve or Deny it right there. With the Mac's Claude app switched on too, prompts from Claude chats in the Mac app or Terminal (permissions, questions and plans) come to Omni, with a notification, once nobody's using the Mac; until then the Mac asks as usual. With “even while I'm at the Mac” on, they show in Omni right away as well as on the Mac. Answer in either place.")
                    }
                }
                Section {
                    Toggle("Keep it up to date", isOn: Binding(get: { app.macSync?.auto ?? true }, set: { v in Task { await app.setAutoMacSync(v) } }))
                        .tint(.green)
                    Button(macSyncing ? "Updating…" : "Update it now") {
                        macSyncing = true
                        Task { macSyncResult = await app.syncMac(); macSyncing = false }
                    }
                    .disabled(macSyncing)
                    if let m = macSyncResult { Text(m).font(.footnote).foregroundStyle(.secondary) }
                } header: { Text("Claude app on the Mac") } footer: {
                    Text("The Claude app only shows messages you sent from your phone after it reopens. Omni reopens it for you a minute after your last message once nobody has used the Mac for 2 minutes, or right away with Update it now (also in each Claude chat's \(Image(systemName: "ellipsis.circle")) menu). It waits while a chat is working in the Claude app. Names you change in Omni carry over too.")
                }
                Section("Claude account on the Mac") {
                    if let a = auth {
                        LabeledContent("Status", value: a.loggedIn == true ? "Signed in" : "Not signed in")
                    } else {
                        ProgressView()
                    }
                    if auth?.loggedIn == false && !app.macOwner {
                        Text("To sign in, open Terminal on the Mac, run claude, then type /login.").font(.footnote).foregroundStyle(.secondary)
                    } else if auth?.loggedIn == false {
                        if let u = loginURL {
                            Button("1. Open the Claude sign-in page") { if let url = URL(string: u) { openURL(url) } }
                            TextField("2. Paste the code it shows", text: $code)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            Button("3. Finish signing in") { Task { await finish() } }.disabled(code.isEmpty || working)
                        } else {
                            Button("Sign in to Claude") { Task { await startLogin() } }.disabled(working)
                        }
                    }
                    if let m = loginMessage { Text(m).font(.footnote).foregroundStyle(.secondary) }
                }
                Section {
                    Picker("Show", selection: Binding(get: { app.listFilter }, set: { app.listFilter = $0 })) {
                        Text("Recent chats").tag("all")
                        Text("Running or needs you").tag("active")
                        Text("Archived chats").tag("archived")
                    }
                    Picker("Arrange", selection: Binding(get: { app.listArrange }, set: { app.listArrange = $0 })) {
                        Text("By project").tag("project")
                        Text("Recent").tag("recent")
                    }
                    Button("Mark all chats as read") { app.markAllSeen() }
                    Toggle("Show tool steps", isOn: Binding(get: { app.showTools }, set: { app.showTools = $0 }))
                        .tint(.green)
                    if let s = app.macSettings, s.suggestions != nil {
                        Toggle("Suggest my next message (Claude)", isOn: Binding(get: { s.suggestions ?? false }, set: { v in Task { await app.setMacSetting("suggestions", v) } }))
                            .tint(.green)
                    }
                    NavigationLink("Deleted chats") { DeletedChatsView() }
                } header: { Text("Chat list") } footer: {
                    Text("Chats that need you (orange) and running chats (blue) sit at the top. Recent (the default) lists every other chat under Chats, newest first. By project lists every other chat under its project (its git repo or folder), the busiest project first, with the chats a chat started folded under it as sub-chats. A red dot means a chat finished since you last opened it. Swipe right to mark read or unread, left to rename or delete. Deleting only removes a chat from Omni; it stays on the Mac and can be restored. Tool steps are the commands, file reads and searches a chat runs; with them off you see just the conversation. Suggest my next message has Claude Code guess what you'll say next after each reply (gray in the message box; swipe right to use it), one extra request on your Claude plan per reply, from the next message on.")
                }
                Section {
                    LabeledContent("Mac", value: app.hostName)
                    LabeledContent("Connection", value: app.connected ? "Live" : "Reconnecting…")
                    TextField("Server address", text: $base)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    SecureField("Access key", text: $key)
                    Button("Save connection") { app.save(base: base, token: key) }
                        .disabled(base.isEmpty || key.isEmpty || (base == app.baseURL && key == app.token))
                } header: { Text("Connection") } footer: {
                    Text("The app reaches your Mac over Tailscale. Keep Tailscale on, on this phone.")
                }
                Section {
                    Button("Disconnect this phone", role: .destructive) { app.forget(); dismiss() }
                }
            }
            .navigationTitle("Settings")
            .fileImporter(isPresented: $pickKey, allowedContentTypes: [.item]) { r in
                guard case .success(let url) = r else { return }
                Task { await addKey(url) }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                base = app.baseURL
                key = app.token
                auth = try? await app.api?.get("/api/auth")
                app.loggedIn = auth?.loggedIn
                await app.loadMacSync()
            }
        }
    }

    private func startLogin() async {
        guard let api = app.api else { return }
        working = true
        defer { working = false }
        do {
            let r: AuthResponse = try await api.post("/api/auth/login")
            loginURL = r.url
            if r.url == nil { loginMessage = "Couldn't get a sign-in link. \(r.output ?? "")" }
        } catch { loginMessage = error.localizedDescription }
    }

    private func finish() async {
        guard let api = app.api else { return }
        working = true
        defer { working = false }
        do {
            let r: AuthResponse = try await api.post("/api/auth/code", ["code": code])
            auth = r
            app.loggedIn = r.loggedIn
            loginMessage = r.loggedIn == true ? "Signed in. You're all set." : "Not signed in yet. \(r.login?.output?.suffix(300) ?? "")"
            if r.loggedIn == true { loginURL = nil }
        } catch { loginMessage = error.localizedDescription }
    }
}

/// Chats removed from Omni's list. They're still on the Mac; restore puts them back.
struct DeletedChatsView: View {
    @Environment(AppModel.self) private var app
    @State private var loaded = false

    var body: some View {
        List {
            ForEach(app.deletedChats) { c in
                HStack(spacing: 12) {
                    AppIcon(app: c.app, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(c.displayTitle).lineLimit(1)
                        if let d = c.lastDate {
                            Text(d, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Restore") { Task { await app.restoreChat(c.id) } }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                }
            }
        }
        .overlay {
            if loaded && app.deletedChats.isEmpty {
                ContentUnavailableView("No deleted chats", systemImage: "trash", description: Text("Chats you delete from Omni show up here."))
            }
        }
        .navigationTitle("Deleted chats")
        .task { await app.loadDeleted(); loaded = true }
    }
}

// MARK: - Pairing

