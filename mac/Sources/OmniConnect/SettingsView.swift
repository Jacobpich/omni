import SwiftUI
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import UniformTypeIdentifiers

/// The window's pages, in sidebar order.
enum SettingsSection: String, CaseIterable, Identifiable {
    case phone, tools, notifications, mac
    var id: String { rawValue }
    var title: String {
        switch self {
        case .phone: return "Phone"
        case .tools: return "AI tools"
        case .notifications: return "Notifications"
        case .mac: return "This Mac"
        }
    }
    var symbol: String {
        switch self {
        case .phone: return "iphone"
        case .tools: return "sparkles"
        case .notifications: return "bell"
        case .mac: return "desktopcomputer"
        }
    }
}

final class SettingsNav: ObservableObject {
    @Published var page: SettingsSection = .phone
}

// MARK: - Building blocks

/// A rounded group of rows, like System Settings.
struct Box<Content: View>: View {
    var title: String? = nil
    var footer: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title { Text(title).font(.headline).padding(.leading, 4) }
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
            if let footer { Text(footer).font(.callout).foregroundStyle(.secondary).padding(.horizontal, 4) }
        }
    }
}

/// One line in a group: icon, title, detail underneath, controls on the right.
struct Row<Trailing: View>: View {
    var symbol: String? = nil
    var color: Color = .secondary
    let title: String
    var detail: String? = nil
    var detailMono = false
    var last = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                if let symbol {
                    Image(systemName: symbol).font(.title3).foregroundStyle(color).frame(width: 26)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let detail {
                        Text(detail).font(detailMono ? .caption.monospaced() : .callout).foregroundStyle(.secondary)
                            .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                trailing
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            if !last { Divider().padding(.leading, symbol == nil ? 14 : 52) }
        }
    }
}

extension Row where Trailing == EmptyView {
    init(symbol: String? = nil, color: Color = .secondary, title: String, detail: String? = nil, detailMono: Bool = false, last: Bool = false) {
        self.init(symbol: symbol, color: color, title: title, detail: detail, detailMono: detailMono, last: last) { EmptyView() }
    }
}

/// Green check / red cross / orange dots.
struct StateIcon: View {
    let ok: Bool?
    var body: some View {
        Image(systemName: ok == nil ? "ellipsis.circle.fill" : (ok! ? "checkmark.circle.fill" : "xmark.circle.fill"))
            .font(.title3)
            .foregroundStyle(ok == nil ? Color.orange : (ok! ? Color.green : Color.red))
            .frame(width: 26)
    }
}

/// A page: big title, one sentence on what it's for, then its content.
struct Page<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.largeTitle.bold())
                    Text(subtitle).foregroundStyle(.secondary)
                }
                content
            }
            .padding(24)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Window

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var server: ServerManager
    @ObservedObject var nav: SettingsNav

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(SettingsSection.allCases, selection: Binding(get: { nav.page }, set: { if let p = $0 { nav.page = p } })) { s in
                    HStack {
                        Label(s.title, systemImage: s.symbol)
                        Spacer()
                        if needsAttention(s) { Circle().fill(.red).frame(width: 8, height: 8) }
                    }
                    .tag(s)
                }
                .listStyle(.sidebar)
                StatusFooter(model: model, server: server)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 200, max: 240)
        } detail: {
            switch nav.page {
            case .phone: PhonePage(model: model)
            case .tools: ToolsPage(model: model)
            case .notifications: NotificationsPage(model: model)
            case .mac: MacPage(model: model, server: server)
            }
        }
        .frame(minWidth: 780, idealWidth: 820, minHeight: 560, idealHeight: 640)
        .task { await model.refresh() }
    }

    private func needsAttention(_ s: SettingsSection) -> Bool {
        guard let st = model.status else { return false }
        switch s {
        case .phone: return st.hasPassword == false || (st.tailscale?.ip == nil && model.tailscaleIP == nil)
        case .tools: return (st.tools ?? []).contains { !$0.ready }
        case .notifications: return st.push?.ready != true
        case .mac: return !server.running
        }
    }
}

