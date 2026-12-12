import SwiftUI

struct SessionListView: View {
    @Environment(AppModel.self) private var app
    @State private var search = ""
    private var filter: String { app.listFilter }
    @State private var showNew = false
    @State private var showSettings = false
    @FocusState private var searching: Bool
    @State private var searchOpen = false
    @State private var editingAssistant: AssistantInfo?
    @State private var addingAssistant = false
    @State private var renaming: ChatSummary?
    @State private var newTitle = ""
    /// The app bar's height, so the search button beside it is a circle just as tall.
    @State private var barHeight: CGFloat = 60

    private var filtered: [ChatSummary] {
        let q = search.lowercased()
        return app.sessions.filter { s in
            if app.appFilter != "all" && s.app != app.appFilter { return false }
            if filter == "archived" { if s.archived != true { return false } } else if s.archived == true { return false }
            if filter == "active" && app.state(s).rank > 2 { return false }
            if !q.isEmpty && !("\(s.displayTitle) \(s.cwd ?? "") \(s.model ?? "")".lowercased().contains(q)) { return false }
            return true
        }
    }

    private var emptyText: String {
        if !search.isEmpty { return "No chats match" }
        if app.appFilter != "all", let p = app.provider(app.appFilter), p.available == false {
            return "\(p.name) isn't reachable on the Mac right now.\(p.error.map { " \($0)" } ?? "")"
        }
        let what = app.appFilter == "all" ? "" : "\(appName(app.appFilter)) "
        return filter == "archived" ? "No archived \(what)chats" : filter == "active" ? "No \(what)running chats" : "No \(what)chats yet"
    }

    /// The switcher's badge for one app: how many chats need you (orange), else how many are working (blue).
    private func badge(_ id: String) -> (Int, Color) {
        var needs = 0, working = 0
        for s in app.sessions where s.archived != true && (id == "all" || s.app == id) {
            switch app.state(s) {
            case .needsYou: needs += 1
            case .working: working += 1
            default: break
            }
        }
        return needs > 0 ? (needs, .needsYou) : (working, .working)
    }

    private func isNeeds(_ s: ChatSummary) -> Bool { if case .needsYou = app.state(s) { return true }; return false }

    /// One line of the list: a chat, nested `depth` deep under the chat that started it, or (with `fold`) the
    /// "3 sub-chats" line under a chat that shows or hides its sub-chats.
    struct Row: Identifiable {
        let s: ChatSummary
        var depth = 0
        var fold: Fold? = nil
        var parentTitle: String? = nil   // a sub-chat listed away from the chat that started it
        var showFolder = true
        var divider = true               // the dotted line under it
        var foldBelow = false            // its "sub-chats" line comes right after it
        var at: Double? = nil            // when it or its sub-chats last did something: its place, and the time shown
        var id: String { fold == nil ? s.id : "fold:" + s.id }
    }
    struct Fold { let count: Int; let unread: Int; let open: Bool }
    struct ChatGroup: Identifiable { let id: String; let title: String; var rows: [Row] }

