import SwiftUI
import UIKit

// The panel beside a chat, as in the Claude app: tabs across its top for a terminal, the chat's changes, its files, a
// browser, an iOS simulator, a side chat and the chat's background tasks. On the Mac it sits to the right of the chat,
// split off by one thin line, in the same grey; on iPhone it covers the screen. Each chat keeps its own tabs.

enum PanelKind: String, Codable, CaseIterable {
    case changes, browser, files, terminal, simulator, sideChat, tasks

    var title: String {
        switch self {
        case .changes: "Changes"
        case .browser: "Browser"
        case .files: "Files"
        case .terminal: "Terminal"
        case .simulator: "iOS Simulator"
        case .sideChat: "Side chat"
        case .tasks: "Background tasks"
        }
    }
    var icon: String {
        switch self {
        case .changes: "plus.forwardslash.minus"
        case .browser: "globe"
        case .files: "folder"
        case .terminal: "terminal"
        case .simulator: "iphone"
        case .sideChat: "bubble.left.and.bubble.right"
        case .tasks: "square.stack.3d.up"
        }
    }
    var shortcut: String? {
        switch self {
        case .changes: "⇧⌘D"
        case .browser: "⇧⌘B"
        case .files: "⇧⌘F"
        case .terminal: "⌃`"
        case .sideChat: "⌘;"
        default: nil
        }
    }
    /// There can be several of these open at once; the others have one tab each.
    var many: Bool { self == .terminal || self == .browser }
}

/// One tab. What's in it (the shell's screen, the web page…) lives here, so it's still there after looking at another.
@Observable @MainActor
final class PanelTab: Identifiable {
    let id = UUID().uuidString
    let kind: PanelKind
    /// The folder it belongs to: the chat's.
    let folder: String
    var terminal: PanelTerminal?
    var browser: BrowserPage?
    var files: FilesModel?
    var changes: ChangesModel?
    var simulator: SimulatorModel?
    /// The side chat, once its first message is sent.
    var chatId: String?

    init(_ kind: PanelKind, folder: String) { self.kind = kind; self.folder = folder }

    var title: String {
        switch kind {
        case .terminal: terminal?.title ?? kind.title
        case .browser: browser?.tabTitle ?? kind.title
        case .files: files?.tabTitle ?? kind.title
        case .simulator: simulator?.tabTitle ?? kind.title
        default: kind.title
        }
    }

    /// Lets go of whatever it holds open. The shell itself is closed separately (`SidePanel.close`).
    func end() {
        browser?.end()
        simulator?.disconnect()
    }
}

/// A chat's tabs, and whether its panel is open.
@Observable @MainActor
final class PanelGroup {
    var open = false
    var tabs: [PanelTab] = []
    var selected: String?
    var current: PanelTab? { tabs.first { $0.id == selected } ?? tabs.last }
}

@Observable @MainActor
final class SidePanel {
    @ObservationIgnored weak var app: AppModel?
    private(set) var groups: [String: PanelGroup] = [:]
    /// What the Mac offers: nil until it has answered.
    private(set) var info: PanelInfo?
    /// The Mac's Omni is older than the panel: only Terminal works there.
    private(set) var outdated = false
    /// The whole chat side of the window, instead of the part beside the chat.
    var expanded = false
    var width: CGFloat = { let w = UserDefaults.standard.double(forKey: "panelWidth"); return w > 0 ? w : 560 }()
    /// Where the list of chats ends (Mac): the panel never covers it.
    var sidebar: CGFloat = 0
    /// The folder the new-chat screen is set to.
    var newChatFolder = ""
    /// The open chat itself, for its background tasks.
    @ObservationIgnored weak var chatModel: ChatModel? { didSet { chatStamp += 1 } }
    private(set) var chatStamp = 0
    /// The chat whose tabs are showing: the open one, "new" on the new-chat screen, nil beside an assistant.
    var key: String? {
        guard let last = app?.path.last else { return "new" }
        return last.hasPrefix("assistant:") ? nil : last
    }