/// Bottom of the sidebar: is it running, and where.
struct StatusFooter: View {
    @ObservedObject var model: AppModel
    @ObservedObject var server: ServerManager

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider().padding(.bottom, 6)
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(model.summaryText).font(.callout.weight(.medium))
            }
            if let a = model.status?.address ?? model.tailscaleIP, model.summary == .running {
                Text(a).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14).padding(.bottom, 12)
    }

    private var color: Color {
        switch model.summary {
        case .running: return .green
        case .starting, .tailscaleOff: return .orange
        case .notRunning: return .red
        }
    }
}

// MARK: - Phone

func qrImage(_ text: String) -> NSImage? {
    let f = CIFilter.qrCodeGenerator()
    f.message = Data(text.utf8)
    f.correctionLevel = "M"
    guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
          let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
    return NSImage(cgImage: cg, size: NSSize(width: out.extent.width, height: out.extent.height))
}

struct PhonePage: View {
    @ObservedObject var model: AppModel
    @State private var busy = false

    var body: some View {
        Page(title: "Phone", subtitle: "Sign in to this Mac from the Omni app on your iPhone.") {
            if model.status?.hasPassword == false {
                Box(title: "First, choose a password") {
                    PasswordForm(model: model, first: true)
                }
            } else {
                connectGroup
                PhonesGroup(model: model)
                TerminalGroup(model: model)
                Box(title: "Password") {
                    PasswordForm(model: model, first: false)
                }
            }
        }
        .task { if model.pair == nil { await model.newCode() } }
    }

    private var connectGroup: some View {
        Box(title: "Connect a phone", footer: "Both the iPhone and this Mac need Tailscale on, signed in to the same account.") {
            HStack(alignment: .top, spacing: 24) {
                // Option 1: scan
                VStack(spacing: 8) {
                    if let p = model.pair {
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            let left = max(0, Int(p.expiresAt / 1000 - ctx.date.timeIntervalSince1970))
                            VStack(spacing: 8) {
                                ZStack {
                                    if let img = qrImage(p.link) {
                                        Image(nsImage: img).interpolation(.none).resizable().scaledToFit()
                                            .frame(width: 170, height: 170)
                                            .padding(8).background(Color.white).clipShape(RoundedRectangle(cornerRadius: 8))
                                            .opacity(left > 0 ? 1 : 0.12)
                                    }
                                    if left == 0 { Button("Show a new code") { generate() } }
                                }
                                Text(left > 0 ? "Code \(spaced(p.code)) · \(left / 60):\(String(format: "%02d", left % 60))" : "Expired")
                                    .font(.callout.monospaced()).foregroundStyle(left > 60 ? Color.secondary : Color.orange)
                            }
                        }
                    } else {
                        RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1)).frame(width: 186, height: 186)
                            .overlay { if busy { ProgressView() } else { Button("Show code") { generate() } } }
                    }
                }
                // Option 2: type it
                VStack(alignment: .leading, spacing: 14) {
                    step(1, "Open **Omni** on your iPhone.")
                    step(2, "Tap **Scan the code on your Mac** and point it here.")
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Or type this address and your password:").font(.callout).foregroundStyle(.secondary)
                        HStack {
                            Text(address).font(.title3.monospaced().weight(.semibold)).textSelection(.enabled)
                            Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(address, forType: .string) } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.borderless).help("Copy")
                        }
                    }
                    if model.status?.tailscale?.ip == nil && model.tailscaleIP == nil {
                        HStack {
                            Text("Tailscale is off on this Mac.").foregroundStyle(.orange)
                            Button("Get Tailscale") { NSWorkspace.shared.open(URL(string: "https://tailscale.com/download/mac")!) }
                        }
                    }
                    if let e = model.pairError { Text(e).foregroundStyle(.red).font(.callout) }
                }
                .padding(.top, 4)
            }
            .padding(16)
        }
    }

    /// What to type on the phone: the Tailscale name (the app tries Omni Connect's port by itself).
    private var address: String {
        let port = model.status?.port ?? ServerManager.defaultPort
        let host = model.status?.address ?? model.status?.tailscale?.ip ?? model.tailscaleIP ?? "—"
        return port == 8790 || host == "—" ? host : "\(host):\(port)"
    }

    private func step(_ n: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n)").font(.callout.bold()).foregroundStyle(.white).frame(width: 20, height: 20).background(Circle().fill(Color.accentColor))
            Text(text)
        }
    }

    private func spaced(_ c: String) -> String { c.count == 6 ? "\(c.prefix(3)) \(c.suffix(3))" : c }

    private func generate() {
        busy = true
        Task { await model.newCode(); busy = false; if model.status == nil { await model.refresh() } }
    }
}