    /// Needs you, then Running, then one "Chats" list of everything else, newest first, on every tab. A chat that
    /// another chat started or forked sits under it, behind a "3 sub-chats" line (tap it to show them), and a chat's
    /// place counts its sub-chats' activity, so a busy sub-chat brings the chat that started it up; the time on its
    /// row is that same time, so the list always reads newest first. A sub-chat that needs you or is running shows
    /// on its own at the top, saying which chat started it.
    private var groups: [ChatGroup] {
        let list = filtered
        let byId = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // The chat that started this one, when it's in the list too.
        func parent(_ s: ChatSummary) -> ChatSummary? { s.parentId.flatMap { $0 == s.id ? nil : byId[$0] } }
        var kids: [String: [ChatSummary]] = [:]
        for s in list { if let p = parent(s) { kids[p.id, default: []].append(s) } }

        // Newest activity anywhere in a chat's family, the sub-chats up top included (the Mac works it out too).
        var latestCache: [String: Double] = [:]
        var visiting = Set<String>()
        func latest(_ s: ChatSummary) -> Double {
            if let v = latestCache[s.id] { return v }
            let own = s.familyActivity ?? s.lastActivity ?? 0
            guard visiting.insert(s.id).inserted else { return own }
            let v = (kids[s.id] ?? []).reduce(own) { max($0, latest($1)) }
            latestCache[s.id] = v
            return v
        }
        func newestFirst(_ a: [ChatSummary]) -> [ChatSummary] { a.sorted { latest($0) > latest($1) } }

        // Chats that need you or are running go to the top, each on its own line.
        var needs: [ChatSummary] = [], working: [ChatSummary] = []
        if filter != "archived" {
            needs = list.filter(isNeeds)
            working = list.filter { app.state($0) == .working }
        }
        let pulled = Set((needs + working).map(\.id))
        // Every other chat sits under the chat that started it, wherever that one is listed.
        func below(_ s: ChatSummary) -> [ChatSummary] { (kids[s.id] ?? []).filter { !pulled.contains($0.id) } }
        var roots = list.filter { !pulled.contains($0.id) && parent($0) == nil }
        var reached = Set<String>()
        func reach(_ s: ChatSummary) { guard reached.insert(s.id).inserted else { return }; below(s).forEach(reach) }
        (needs + working + roots).forEach(reach)
        // Chats whose parents loop back to each other (never expected) would vanish; list them on their own.
        for s in list where !reached.contains(s.id) { roots.append(s); reach(s) }

        func unreadBelow(_ s: ChatSummary, _ seen: Set<String>) -> Int {
            below(s).filter { !seen.contains($0.id) }
                .reduce(0) { $0 + (app.isUnread($1) ? 1 : 0) + unreadBelow($1, seen.union([$1.id])) }
        }
        // The open chat's parents stay unfolded, so it's never hidden (the Mac outlines it in the sidebar).
        var openPath = Set<String>()
        var cur = app.path.last.flatMap { byId[$0] }
        while let c = cur, !pulled.contains(c.id), let p = parent(c), openPath.insert(p.id).inserted { cur = p }

        func rows(_ top: [ChatSummary]) -> [Row] {
            var out: [Row] = []
            func add(_ s: ChatSummary, _ depth: Int, _ seen: Set<String>, parentFolder: String?) {
                // On its own, a sub-chat says which chat started it; nested, it names its folder only if it differs.
                let from = depth == 0 ? s.parentId.flatMap { $0 == s.id ? nil : app.session($0)?.displayTitle } : nil
                out.append(Row(s: s, depth: depth, parentTitle: from, showFolder: depth == 0 || s.folderName != parentFolder, at: latest(s)))
                let seen = seen.union([s.id])
                let children = newestFirst(below(s).filter { !seen.contains($0.id) })
                guard !children.isEmpty else { return }
                let open = !search.isEmpty || app.expandedChats.contains(s.id) || openPath.contains(s.id)
                out.append(Row(s: s, depth: depth, fold: Fold(count: children.count, unread: unreadBelow(s, seen), open: open)))
                if open { for c in children { add(c, depth + 1, seen, parentFolder: s.folderName) } }
            }
            for s in newestFirst(top) { add(s, 0, [], parentFolder: nil) }
            return out
        }

        var out: [ChatGroup] = []
        if !needs.isEmpty { out.append(ChatGroup(id: Self.needsTitle, title: Self.needsTitle, rows: rows(needs))) }
        if !working.isEmpty { out.append(ChatGroup(id: Self.workingTitle, title: Self.workingTitle, rows: rows(working))) }
        if !roots.isEmpty {
            let title = filter == "archived" ? "Archived" : Self.chatsTitle
            out.append(ChatGroup(id: title, title: title, rows: rows(roots)))
        }
        return out.map { withDividers($0) }
    }