    init() {
        guard let d = UserDefaults.standard.data(forKey: "panelTabs"), let saved = try? JSONDecoder().decode([String: Saved].self, from: d) else { return }
        for (k, s) in saved {
            let g = PanelGroup()
            g.tabs = s.tabs.compactMap { t in restore(t) }
            #if targetEnvironment(macCatalyst)
            g.open = s.open && !g.tabs.isEmpty
            #endif
            if let i = s.selected, g.tabs.indices.contains(i) { g.selected = g.tabs[i].id }
            groups[k] = g
        }
    }

    func group(_ key: String) -> PanelGroup {
        if let g = groups[key] { return g }
        let g = PanelGroup()
        groups[key] = g
        return g
    }
    /// Reading only: never makes one, so it's safe while drawing.
    var currentGroup: PanelGroup? { key.flatMap { groups[$0] } }
    var isOpen: Bool { currentGroup?.open == true }

    /// The folder new tabs start in.
    var folder: String {
        guard let key else { return "" }
        if key == "new" { return newChatFolder }
        return app?.session(key)?.cwd ?? (chatModel?.id == key ? chatModel?.summary?.cwd : nil) ?? ""
    }

    // MARK: Opening and closing

    func toggle() {
        guard let key else { return }
        let g = group(key)
        g.open.toggle()
        if !g.open { expanded = false }
        save()
    }

    func hide() {
        currentGroup?.open = false
        expanded = false
        save()
    }

    /// Shows a kind of tab. `another`: from the + card, where Terminal and Browser always start a new one.
    @discardableResult
    func show(_ kind: PanelKind, another: Bool = false, folder: String? = nil) -> PanelTab? {
        guard let key, let app else { return nil }
        let g = group(key)
        let tab: PanelTab
        if !(another && kind.many), let t = (g.current?.kind == kind ? g.current : g.tabs.last { $0.kind == kind }) {
            tab = t
        } else {
            tab = PanelTab(kind, folder: folder ?? self.folder)
            switch kind {
            case .terminal:
                let t = PanelTerminal(app: app, folder: tab.folder)
                tab.terminal = t
                t.create()
            case .browser: tab.browser = BrowserPage(app: app)
            case .files: tab.files = FilesModel(app: app, root: tab.folder)
            case .changes: tab.changes = ChangesModel(app: app, folder: tab.folder)
            case .simulator: tab.simulator = SimulatorModel(app: app)
            case .sideChat, .tasks: break
            }
            g.tabs.append(tab)
        }
        g.selected = tab.id
        g.open = true
        save()
        if info == nil { Task { await check() } }
        return tab
    }

    /// A shell that's already running on the Mac.
    func showTerminal(_ id: String) {
        guard let key, let app else { return }
        let g = group(key)
        if let t = g.tabs.first(where: { $0.terminal?.id == id }) { g.selected = t.id }
        else {
            let t = PanelTab(.terminal, folder: app.terminals.first { $0.id == id }?.cwd ?? folder)
            t.terminal = PanelTerminal(app: app, folder: t.folder, id: id)
            g.tabs.append(t)
            g.selected = t.id
        }
        g.open = true
        save()
    }

    /// A file from the chat or the Changes tab.
    func showFile(_ path: String) { show(.files)?.files?.openFile(path) }

    /// A link that asked for its own window.
    func addBrowser(_ page: BrowserPage) {
        guard let key else { return }
        let g = group(key)
        let t = PanelTab(.browser, folder: folder)
        t.browser = page
        g.tabs.insert(t, at: (g.tabs.firstIndex { $0.id == g.selected } ?? g.tabs.count - 1) + 1)
        g.selected = t.id
        page.onClose = { [weak self, weak t] in if let t { self?.close(t) } }
        save()
    }

    func select(_ tab: PanelTab) {
        currentGroup?.selected = tab.id
        save()
    }

    func close(_ tab: PanelTab) {
        guard let g = groups.values.first(where: { $0.tabs.contains { $0.id == tab.id } }), let i = g.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        if g.current?.id == tab.id { g.selected = (g.tabs.indices.contains(i + 1) ? g.tabs[i + 1] : i > 0 ? g.tabs[i - 1] : nil)?.id }
        g.tabs.remove(at: i)
        tab.end()
        if let t = tab.terminal { Task { await t.close() } }
        // The last tab closed takes the panel with it.
        if g.tabs.isEmpty { g.open = false; expanded = false }
        save()
    }