struct PhonesGroup: View {
    @ObservedObject var model: AppModel
    @State private var error: String?

    var body: some View {
        let devices = model.status?.devices ?? []
        Box(title: "Signed-in phones", footer: error) {
            if devices.isEmpty {
                Row(symbol: "iphone", title: "No phones yet", detail: "Scan the code above to add one.", last: true)
            }
            ForEach(devices) { d in
                Row(symbol: "iphone", color: .accentColor, title: d.name ?? "iPhone", detail: seen(d), last: d.id == devices.last?.id) {
                    Button("Sign out") {
                        Task {
                            do { try await model.api.revoke(d.id); error = nil; await model.refresh() }
                            catch { self.error = error.localizedDescription }
                        }
                    }
                }
            }
        }
    }

    private func seen(_ d: Device) -> String {
        guard let ls = d.lastSeen else { return "Signed in" }
        return "Last used " + RelativeDateTimeFormatter().localizedString(for: Date(timeIntervalSince1970: ls / 1000), relativeTo: Date())
    }
}

/// Lets signed-in phones (and the web page) open a shell on this Mac as you.
struct TerminalGroup: View {
    @ObservedObject var model: AppModel
    @State private var on: Bool?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        let setting = model.status?.terminal
        Box(title: "Terminal and tools", footer: error ?? "Turning it off closes anything that's open.") {
            Row(title: "Allow Terminal, Files and Browser from paired devices", detail: detail(setting), last: true) {
                Toggle("", isOn: Binding(get: { on ?? setting?.on ?? false }, set: { save($0) }))
                    .toggleStyle(.switch).labelsHidden().disabled(setting == nil || busy)
            }
        }
    }

    private func detail(_ s: TerminalSetting?) -> String {
        guard let s else { return "Needs Omni's server running." }
        let open = s.open ?? 0
        let base = "Signed-in devices can open a shell, files, local web pages and iOS simulators on this Mac as you."
        return open == 0 ? base : base + (open == 1 ? " 1 terminal is open." : " \(open) terminals are open.")
    }

    private func save(_ value: Bool) {
        on = value
        busy = true
        Task {
            do { _ = try await model.api.setTerminal(on: value); error = nil; await model.refresh() }
            catch { self.error = error.localizedDescription }
            on = nil
            busy = false
        }
    }
}

struct PasswordForm: View {
    @ObservedObject var model: AppModel
    let first: Bool
    @State private var pw1 = ""
    @State private var pw2 = ""
    @State private var message: String?
    @State private var ok = false
    @State private var busy = false
    @State private var changing = false

    var body: some View {
        if !first && !changing {
            Row(symbol: "lock.fill", color: .green, title: "Password is set", detail: message ?? "You type it on the iPhone when signing in without the code.", last: true) {
                Button("Change…") { changing = true; message = nil }
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if first {
                    Text("You'll type this on your iPhone to sign in to this Mac. At least 6 characters.").foregroundStyle(.secondary)
                }
                SecureField(first ? "Password" : "New password", text: $pw1).textFieldStyle(.roundedBorder).frame(maxWidth: 300)
                SecureField("Type it again", text: $pw2).textFieldStyle(.roundedBorder).frame(maxWidth: 300).onSubmit(save)
                HStack {
                    Button(first ? "Save password" : "Change password", action: save)
                        .keyboardShortcut(.defaultAction).disabled(pw1.isEmpty || busy)
                    if !first { Button("Cancel") { changing = false; pw1 = ""; pw2 = ""; message = nil } }
                    if let message { Text(message).foregroundStyle(ok ? .green : .red).font(.callout) }
                }
                if !first { Text("Phones already signed in stay signed in.").font(.callout).foregroundStyle(.secondary) }
            }
            .padding(14)
        }
    }

    private func save() {
        guard pw1.count >= 6 else { ok = false; message = "Use at least 6 characters."; return }
        guard pw1 == pw2 else { ok = false; message = "The two don't match."; return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await model.api.setPassword(pw1)
                ok = true; message = "Password saved."
                pw1 = ""; pw2 = ""; changing = false
                await model.refresh()
                if first { await model.newCode() }
            } catch { ok = false; message = error.localizedDescription }
        }
    }
}