    /// The dotted line goes under every row but a group's last, and not between a chat and its "sub-chats" line.
    private func withDividers(_ g: ChatGroup) -> ChatGroup {
        var g = g
        for i in g.rows.indices {
            let next = i + 1 < g.rows.count ? g.rows[i + 1] : nil
            g.rows[i].divider = next != nil && next?.fold == nil
            g.rows[i].foldBelow = next?.fold != nil
        }
        return g
    }

    static let needsTitle = "Needs you"
    static let workingTitle = "Running"
    static let chatsTitle = "Chats"

    /// The label over a group of chats.
    @ViewBuilder private func sectionHeader(_ name: String, count: Int) -> some View {
        #if targetEnvironment(macCatalyst)
        // Mac: just grey text on a grey line (only "Needs you" keeps its color).
        let color: Color? = name == Self.needsTitle ? .needsYou : nil
        #else
        let color: Color? = name == Self.needsTitle ? .needsYou : name == Self.workingTitle ? .working : nil
        #endif
        ListSectionLabel(name: name, count: color != nil || name == Self.workingTitle ? count : nil, color: color)
    }

    /// Mac sidebar rows sit close to the edge, like Claude's.
    static let macInset: CGFloat = 4

    private func edgeSwipe(_ side: Int) -> some View {
        Color.clear
            .frame(width: 18)
            .contentShape(Rectangle())
            .padding(.bottom, 110)   // keep clear of the bottom bar
            .gesture(DragGesture(minimumDistance: 8, coordinateSpace: .global).onEnded { v in
                let dx = v.translation.width
                guard abs(dx) > 40, abs(dx) > abs(v.translation.height) * 1.2 else { return }
                // From the left edge swiping right → the tab on the left; from the right edge swiping left → the tab on the right.
                if side < 0, dx > 0 { app.stepTab(-1) }
                if side > 0, dx < 0 { app.stepTab(1) }
            })
            .accessibilityHidden(true)
    }

    private func open(_ id: String) {
        searching = false
        if search.isEmpty { searchOpen = false }
        app.path.append(id)
    }

    var body: some View {
        #if targetEnvironment(macCatalyst)
        macBody
        #else
        phoneBody
        #endif
    }