    /// The new-chat screen's chat has started: its tabs go along with it.
    func adoptNewChat(_ id: String) {
        guard let g = groups["new"], !g.tabs.isEmpty, groups[id]?.tabs.isEmpty != false else { return }
        groups[id] = g
        groups["new"] = nil
        save()
    }

    // MARK: What the Mac offers

    func check() async {
        guard let api = app?.api else { return }
        do {
            let i: PanelInfo = try await api.get("/api/panel")
            if i != info { info = i }
            outdated = false
        } catch let e as APIError where e.status == 404 { outdated = true } catch {}
    }

    /// Omni came back to the front, or left it.
    func active(_ on: Bool) {
        for t in groups.values.flatMap(\.tabs) {
            if on { t.terminal?.resume(); t.browser?.resume() } else { t.terminal?.pause(); t.simulator?.disconnect() }
        }
        if on { for g in groups.values where g.open { g.current?.simulator?.resume() } }
    }

    func saveWidth() { UserDefaults.standard.set(Double(width), forKey: "panelWidth") }

    // MARK: Kept between launches

    private struct Saved: Codable {
        struct Tab: Codable { var kind: PanelKind; var folder: String; var arg: String? }
        var open: Bool; var tabs: [Tab]; var selected: Int?
    }
    @ObservationIgnored private var unfinished: [(PanelTab, String?)] = []

    private func restore(_ t: Saved.Tab) -> PanelTab? {
        if t.kind == .terminal || t.kind == .sideChat, t.arg == nil { return nil }
        let tab = PanelTab(t.kind, folder: t.folder)
        if t.kind == .sideChat { tab.chatId = t.arg }
        unfinished.append((tab, t.arg))
        return tab
    }

    /// The saved tabs get their contents once there's an app to ask.
    func attach(_ app: AppModel) {
        self.app = app
        for (tab, arg) in unfinished {
            switch tab.kind {
            case .terminal: tab.terminal = PanelTerminal(app: app, folder: tab.folder, id: arg)
            case .browser: tab.browser = BrowserPage(app: app, start: arg)
            case .files: tab.files = FilesModel(app: app, root: tab.folder)
            case .changes: tab.changes = ChangesModel(app: app, folder: tab.folder)
            case .simulator: tab.simulator = SimulatorModel(app: app)
            case .sideChat, .tasks: break
            }
        }
        unfinished = []
    }

    func save() {
        // The most recent chats are enough; an empty panel needs no remembering.
        let order = Dictionary(uniqueKeysWithValues: (app?.sessions ?? []).prefix(400).enumerated().map { ($1.id, $0) })
        let keep = groups.filter { !$0.value.tabs.isEmpty }.sorted { (order[$0.key] ?? -1) < (order[$1.key] ?? -1) }.prefix(60)
        let out = keep.reduce(into: [String: Saved]()) { r, e in
            r[e.key] = Saved(open: e.value.open,
                             tabs: e.value.tabs.map { t in
                                 Saved.Tab(kind: t.kind, folder: t.folder, arg: t.terminal?.id ?? t.browser?.address ?? t.chatId)
                             },
                             selected: e.value.tabs.firstIndex { $0.id == e.value.selected })
        }
        if let d = try? JSONEncoder().encode(out) { UserDefaults.standard.set(d, forKey: "panelTabs") }
    }
}

struct PanelInfo: Codable, Equatable {
    var allowed: Bool
    /// This app runs on the Mac it talks to, so `localhost` is the same place for both.
    var sameMac: Bool
    var simulator: Bool
}

// MARK: - The panel on screen

/// Tabs on top, the open one's content under them.
struct SidePanelView: View {
    @Environment(AppModel.self) private var app
    @State private var adding = false
    @State private var tabsWidth: CGFloat = 0
    /// A terminal about to be closed while something runs in it.
    @State private var ending: PanelTab?

    static let barHeight: CGFloat = 52