// MARK: - AI tools

struct ToolsPage: View {
    @ObservedObject var model: AppModel
    @State private var checking = false

    var body: some View {
        Page(title: "AI tools", subtitle: "What Omni can use on this Mac. Each tool uses its own sign-in on this Mac.") {
            Box(title: "Coding apps") {
                let tools = model.status?.tools ?? []
                if tools.isEmpty {
                    Row(title: model.status == nil ? "Checking…" : "Update the server to see this list.", last: true)
                }
                ForEach(tools) { t in
                    HStack(spacing: 0) {
                        Row(title: t.name, detail: t.note, last: t.id == tools.last?.id) {
                            StateIcon(ok: t.ready ? true : (t.found ? nil : false))
                        }
                    }
                    .help(t.path ?? "")
                }
            }
            HStack {
                Button { recheck() } label: { Label("Check again", systemImage: "arrow.clockwise") }.disabled(checking)
                if checking { ProgressView().controlSize(.small) }
                Spacer()
            }
            ClaudeAccountsGroup(model: model)
            ModelsGroup(model: model)
        }
    }

    private func recheck() {
        checking = true
        Task { await model.refresh(); checking = false }
    }
}

/// "~/…" for a path in the home folder.
func tildePath(_ p: String) -> String {
    let home = Paths.home.path
    return p == home ? "~" : p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p
}

func samePath(_ a: String, _ b: String) -> Bool {
    URL(fileURLWithPath: a).standardizedFileURL.path == URL(fileURLWithPath: b).standardizedFileURL.path
}

/// Asks for a folder, showing hidden ones (Claude Code keeps its folders in them). Nil when cancelled.
@MainActor func chooseFolder(_ title: String, from start: String?) -> String? {
    let panel = NSOpenPanel()
    panel.title = title
    panel.message = title
    panel.prompt = "Choose"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.showsHiddenFiles = true
    if let start, !start.isEmpty { panel.directoryURL = URL(fileURLWithPath: start).deletingLastPathComponent() } else { panel.directoryURL = Paths.home }
    NSApp.activate(ignoringOtherApps: true)
    return panel.runModal() == .OK ? panel.url?.path : nil
}

/// Each Claude Code sign-in on this Mac (say Personal and Work, each with its own CLAUDE_CONFIG_DIR) as its own
/// app with its own tab on the phone. Saved in the server's config.json; Apply restarts the server to use it.
struct ClaudeAccountsGroup: View {
    @ObservedObject var model: AppModel

    /// An account being edited. Its id stays put while the fields change.
    struct Draft: Identifiable { let id = UUID(); var account: ClaudeAccount }

    @State private var on = false
    @State private var drafts: [Draft] = []
    @State private var found: [FoundClaude] = []
    @State private var savedOn = false
    @State private var saved: [ClaudeAccount] = []
    @State private var loaded = false
    @State private var busy = false
    @State private var message: String?

    private var changed: Bool { on != savedOn || drafts.map(\.account) != saved }
    private var complete: Bool {
        !on || (!drafts.isEmpty && drafts.allSatisfy { !$0.account.name.trimmingCharacters(in: .whitespaces).isEmpty && !$0.account.dir.isEmpty })
    }