    #if targetEnvironment(macCatalyst)
    /// Mac: one sidebar, like Claude's. Rows at the top, then chats (or assistants) below; no Apps tab.
    private var macBody: some View {
        VStack(spacing: 0) {
            MacSidebarHeader(search: $search, searching: $searching, showNew: $showNew, showSettings: $showSettings,
                             addingAssistant: $addingAssistant, badge: badge)
            if app.mainTab == "assistants" {
                AssistantsView(editing: $editingAssistant, adding: $addingAssistant)
            } else {
                chatList
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { if app.mainTab == "apps" { app.mainTab = "chats" } }
        .task { if ProcessInfo.processInfo.arguments.contains("-settings") { try? await Task.sleep(for: .seconds(1.5)); showSettings = true } }   // testing
        .task { await openDebugTerminal() }
        .onChange(of: app.mainTab) { _, t in if t == "apps" { app.mainTab = "chats" } }
        .modifier(ListSheets(renaming: $renaming, newTitle: $newTitle, showNew: $showNew, addingAssistant: $addingAssistant,
                             editingAssistant: $editingAssistant, showSettings: $showSettings))
    }
    #endif

    private var phoneBody: some View {
        ZStack {
            Group {
                switch app.mainTab {
                case "apps": AppsView()
                case "assistants": AssistantsView(editing: $editingAssistant, adding: $addingAssistant)
                default: chatList
                }
            }
            .id(app.mainTab)
            .transition(.asymmetric(insertion: .move(edge: app.tabForward ? .trailing : .leading),
                                    removal: .move(edge: app.tabForward ? .leading : .trailing)))
        }
        .clipped()
        // Swipe in from the left or right edge of the screen to go to the tab on that side. Swipes that start
        // on a chat itself still open its Delete / Rename / Unread buttons.
        .overlay(alignment: .leading) { edgeSwipe(-1) }
        .overlay(alignment: .trailing) { edgeSwipe(1) }
        .sensoryFeedback(.selection, trigger: app.mainTab)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showSettings = true } label: {
                    Image(systemName: app.connected ? "gearshape" : "exclamationmark.icloud")
                }
                .accessibilityLabel("Settings")
            }
            ToolbarItem(placement: .principal) {
                TabSwitcher()
            }
            // Apps has no button here (drag the list down to check for new builds); an invisible spacer of the
            // same size keeps the tab switch centered.
            if app.mainTab == "apps" {
                if #available(iOS 26.0, *) {
                    ToolbarItem(placement: .topBarTrailing) { Color.clear.frame(width: 44, height: 44).accessibilityHidden(true) }
                        .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .topBarTrailing) { Color.clear.frame(width: 44, height: 44).accessibilityHidden(true) }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if app.mainTab == "apps" {
                    EmptyView()
                } else if app.mainTab == "assistants" {
                    Button("Edit") { addingAssistant = true }
                        .accessibilityLabel("Add or remove assistants")
                } else {
                    Button { showNew = true } label: { Image(systemName: "square.and.pencil") }
                        .accessibilityLabel("New chat")
                        .keyboardShortcut("n", modifiers: .command)
                }
            }
        }
        .modifier(ListSheets(renaming: $renaming, newTitle: $newTitle, showNew: $showNew, addingAssistant: $addingAssistant,
                             editingAssistant: $editingAssistant, showSettings: $showSettings))
        .task {
            if app.debugShowNew { app.debugShowNew = false; showNew = true }
            if ProcessInfo.processInfo.arguments.contains("-search") { searchOpen = true }   // testing
            await openDebugTerminal()
        }
    }

    private static var openedDebugTabs = false
    /// Testing: `-terminal [folder]` opens a terminal once the Mac answers; `-panel terminal,files,browser=3000` any tabs.
    private func openDebugTerminal() async {
        let args = ProcessInfo.processInfo.arguments
        let tabs = args.firstIndex(of: "-panel").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        guard app.debugTerminal != nil || tabs != nil, !Self.openedDebugTabs else { return }
        Self.openedDebugTabs = true
        let folder = app.debugTerminal ?? ""
        app.debugTerminal = nil
        for _ in 0..<20 where app.terminalAllowed == nil { try? await Task.sleep(for: .milliseconds(500)); await app.loadTerminals() }
        guard let tabs else { app.panel.show(.terminal, folder: folder); return }
        for t in tabs.split(separator: ",") {
            let p = t.split(separator: "=", maxSplits: 1).map(String.init)
            guard let k = PanelKind(rawValue: p[0]) else { continue }
            let tab = app.panel.show(k, another: true)
            if p.count > 1 { if k == .browser { tab?.browser?.go(p[1]) } else if k == .files { tab?.files?.openFile(p[1]) } else if k == .sideChat { tab?.chatId = p[1] } }
        }
    }

    /// A faint dotted line between chats, indented to the row's text.
    private func rowDivider(_ r: Row) -> some View {
        ListRowDivider(depth: r.depth).opacity(r.divider ? 1 : 0)
    }

    static var rowInsets: EdgeInsets {
        #if targetEnvironment(macCatalyst)
        EdgeInsets(top: 0, leading: Self.macInset, bottom: 0, trailing: Self.macInset)
        #else
        EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        #endif
    }

    private func chatRow(_ r: Row) -> some View {
        let st = app.state(r.s)
        let unread = app.isUnread(r.s)
        return Button { open(r.s.id) } label: {
            SessionRow(s: r.s, state: st, unread: unread, draft: app.drafts[r.s.id],
                       showFolder: r.showFolder, parentTitle: r.parentTitle, foldBelow: r.foldBelow, at: r.at)
                .padding(.leading, CGFloat(r.depth) * 18)
                .contentShape(Rectangle())
        }
        .overlay(alignment: .bottom) { rowDivider(r) }
        .openRowOutline(app.path.last == r.s.id)
        .buttonStyle(RowPressStyle())
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .listRowInsets(Self.rowInsets)
        .swipeActions(edge: .leading) {
            if unread {
                Button { app.markSeen(r.s.id) } label: { Label("Read", systemImage: "envelope.open.fill") }.tint(.blue)
            } else if st.rank >= 2 {
                Button { app.markUnread(r.s.id) } label: { Label("Unread", systemImage: "envelope.badge.fill") }.tint(.blue)
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { Task { await app.deleteChat(r.s.id) } } label: { Label("Delete", systemImage: "trash.fill") }.tint(.red)
            Button { newTitle = r.s.displayTitle; renaming = r.s } label: { Label("Rename", systemImage: "pencil") }.tint(.orange)
        }
        .contextMenu {
            // Waiting on you? Answer right from the list: hold the chat, then Approve, Always or Deny.
            ForEach(app.approvals.values.filter { $0.sessionId == r.s.id }.sorted { $0.id < $1.id }) { a in
                if a.needsScreen {
                    Button(a.boxKind == "plan" ? "Open to review the plan" : "Open to answer", systemImage: "arrow.up.right") { open(r.s.id) }
                } else {
                    Section([a.title ?? "\(appName(a.app)) wants to use \(a.tool)", a.summary?.split(separator: "\n").last.map { String($0.prefix(120)) }].compactMap { $0 }.joined(separator: "\n")) {
                        Button("Approve", systemImage: "checkmark.circle") { Task { await app.answer(a, decision: "allow") } }
                        if isClaudeApp(a.app) {
                            Button("Approve + Auto from now on", systemImage: "bolt.fill") { Task { await app.answer(a, decision: "auto") } }
                        }
                        if a.canAlways == true {
                            Button(a.alwaysLabel ?? "Always allow", systemImage: "checkmark.seal") { Task { await app.answer(a, decision: "always") } }
                        }
                        Button("Deny", systemImage: "xmark.circle", role: .destructive) { Task { await app.answer(a, decision: "deny") } }
                    }
                }
            }
            Button("Rename", systemImage: "pencil") { newTitle = r.s.displayTitle; renaming = r.s }
            if unread {
                Button("Mark as read", systemImage: "envelope.open") { app.markSeen(r.s.id) }
            } else if st.rank >= 2 {
                Button("Mark as unread", systemImage: "envelope.badge") { app.markUnread(r.s.id) }
            }
            Button("Copy chat ID", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = r.s.id.replacingOccurrences(of: #"^(codex|forge):"#, with: "", options: .regularExpression)
            }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) { Task { await app.deleteChat(r.s.id) } }
        }
    }

    /// "3 sub-chats" under a chat that started others: tap to show or hide them. While searching they all show.
    private func foldRow(_ r: Row, _ f: Fold) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.25)) {
                if f.open { app.expandedChats.remove(r.s.id) } else { app.expandedChats.insert(r.s.id) }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.bold))
                    .rotationEffect(.degrees(f.open ? 90 : 0))
                Text(f.count == 1 ? "1 sub-chat" : "\(f.count) sub-chats")
                if f.unread > 0 && !f.open {
                    Text("· \(f.unread) new").foregroundStyle(Color.finished)
                }
                Spacer(minLength: 0)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.leading, 56 + CGFloat(r.depth) * 18)
            // Right under its chat, as one block with it.
            .padding(.top, 2)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!search.isEmpty)
        .overlay(alignment: .bottom) { rowDivider(r) }
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .listRowInsets(Self.rowInsets)
        .accessibilityLabel(f.count == 1 ? "1 sub-chat" : "\(f.count) sub-chats")
        .accessibilityValue(f.unread > 0 ? "\(f.unread) new" : "")
        .accessibilityHint(f.open ? "Hides them" : "Shows them")
    }

    private var chatList: some View {
        List {
            if app.loggedIn == false {
                Button { showSettings = true } label: {
                    Label("Sign in so you can send from here", systemImage: "person.crop.circle.badge.exclamationmark")
                        .font(.subheadline.weight(.medium))
                        .padding(.vertical, 12).padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }
            if filter != "all" {
                // The Recent / Active / Archived choice lives in Settings; say when it isn't the usual one.
                HStack {
                    Text(filter == "archived" ? "Showing archived chats" : "Showing running chats only")
                    Spacer()
                    Button("Show recent") { app.listFilter = "all" }.buttonStyle(.borderless)
                }
                .frame(minHeight: 44)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }
            let ids = Set(app.sessions.map(\.id))
            let waiting = app.approvals.values.filter { !ids.contains($0.sessionId) }
            if !waiting.isEmpty {
                Section {
                    ForEach(waiting) { a in
                        Button { open(a.sessionId) } label: {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(a.needsScreen ? app.approvalText(a) : "Needs your OK").font(.subheadline.bold())
                                    Text(app.session(a.sessionId)?.displayTitle ?? "A chat").font(.caption).foregroundStyle(.secondary)
                                }
                            } icon: { Image(systemName: "hand.raised.fill").foregroundStyle(.orange) }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }
                }
            }
            ForEach(groups) { g in
                Section {
                    #if targetEnvironment(macCatalyst)
                    sectionHeader(g.title, count: g.rows.filter { $0.fold == nil && $0.depth == 0 }.count)
                    #endif
                    if g.rows.isEmpty {
                        Text("No chats").font(.subheadline).foregroundStyle(.secondary)
                            .padding(.vertical, 12)
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }
                    ForEach(g.rows) { r in
                        if let f = r.fold { foldRow(r, f) } else { chatRow(r) }
                    }
                } header: {
                    #if !targetEnvironment(macCatalyst)
                    sectionHeader(g.title, count: g.rows.filter { $0.fold == nil && $0.depth == 0 }.count)
                    #endif
                }
            }
            if filtered.isEmpty && !app.sessions.isEmpty {
                Text(emptyText).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.top, 60)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 0)   // the sub-chats line is shorter than a row
        .scrollContentBackground(.hidden)
        #if targetEnvironment(macCatalyst)
        .contentMargins(.horizontal, 6, for: .scrollContent)
        #else
        .background(Color(.systemBackground))
        #endif
        .scrollDismissesKeyboard(.immediately)
        .overlay {
            if app.sessions.isEmpty {
                if let err = app.lastError {
                    ContentUnavailableView("Can't reach your Mac", systemImage: "wifi.exclamationmark",
                                           description: Text("\(err)\n\nMake sure Tailscale is on, on this phone and on the Mac."))
                } else {
                    ProgressView()
                }
            }
        }
        .refreshable { await app.refresh(); await Task { await app.loadUsage(fresh: true) }.value }
        #if !targetEnvironment(macCatalyst)
        .floatingBottomBar { bottomBar }
        #endif
    }

    /// Liquid Glass bottom bar, floating over the list (chats scroll behind it): the app picker in one glass
    /// capsule and a round search button as tall as it beside it. Search opens into a field in the same spot.
    private var bottomBar: some View {
        GlassGroup {
            HStack(spacing: 8) {
                if searchOpen {
                    HStack(spacing: 9) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search chats", text: $search)
                            .focused($searching)
                            .submitLabel(.search)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        if !search.isEmpty {
                            Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Clear search")
                        }
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .frame(height: 42)
                    .glassCapsule()
                    .transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .trailing)))
                    // Glass goes on the button, not in its label: glass in the label takes the tap.
                    Button { closeSearch() } label: {
                        Image(systemName: "xmark").font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 42, height: 42)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassCircle()
                    .accessibilityLabel("Close search")
                } else {
                    AppTabBar(selection: Binding(get: { app.appFilter }, set: { app.appFilter = $0 }), badge: badge, usage: app.usage, ids: app.appIds)
                        .padding(3)
                        .glassCapsule()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barHeight = $0 }
                        .transition(.opacity)
                    Button {
                        withAnimation(.snappy(duration: 0.28)) { searchOpen = true }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { searching = true }
                    } label: {
                        Image(systemName: search.isEmpty ? "magnifyingglass" : "line.3.horizontal.decrease")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(search.isEmpty ? Color.primary : Color.accentColor)
                            .frame(width: barHeight, height: barHeight)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassCircle()
                    .accessibilityLabel("Search chats")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, searchOpen ? 8 : 2)
        .animation(.snappy(duration: 0.28), value: searchOpen)
    }

    private func closeSearch() {
        search = ""
        searching = false
        withAnimation(.snappy(duration: 0.28)) { searchOpen = false }
    }
}