    var body: some View {
        let panel = app.panel
        VStack(spacing: 0) {
            bar
            Group {
                if let g = panel.currentGroup, let t = g.current {
                    PanelContent(tab: t).id(t.id)
                } else {
                    PanelStart()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .floatingCards()
        .confirmationDialog("Close this terminal?", isPresented: Binding(get: { ending != nil }, set: { if !$0 { ending = nil } }), titleVisibility: .visible, presenting: ending) { t in
            Button("Close Terminal", role: .destructive) { panel.close(t) }
        } message: { t in
            Text("\(t.terminal?.session?.command ?? "Something") is still running in it, and closing ends it.")
        }
        .task { await panel.check() }
    }

    private var bar: some View {
        let panel = app.panel, g = panel.currentGroup
        return HStack(spacing: 2) {
            // Only as wide as its tabs, so the + sits right after them, and stays put when they have to scroll.
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(g?.tabs ?? []) { t in
                            PanelTabChip(tab: t, selected: t.id == g?.current?.id, choose: { panel.select(t) }, close: { close(t) }).id(t.id)
                        }
                    }
                    .fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { tabsWidth = $0 }
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .frame(maxWidth: tabsWidth)
                .onChange(of: g?.current?.id) { _, id in if let id { withAnimation(.snappy(duration: 0.2)) { reader.scrollTo(id) } } }
                // A new tab only has its place once it's been laid out.
                .onChange(of: tabsWidth) { _, _ in if let id = g?.current?.id { DispatchQueue.main.async { reader.scrollTo(id) } } }
            }
            .padding(.leading, 10)
            Button { adding.toggle() } label: { PanelIcon("plus") }
                .buttonStyle(.plain)
                .accessibilityLabel("Open a tab")
                .floatingCard(isOpen: $adding, width: PanelCard.width, below: true) { _, height in
                    PanelCard(maxHeight: height) { adding = false }
                }
            Spacer(minLength: 4)
            PanelMenu(close: close)
            Rectangle().fill(Color(.separator)).frame(width: 1, height: 16).padding(.horizontal, 5)
            #if targetEnvironment(macCatalyst)
            Button { withAnimation(.snappy(duration: 0.22)) { panel.expanded.toggle() } } label: {
                PanelIcon(panel.expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(panel.expanded ? "Show the chat too" : "Fill the window")
            Button { panel.hide() } label: { PanelIcon("sidebar.right") }
                .buttonStyle(.plain)
                .accessibilityLabel("Close panel")
            #else
            Button { panel.hide() } label: { PanelIcon("xmark") }
                .buttonStyle(.plain)
                .accessibilityLabel("Close panel")
            #endif
        }
        .padding(.trailing, 8)
        .frame(height: Self.barHeight)
    }

    private func close(_ t: PanelTab) {
        if t.terminal?.busy == true { ending = t } else { app.panel.close(t) }
    }
}

/// A tab's chip: outlined when it's the open one.
private struct PanelTabChip: View {
    let tab: PanelTab
    let selected: Bool
    let choose: () -> Void
    let close: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: choose) {
                HStack(spacing: 7) {
                    Image(systemName: tab.kind.icon).font(.system(size: 12, weight: .medium)).frame(width: 16)
                    Text(tab.title).font(.system(size: PanelLook.text, weight: .medium)).lineLimit(1).frame(maxWidth: 170, alignment: .leading).fixedSize()
                }
                .foregroundStyle(selected ? Color.primary : .secondary)
                .frame(minHeight: PanelLook.control)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            if selected || hover {
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                        .frame(width: 18, height: PanelLook.control)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close \(tab.title)")
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, selected || hover ? 6 : 10)
        .background(Color.primary.opacity(selected ? 0.05 : hover ? 0.07 : 0), in: shape)
        .overlay { if selected { shape.strokeBorder(Color.primary.opacity(0.16), lineWidth: 1) } }
        .contentShape(shape)
        .onHover { hover = $0 }
    }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 9, style: .continuous) }
}

/// Sizes shared by the panel's rows and buttons: closer together with a pointer, bigger under a finger.
enum PanelLook {
    #if targetEnvironment(macCatalyst)
    static let text: CGFloat = 13, control: CGFloat = 30, row: CGFloat = 28
    #else
    static let text: CGFloat = 15, control: CGFloat = 36, row: CGFloat = 40
    #endif
    static let added = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.36, green: 0.79, blue: 0.48, alpha: 1) : UIColor(red: 0.10, green: 0.50, blue: 0.22, alpha: 1) })
    static let removed = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.96, green: 0.44, blue: 0.42, alpha: 1) : UIColor(red: 0.80, green: 0.15, blue: 0.14, alpha: 1) })
}