    var body: some View {
        Box(title: "Claude accounts", footer: message ?? "Apply restarts Omni's server on this Mac, which stops any reply in progress.") {
            Row(title: "Separate Claude accounts", detail: "Each Claude Code sign-in on this Mac gets its own tab on the phone", last: !on && !changed) {
                Toggle("", isOn: $on).toggleStyle(.switch).labelsHidden().disabled(!loaded || busy)
            }
            if on {
                ForEach($drafts) { $d in
                    ClaudeAccountEditor(account: $d.account) { drafts.removeAll { $0.id == d.id } }
                    Divider().padding(.leading, 14)
                }
                HStack {
                    Menu {
                        let unused = found.filter { f in !drafts.contains { samePath($0.account.dir, f.dir) } }
                        ForEach(unused, id: \.dir) { f in
                            Button("\(f.name ?? "Claude") – \(tildePath(f.dir))") { add(f) }
                        }
                        if !unused.isEmpty { Divider() }
                        Button("Choose a folder…") { addChosen() }
                    } label: {
                        Label("Add an account", systemImage: "plus")
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    Spacer()
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
            }
            if changed {
                if on { Divider() }
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Revert") { revert() }.disabled(busy)
                    Button("Apply") { apply() }.disabled(busy || !complete)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
            }
        }
        .task(id: model.answering) { if model.answering && !loaded { await load() } }
    }

    private func load() async {
        do { fill(try await model.api.claudeAccounts()); loaded = true; message = nil }
        catch { message = error.localizedDescription }
    }

    private func fill(_ s: ClaudeAccountsSetting) {
        on = s.on; savedOn = s.on
        saved = s.accounts; drafts = s.accounts.map { Draft(account: $0) }
        found = s.found ?? []
    }

    private func revert() {
        on = savedOn; drafts = saved.map { Draft(account: $0) }; message = nil
    }

    private func add(_ f: FoundClaude) {
        drafts.append(Draft(account: ClaudeAccount(name: f.name ?? "Claude", short: f.short, dir: f.dir, appDir: f.appDir)))
    }

    private func addChosen() {
        guard let dir = chooseFolder("Choose the account's Claude Code folder", from: nil) else { return }
        if drafts.contains(where: { samePath($0.account.dir, dir) }) { message = "\(tildePath(dir)) is already in the list."; return }
        if let f = found.first(where: { samePath($0.dir, dir) }) { return add(f) }
        let word = URL(fileURLWithPath: dir).lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        drafts.append(Draft(account: ClaudeAccount(name: "Claude \(word)", short: word, dir: dir, appDir: nil)))
    }

    private func apply() {
        busy = true; message = nil
        let list = drafts.map { d -> ClaudeAccount in
            var a = d.account
            a.name = a.name.trimmingCharacters(in: .whitespaces)
            a.short = a.short?.trimmingCharacters(in: .whitespaces)
            return a
        }
        Task {
            defer { busy = false }
            do {
                fill(try await model.api.setClaudeAccounts(on: on, accounts: list))
                // The server reads the setting when it starts.
                model.server.restart()
                if await model.waitForServer() {
                    message = "Applied."
                    await model.refresh()
                } else {
                    message = "Saved. The server uses it once it's running again."
                }
            } catch { message = error.localizedDescription }
        }
    }
}

/// One account: its name and short label, its Claude Code folder, and its Claude app folder if it has its own.
struct ClaudeAccountEditor: View {
    @Binding var account: ClaudeAccount
    let remove: () -> Void

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("Name").foregroundStyle(.secondary)
                HStack {
                    TextField("Claude Work", text: $account.name).textFieldStyle(.roundedBorder)
                    TextField("Short label", text: Binding(get: { account.short ?? "" }, set: { account.short = $0.isEmpty ? nil : $0 }))
                        .textFieldStyle(.roundedBorder).frame(width: 110)
                        .help("The tab's name on the phone, e.g. Work")
                    Button("Remove", action: remove)
                }
            }
            GridRow {
                Text("Folder").foregroundStyle(.secondary)
                    .help("The account's Claude Code folder, as its CLAUDE_CONFIG_DIR")
                HStack {
                    path(account.dir)
                    Spacer(minLength: 8)
                    Button("Choose…") { if let d = chooseFolder("Choose the account's Claude Code folder", from: account.dir) { account.dir = d } }
                }
            }
            GridRow {
                Text("Claude app").foregroundStyle(.secondary)
                    .help("Optional: the Claude desktop app's own data folder for this account, if it has one")
                HStack {
                    if let a = account.appDir { path(a) } else { Text("None").foregroundStyle(.secondary) }
                    Spacer(minLength: 8)
                    if account.appDir != nil { Button("Clear") { account.appDir = nil } }
                    Button("Choose…") { if let d = chooseFolder("Choose the Claude app's folder for this account", from: account.appDir ?? account.dir) { account.appDir = d } }
                }
            }
        }
        .padding(14)
    }

    private func path(_ p: String) -> some View {
        Text(tildePath(p)).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
    }
}