/// A centered label with a hairline on each side, over each group in the sidebar (chats and assistants).
struct ListSectionLabel: View {
    let name: String
    var count: Int?
    var color: Color?

    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(Color.primary.opacity(0.14)).frame(height: 1)
            HStack(spacing: 6) {
                if let color { Circle().fill(color).frame(width: 7, height: 7) }
                Text(name.uppercased()).tracking(0.8).foregroundStyle(color ?? .secondary)
                if let count { Text("\(count)").foregroundStyle(.tertiary) }
            }
            .font(.caption.weight(.semibold))
            .fixedSize()
            Rectangle().fill(Color.primary.opacity(0.14)).frame(height: 1)
        }
        .textCase(nil)
        .padding(.top, 14).padding(.bottom, 6)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity)
        #if targetEnvironment(macCatalyst)
        .listRowInsets(EdgeInsets(top: 0, leading: SessionListView.macInset, bottom: 0, trailing: SessionListView.macInset))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        #else
        .background(Color(.systemBackground))
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        #endif
    }
}

/// A faint dotted line between rows, indented to the row's text.
struct ListRowDivider: View {
    var depth = 0
    var body: some View {
        DottedLine()
            .stroke(Color.primary.opacity(0.16), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1, 4]))
            .frame(height: 1)
            .padding(.leading, 56 + CGFloat(depth) * 18).padding(.trailing, 8)
    }
}