/// A plain grey icon that lights up under the pointer.
struct PanelIcon: View {
    let name: String
    var on = false
    @State private var hover = false
    init(_ name: String, on: Bool = false) { self.name = name; self.on = on }
    var body: some View {
        Image(systemName: name)
            .font(.system(size: PanelLook.text, weight: .medium))
            .foregroundStyle(hover || on ? Color.primary : .secondary)
            .frame(width: PanelLook.control, height: PanelLook.control)
            .background(Color.primary.opacity(hover || on ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
    }
}

/// "+942 −82"
struct DiffCount: View {
    let added: Int, removed: Int
    var body: some View {
        HStack(spacing: 5) {
            if added > 0 || removed == 0 { Text("+\(added)").foregroundStyle(PanelLook.added) }
            if removed > 0 { Text("−\(removed)").foregroundStyle(PanelLook.removed) }
        }
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement()
        .accessibilityLabel("\(added) lines added, \(removed) removed")
    }
}

// MARK: - What can be opened

/// The rows of the + card, and of a panel with nothing in it yet.
private struct PanelChoices: View {
    let chosen: () -> Void
    @Environment(AppModel.self) private var app
    @State private var counts: (added: Int, removed: Int)?

    var body: some View {
        let panel = app.panel
        VStack(alignment: .leading, spacing: 0) {
            ForEach([PanelKind.changes, .browser, .files, .terminal, .simulator], id: \.self) { k in
                if k != .simulator || panel.info?.simulator != false { row(k) }
            }
            PickerCardDivider()
            row(.sideChat)
            if panel.key != "new" { row(.tasks) }
            // Shells left running on the Mac, opened here or from another device.
            let mine = Set((panel.currentGroup?.tabs ?? []).compactMap { $0.terminal?.id })
            let others = app.terminals.filter { !mine.contains($0.id) }.prefix(5)
            if !others.isEmpty {
                PickerCardDivider()
                Text("Open terminals").font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 4)
                ForEach(others) { t in
                    Button { chosen(); panel.showTerminal(t.id) } label: {
                        line(icon: "terminal", title: t.title) { Text(t.shortFolder).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary) }
                    }
                    .buttonStyle(CardRowStyle())
                }
            }
        }
        .task {
            await panel.check()
            await app.loadTerminals()
            guard let api = app.api, !panel.folder.isEmpty,
                  let r: ChangesResponse = try? await api.get("/api/changes?cwd=" + API.escape(panel.folder)) else { return }
            counts = (r.repos.reduce(0) { $0 + $1.added }, r.repos.reduce(0) { $0 + $1.removed })
        }
    }

    private func row(_ k: PanelKind) -> some View {
        Button { chosen(); app.panel.show(k, another: true) } label: {
            line(icon: k.icon, title: k.title) {
                HStack(spacing: 10) {
                    if k == .changes, let c = counts, c.added + c.removed > 0 { DiffCount(added: c.added, removed: c.removed) }
                    #if targetEnvironment(macCatalyst)
                    if let s = k.shortcut { Text(s).foregroundStyle(.tertiary) }
                    #endif
                }
            }
        }
        .buttonStyle(CardRowStyle())
    }

    private func line<T: View>(icon: String, title: String, @ViewBuilder trailing: () -> T) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 14)).foregroundStyle(.secondary).frame(width: 20)
            Text(title).foregroundStyle(.primary).lineLimit(1).layoutPriority(1)
            Spacer(minLength: 10)
            trailing().font(.footnote)
        }
        .font(.callout)
    }
}

private struct PanelCard: View {
    static let width: CGFloat = 290
    let maxHeight: CGFloat
    let close: () -> Void
    var body: some View {
        PickerCard(width: Self.width) {
            CardList(maxHeight: maxHeight - 12) { PanelChoices(chosen: close) }
        }
    }
}

/// The panel before anything is open in it.
private struct PanelStart: View {
    var body: some View {
        PanelChoices(chosen: {})
            .frame(maxWidth: 300)
            .padding(.bottom, 60)
            .padding(.horizontal, 20)
    }
}