struct ModelsGroup: View {
    @ObservedObject var model: AppModel
    @State private var name = ""
    @State private var base = "http://127.0.0.1:8080/v1"
    @State private var modelId = ""
    @State private var key = ""
    @State private var message: String?
    @State private var adding = false
    @State private var busy = false

    var body: some View {
        let list = model.status?.localModels ?? []
        Box(title: "Local models", footer: message ?? "Any OpenAI-compatible server works: llama.cpp, LM Studio, Ollama. They show up in Omni's Assistants tab.") {
            if list.isEmpty && !adding {
                Row(symbol: "cpu", title: "No local models yet", last: false)
            }
            ForEach(list) { a in
                Row(title: a.name ?? a.id, detail: [a.base, a.model].compactMap { $0 }.joined(separator: " · "), detailMono: true) {
                    StateIcon(ok: a.status == "ready" ? true : (a.status == nil ? nil : false)).help(a.error ?? "")
                    Button("Remove") {
                        Task {
                            do { try await model.api.removeAssistant(a.id); await model.refresh() }
                            catch { message = error.localizedDescription }
                        }
                    }
                }
            }
            if adding {
                VStack(alignment: .leading, spacing: 8) {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                        GridRow { Text("Name"); TextField("My model", text: $name).textFieldStyle(.roundedBorder) }
                        GridRow { Text("Address"); TextField("http://127.0.0.1:8080/v1", text: $base).textFieldStyle(.roundedBorder) }
                        GridRow { Text("Model"); TextField("e.g. qwen3-coder", text: $modelId).textFieldStyle(.roundedBorder) }
                        GridRow { Text("API key"); SecureField("Only if the server needs one", text: $key).textFieldStyle(.roundedBorder) }
                    }
                    HStack {
                        Button("Add") { add() }.keyboardShortcut(.defaultAction).disabled(name.isEmpty || base.isEmpty || busy)
                        Button("Cancel") { adding = false; message = nil }
                    }
                }
                .padding(14)
            } else {
                HStack { Button { adding = true } label: { Label("Add a local model", systemImage: "plus") }.buttonStyle(.borderless); Spacer() }
                    .padding(.horizontal, 14).padding(.vertical, 10)
            }
        }
    }

    private func add() {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await model.api.addAssistant(name: name.trimmingCharacters(in: .whitespaces), base: base.trimmingCharacters(in: .whitespaces),
                                                 model: modelId.trimmingCharacters(in: .whitespaces), key: key)
                name = ""; modelId = ""; key = ""; message = nil; adding = false
                await model.refresh()
            } catch { message = error.localizedDescription }
        }
    }
}

// MARK: - Notifications

struct NotificationsPage: View {
    @ObservedObject var model: AppModel
    @State private var keyFile: URL?
    @State private var teamId = ""
    @State private var message: String?
    @State private var ok = false
    @State private var busy = false