extension View {
    /// Mac: what's open on the right gets a soft grey outline in the sidebar, like Claude's.
    @ViewBuilder func openRowOutline(_ on: Bool) -> some View {
        #if targetEnvironment(macCatalyst)
        background {
            if on {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.22), lineWidth: 1))
            }
        }
        #else
        self
        #endif
    }
}

/// The chat list's sheets and its Rename prompt (shared by the phone and Mac layouts).
private struct ListSheets: ViewModifier {
    @Environment(AppModel.self) private var app
    @Binding var renaming: ChatSummary?
    @Binding var newTitle: String
    @Binding var showNew: Bool
    @Binding var addingAssistant: Bool
    @Binding var editingAssistant: AssistantInfo?
    @Binding var showSettings: Bool

    func body(content: Content) -> some View {
        content
            .alert("Rename chat", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Title", text: $newTitle)
                Button("Cancel", role: .cancel) { renaming = nil }
                Button("Save") { if let c = renaming { Task { await app.renameChat(c.id, newTitle) } }; renaming = nil }
            }
            #if targetEnvironment(macCatalyst)
            // Mac: a new chat starts on the right side of the window (where a chat opens), not in a sheet.
            .onChange(of: showNew) { _, on in
                guard on else { return }
                showNew = false
                app.path = []
                app.newChatRequest += 1
            }
            #else
            .fullScreenCover(isPresented: $showNew) { NewChatView().environment(app) }
            #endif
            .sheet(isPresented: $addingAssistant) { AssistantCatalog().environment(app) }
            .sheet(item: $editingAssistant) { a in AssistantEditor(existing: a).environment(app) }
            .sheet(isPresented: $showSettings) { SettingsView().environment(app) }
    }
}