/// Something the panel has to say instead of its content: why it can't show it, and what to do.
struct PanelMessage: View {
    let icon: String
    let title: String
    var text: String? = nil
    var button: String? = nil
    var act: () -> Void = {}
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 26, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            if let text { Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled) }
            if let button { Button(button, action: act).buttonStyle(.bordered).padding(.top, 4) }
        }
        .frame(maxWidth: 360)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PanelContent: View {
    let tab: PanelTab
    @Environment(AppModel.self) private var app

    var body: some View {
        let panel = app.panel
        if panel.info?.allowed == false, tab.kind != .sideChat, tab.kind != .tasks {
            PanelMessage(icon: "lock", title: "Turned off on your Mac",
                         text: "On the Mac, open Omni Connect › Settings › Phone and turn on “Allow Terminal, Files and Browser from paired devices”.",
                         button: "Check Again") { Task { await panel.check() } }
        } else if panel.outdated, ![.terminal, .sideChat, .tasks].contains(tab.kind) {
            PanelMessage(icon: "arrow.down.circle", title: "Your Mac needs the new Omni Connect",
                         text: "\(tab.kind.title) works once Omni Connect on the Mac is updated.",
                         button: "Check Again") { Task { await panel.check() } }
        } else {
            switch tab.kind {
            case .terminal: if let t = tab.terminal { PanelTerminalView(terminal: t) }
            case .browser: if let b = tab.browser { BrowserView(page: b) }
            case .files: if let f = tab.files { FilesView(model: f) }
            case .changes: if let c = tab.changes { ChangesView(model: c) }
            case .simulator: if let s = tab.simulator { SimulatorPanel(model: s) }
            case .sideChat: SideChat(tab: tab)
            case .tasks: BackgroundTasksView()
            }
        }
    }
}

/// The ⋯ at the right of the tabs: what can be done with the open one.
private struct PanelMenu: View {
    let close: (PanelTab) -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        let panel = app.panel
        if let t = panel.currentGroup?.current {
            if let b = t.browser, let u = b.web.url ?? b.url {
                Button { UIApplication.shared.open(u) } label: { PanelIcon("arrow.up.forward.square") }
                    .buttonStyle(.plain)
                    .disabled(b.isBridged)
                    .opacity(b.isBridged ? 0.35 : 1)
                    .accessibilityLabel("Open in your browser")
            }
            Menu {
                switch t.kind {
                case .terminal: t.terminal.map { TerminalMenuItems(terminal: $0) }
                case .browser: t.browser.map { BrowserMenuItems(page: $0) }
                case .files: t.files.map { FilesMenuItems(model: $0) }
                case .changes: Button("Refresh", systemImage: "arrow.clockwise") { Task { await t.changes?.load() } }
                case .simulator: t.simulator.map { SimulatorMenuItems(model: $0) }
                case .sideChat: if let id = t.chatId { Button("Open as a Full Chat", systemImage: "arrow.up.left.and.arrow.down.right") { app.path = [id] } }
                case .tasks: EmptyView()
                }
                Section {
                    Button("Close Tab", systemImage: "xmark") { close(t) }
                    if let g = panel.currentGroup, g.tabs.count > 1 {
                        Button("Close Other Tabs") { for o in g.tabs where o.id != t.id && o.terminal?.busy != true { panel.close(o) } }
                    }
                }
            } label: { PanelIcon("ellipsis") }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityLabel("Tab options")
        }
    }
}

// MARK: - Side chat and background tasks

/// A second chat beside the first, in the same folder: the new-chat box until something's sent, then the chat.
private struct SideChat: View {
    let tab: PanelTab
    @Environment(AppModel.self) private var app

    var body: some View {
        NavigationStack {
            Group {
                if let id = tab.chatId { ChatView(id: id).id(id) }
                else { NewChatView(embedded: true, side: SideChatStart(folder: tab.folder, app: app.panel.key.flatMap { $0 == "new" ? nil : appForId($0) })) }
            }
            .toolbar(.hidden, for: .navigationBar)
        }
        .environment(\.sideChatOpened) { id in tab.chatId = id; app.panel.save() }
    }
}

struct SideChatStart: Equatable { var folder: String; var app: String? }

/// Set inside the panel: a chat that starts (or is copied) there stays there instead of taking over the window.
extension EnvironmentValues {
    @Entry var sideChatOpened: ((String) -> Void)? = nil
}