    var body: some View {
        let p = model.status?.push
        Page(title: "Notifications", subtitle: "Get a notification on your iPhone when a chat finishes or needs you, even with Omni closed.") {
            Box {
                if p?.ready == true {
                    Row(title: "Notifications are on", detail: "\(p?.devices ?? 0) phone\(p?.devices == 1 ? "" : "s") will get them.", last: true) {
                        StateIcon(ok: true)
                    }
                } else {
                    Row(title: "Not set up yet", detail: p?.error?.isEmpty == false ? p?.error : "Phones only get notified while Omni is open.", last: true) {
                        StateIcon(ok: false)
                    }
                }
            }
            Box(title: p?.ready == true ? "Use a different key" : "Set it up",
                  footer: "The key and Team ID come from whoever publishes your copy of the Omni iPhone app. They're stored only on this Mac.") {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Text("1").font(.callout.bold()).foregroundStyle(.white).frame(width: 20, height: 20).background(Circle().fill(Color.accentColor))
                        Button(keyFile == nil ? "Choose the key file…" : "Choose another…") { choose() }
                        Text(keyFile?.lastPathComponent ?? "AuthKey_XXXXXXXXXX.p8").font(.callout.monospaced()).foregroundStyle(keyFile == nil ? .secondary : .primary)
                    }
                    HStack(spacing: 10) {
                        Text("2").font(.callout.bold()).foregroundStyle(.white).frame(width: 20, height: 20).background(Circle().fill(Color.accentColor))
                        TextField("Team ID (10 letters and numbers)", text: $teamId).textFieldStyle(.roundedBorder).frame(width: 260)
                    }
                    HStack(spacing: 10) {
                        Text("3").font(.callout.bold()).foregroundStyle(.white).frame(width: 20, height: 20).background(Circle().fill(Color.accentColor))
                        Button("Turn on notifications") { send() }.keyboardShortcut(.defaultAction).disabled(keyFile == nil || teamId.count < 10 || busy)
                        if busy { ProgressView().controlSize(.small) }
                    }
                    if let message { Text(message).foregroundStyle(ok ? .green : .red).font(.callout).textSelection(.enabled) }
                }
                .padding(14)
            }
        }
        .onAppear { if teamId.isEmpty { teamId = model.status?.push?.teamId ?? "" } }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.title = "Choose the push key (AuthKey_XXXXXXXXXX.p8)"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if let t = UTType(filenameExtension: "p8") { panel.allowedContentTypes = [t] }
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let u = panel.url { keyFile = u; message = nil }
    }

    private func send() {
        guard let keyFile else { return }
        let name = keyFile.deletingPathExtension().lastPathComponent
        let keyId = name.range(of: #"[A-Z0-9]{10}$"#, options: .regularExpression).map { String(name[$0]) } ?? ""
        guard let pem = try? String(contentsOf: keyFile, encoding: .utf8) else { ok = false; message = "Couldn't read that file."; return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await model.api.pushKey(pem: pem, keyId: keyId, teamId: teamId.trimmingCharacters(in: .whitespaces))
                ok = true; message = "Notifications are on."; self.keyFile = nil
                await model.refresh()
            } catch { ok = false; message = error.localizedDescription }
        }
    }
}

// MARK: - This Mac

struct MacPage: View {
    @ObservedObject var model: AppModel
    @ObservedObject var server: ServerManager
    @State private var name = ""
    @State private var nameSaved = false
    @State private var portText = ""
    @State private var showLogs = false

    var body: some View {
        Page(title: "This Mac", subtitle: "How Omni Connect runs here.") {
            Box(title: "Omni Connect") {
                Row(title: server.running ? (model.answering ? "Running" : "Starting…") : "Stopped",
                    detail: server.lastError ?? "Port \(server.port) · always on in the background, even when this app is closed") {
                    StateIcon(ok: server.running ? (model.answering ? true : nil) : false)
                    Button("Restart") { server.restart() }
                }
                Row(title: "Show in the menu bar at login", detail: model.loginError ?? "The server starts at login either way.") {
                    Toggle("", isOn: Binding(get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) })).toggleStyle(.switch).labelsHidden()
                }
                Row(title: "Server log", last: true) {
                    Button("Show") { NotificationCenter.default.post(name: .omniShowLogs, object: nil) }
                }
            }
            Box(title: "Name", footer: "Shown at the top of Omni on your iPhone.") {
                HStack {
                    TextField("This Mac's name", text: $name).textFieldStyle(.roundedBorder).onSubmit(saveName)
                    Button(nameSaved ? "Saved" : "Save", action: saveName)
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || name == model.status?.name)
                }
                .padding(14)
            }
            Box(title: "Advanced", footer: "Change the port only if another app uses \(ServerManager.defaultPort). Phones then need the new address.") {
                Row(title: "Port") {
                    TextField("\(ServerManager.defaultPort)", text: $portText).textFieldStyle(.roundedBorder).frame(width: 80)
                    Button("Apply") { if let p = Int(portText) { model.changePort(p) } }
                        .disabled(Int(portText).map { !(1024...65535).contains($0) || $0 == server.port } ?? true)
                }
                Row(title: "Data folder", detail: Paths.dataDir.path, detailMono: true, last: true) {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Paths.dataDir]) }
                }
            }
        }
        .onAppear { portText = String(server.port); if name.isEmpty { name = model.status?.name ?? "" } }
        .onChange(of: model.status?.name) { _, n in if name.isEmpty { name = n ?? "" } }
    }

    private func saveName() {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        Task {
            do { try await model.api.setName(n); nameSaved = true; await model.refresh() } catch {}
        }
    }
}

extension Notification.Name {
    static let omniShowLogs = Notification.Name("OmniShowLogs")
}