/// A row that dims softly while pressed, without the list's gray selection block.
/// A horizontal line through the middle of its frame (stroked dashed for the row dividers).
struct DottedLine: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return p
    }
}

struct RowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Color(.secondarySystemBackground).opacity(configuration.isPressed ? 1 : 0),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct SessionRow: View {
    let s: ChatSummary
    var state: ChatState = .idle
    var unread = false
    var draft: String? = nil
    var showFolder = true
    var parentTitle: String? = nil   // a sub-chat listed away from the chat that started it
    var foldBelow = false            // its "sub-chats" line sits right under it
    var at: Double? = nil            // when it (with its sub-chats) last did something; else its own last activity

    private var bold: Bool {
        if case .needsYou = state { return true }
        return unread
    }

    /// The line under the title: what it needs, what it's doing, or what it last did.
    private var detail: (String, Color)? {
        switch state {
        case .needsYou(let why):
            let onMac = s.live?.owner != "remote" && s.isWaiting
            return (onMac ? "\(why) \(whereText(s.live?.owner))" : why, .needsYou)
        case .working:
            var t = s.live?.status == "background" ? (s.live?.background ?? BackgroundWork()).label : "Running \(whereText(s.live?.owner))"
            if let d = shortDuration(since: s.live?.since) { t += " · \(d)" }
            return (t, .working)
        case .active, .idle:
            if unread && s.endedAsking {
                return (s.needsAction?.isEmpty == false ? s.needsAction! : (s.preview ?? "Waiting on your reply"), .needsYou)
            }
            if !unread, let d = draft { return ("Draft: " + d.replacingOccurrences(of: "\n", with: " "), .secondary) }
            if let p = s.preview { return (p, unread ? .primary.opacity(0.85) : .secondary) }
            return unread ? ("New reply", .primary.opacity(0.85)) : nil
        }
    }