/// The chat's agents, running ones first, and how many background commands it waits on.
private struct BackgroundTasksView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let _ = app.panel.chatStamp
        let chat = app.panel.chatModel
        let agents = (chat?.agents.values.map { $0 } ?? []).sorted { ($0.running ? 1 : 0, $0.startedAt ?? 0) > ($1.running ? 1 : 0, $1.startedAt ?? 0) }
        let waiting = chat?.waitingOn
        if agents.isEmpty, waiting == nil {
            PanelMessage(icon: PanelKind.tasks.icon, title: "No background tasks", text: "Agents this chat starts, and what they're doing, show up here.")
        } else if let chat {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let waiting {
                        HStack(spacing: 8) { Spinner(size: 12); Text(waiting) }.font(.footnote).foregroundStyle(.secondary).padding(.vertical, 4)
                    }
                    ForEach(agents) { a in
                        SubagentRow(item: Item(kind: "agent", toolId: a.id, summary: a.description), agent: a, chatId: chat.id)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
            }
        }
    }
}

// MARK: - Where it sits

#if targetEnvironment(macCatalyst)
/// Mac: the window, and the open chat's panel down its right side. It's beside the split view rather than in it:
/// Catalyst only shows a navigation stack in there, and nothing next to one.
struct PanelSplit<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(AppModel.self) private var app
    @State private var window: CGFloat = 1440
    @State private var dragFrom: CGFloat?

    /// What the chat and the panel share.
    private var total: CGFloat { max(340, window - app.panel.sidebar) }
    private var partWidth: CGFloat { min(max(app.panel.width, 330), total - 370) }

    var body: some View {
        let open = app.panel.isOpen
        // With no room for both, the panel takes the whole side, as it does when expanded.
        let full = app.panel.expanded || total < 700
        ZStack(alignment: .trailing) {
            content.padding(.trailing, open && !full ? partWidth : 0)
            if open {
                SidePanelView()
                    .frame(width: full ? total : partWidth)
                    .overlay(alignment: .leading) { if !full { divider } else { Rectangle().fill(Color(.separator)).frame(width: 1).ignoresSafeArea() } }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { window = $0 }
        .background(shortcuts)
    }

    private var divider: some View {
        Rectangle().fill(Color(.separator)).frame(width: 1)
            .ignoresSafeArea()
            .overlay {
                Color.clear.frame(width: 11).contentShape(Rectangle())
                    .onHover { MacCursor.resize($0) }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { v in
                            let from = dragFrom ?? partWidth
                            dragFrom = from
                            app.panel.width = min(max(from - v.translation.width, 330), total - 370)
                        }
                        .onEnded { _ in dragFrom = nil; app.panel.saveWidth() })
            }
            .accessibilityLabel("Panel width")
    }

    private var shortcuts: some View {
        Group {
            Button("") { app.panel.show(.changes) }.keyboardShortcut("d", modifiers: [.command, .shift])
            Button("") { app.panel.show(.browser) }.keyboardShortcut("b", modifiers: [.command, .shift])
            Button("") { app.panel.show(.files) }.keyboardShortcut("f", modifiers: [.command, .shift])
            Button("") { app.panel.show(.terminal) }.keyboardShortcut("`", modifiers: .control)
            Button("") { app.panel.show(.sideChat) }.keyboardShortcut(";", modifiers: .command)
            Button("") { app.panel.toggle() }.keyboardShortcut("b", modifiers: [.command, .option])
        }
        .opacity(0).accessibilityHidden(true)
    }
}

/// The ↔ pointer over the line between chat and panel (Catalyst has no API of its own for it).
enum MacCursor {
    static func resize(_ on: Bool) {
        guard let c = NSClassFromString("NSCursor") as? NSObject.Type,
              let cursor = c.perform(Selector((on ? "resizeLeftRightCursor" : "arrowCursor")))?.takeUnretainedValue() as? NSObject else { return }
        _ = cursor.perform(Selector(("set")))
    }
}
#endif

/// The button that opens the panel, for a chat's top bar.
struct PanelButton: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        if !app.panel.isOpen {
            Button { app.panel.toggle() } label: { Image(systemName: "sidebar.right") }
                .accessibilityLabel("Open panel")
        }
    }
}