    /// The project, and for a sub-chat away from its parent, which chat started it.
    private var meta: String? {
        let folder = showFolder ? s.folderName : nil
        guard let p = parentTitle else { return folder }
        return folder.map { "\($0) · sub-chat of \(p)" } ?? "Sub-chat of \(p)"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AppIcon(app: s.app, size: 36)
                .overlay(alignment: .bottomTrailing) { StatusBadge(state: state).offset(x: 4, y: 4) }
                .overlay(alignment: .topTrailing) {
                    // Finished since you last looked: a red dot like an app's notification badge.
                    if unread {
                        Circle().fill(Color.finished).frame(width: 12, height: 12)
                            .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
                            .offset(x: 4, y: -4)
                            .accessibilityLabel("Finished, not read yet")
                    }
                }
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(s.displayTitle)
                        .font(.body.weight(bold ? .semibold : .medium))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let ms = at ?? s.lastActivity, ms > 0 {
                        // Worked out again every minute: a time formatted once keeps saying "8m ago" for as long
                        // as the row isn't redrawn, hours later.
                        TimelineView(.everyMinute) { _ in
                            let d = Date(timeIntervalSince1970: ms / 1000)
                            Text(min(d, Date()).formatted(.relative(presentation: .numeric, unitsStyle: .narrow)))
                                .font(.caption.weight(unread ? .semibold : .regular))
                                .foregroundStyle(unread ? Color.primary : Color.secondary)
                        }
                    }
                }
                if s.live?.compacting == true, case .working = state {
                    CompactingLabel()
                } else if let (text, color) = detail {
                    Text(text)
                        .font(.subheadline)
                        .foregroundStyle(color)
                        .lineLimit(2)
                }
                if let meta {
                    Label(meta, systemImage: parentTitle == nil ? "folder" : "arrow.turn.down.right")
                        .labelStyle(SmallIconLabel())
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.top, 13)
        .padding(.bottom, foldBelow ? 2 : 13)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .combine)
    }
}

private struct SmallIconLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.imageScale(.small); configuration.title }
    }
}
