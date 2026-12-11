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

    /// A row plus how deep it is nested (Claude chats started by another chat sit under it).
    struct Row: Identifiable { let s: ChatSummary; let depth: Int; var id: String { s.id } }

    /// Needs you, then Running, then one "Chats" list of everything else, newest first, on every tab.
    private var groups: [(String, [Row])] {
        var list = filtered.sorted { ($0.lastActivity ?? 0) > ($1.lastActivity ?? 0) }
        var head: [(String, [Row])] = []
        if filter != "archived" {
            let needs = list.filter(isNeeds)
            let working = list.filter { app.state($0) == .working }
            if !needs.isEmpty { head.append((Self.needsTitle, needs.map { Row(s: $0, depth: 0) })) }
            if !working.isEmpty { head.append((Self.workingTitle, working.map { Row(s: $0, depth: 0) })) }
            let pulled = Set((needs + working).map(\.id))
            list.removeAll { pulled.contains($0.id) }
        }
        if list.isEmpty { return head }
        return head + [(filter == "archived" ? "Archived" : Self.chatsTitle, list.map { Row(s: $0, depth: 0) })]
    }

    static let needsTitle = "Needs you"
    static let workingTitle = "Running"
    static let chatsTitle = "Chats"

    /// A centered label with a hairline on each side, so each group stands apart.
    @ViewBuilder private func sectionHeader(_ name: String, count: Int) -> some View {
        #if targetEnvironment(macCatalyst)
        // Mac: just grey text on a grey line (only "Needs you" keeps its color).
        let color: Color? = name == Self.needsTitle ? .needsYou : nil
        #else
        let color: Color? = name == Self.needsTitle ? .needsYou : name == Self.workingTitle ? .working : nil
        #endif
        HStack(spacing: 10) {
            Rectangle().fill(Color.primary.opacity(0.14)).frame(height: 1)
            HStack(spacing: 6) {
                if let color { Circle().fill(color).frame(width: 7, height: 7) }
                Text(name.uppercased()).tracking(0.8).foregroundStyle(color ?? .secondary)
                if color != nil || name == Self.workingTitle { Text("\(count)").foregroundStyle(.tertiary) }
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
        .listRowInsets(EdgeInsets(top: 0, leading: Self.macInset, bottom: 0, trailing: Self.macInset))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        #else
        .background(Color(.systemBackground))
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        #endif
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
        }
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
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }
                }
            }
            ForEach(groups, id: \.0) { name, rows in
                Section {
                    #if targetEnvironment(macCatalyst)
                    sectionHeader(name, count: rows.count)
                    #endif
                    if rows.isEmpty {
                        Text("No chats").font(.subheadline).foregroundStyle(.secondary)
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }
                    ForEach(rows) { r in
                        let st = app.state(r.s)
                        let last = r.id == rows.last?.id
                        let unread = app.isUnread(r.s)
                        Button { open(r.s.id) } label: {
                            SessionRow(s: r.s, state: st, unread: unread, draft: app.drafts[r.s.id],
                                       showFolder: true)
                                .padding(.leading, CGFloat(r.depth) * 18)
                                .contentShape(Rectangle())
                        }
                        // A faint dotted line between chats (not after the last one in a group).
                        .overlay(alignment: .bottom) {
                            if !last {
                                DottedLine()
                                    .stroke(Color.primary.opacity(0.16), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1, 4]))
                                    .frame(height: 1)
                                    .padding(.leading, 56).padding(.trailing, 8)
                            }
                        }
                        #if targetEnvironment(macCatalyst)
                        // The chat open on the right gets a soft grey outline, like Claude's sidebar.
                        .background {
                            if app.path.last == r.s.id {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.primary.opacity(0.05))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.22), lineWidth: 1))
                            }
                        }
                        #endif
                        .buttonStyle(RowPressStyle())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        #if targetEnvironment(macCatalyst)
                        .listRowInsets(EdgeInsets(top: 0, leading: Self.macInset, bottom: 0, trailing: Self.macInset))
                        #else
                        .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
                        #endif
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
                } header: {
                    #if !targetEnvironment(macCatalyst)
                    sectionHeader(name, count: rows.count)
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
    /// capsule and a search button beside it. Search opens into a field in the same spot.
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
                    Button { closeSearch() } label: {
                        Image(systemName: "xmark").font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 42, height: 42)
                            .glassCircle()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close search")
                } else {
                    AppTabBar(selection: Binding(get: { app.appFilter }, set: { app.appFilter = $0 }), badge: badge, usage: app.usage, ids: app.appIds)
                        .padding(2)
                        .glassCapsule()
                        .transition(.opacity)
                    Button {
                        withAnimation(.snappy(duration: 0.28)) { searchOpen = true }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { searching = true }
                    } label: {
                        Image(systemName: search.isEmpty ? "magnifyingglass" : "line.3.horizontal.decrease")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(search.isEmpty ? Color.primary : Color.accentColor)
                            .frame(width: 46, height: 46)
                            .glassCircle()
                    }
                    .buttonStyle(.plain)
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
            .sheet(isPresented: $showNew) { NewChatView() }
            .sheet(isPresented: $addingAssistant) { AssistantCatalog() }
            .sheet(item: $editingAssistant) { a in AssistantEditor(existing: a) }
            .sheet(isPresented: $showSettings) { SettingsView() }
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
            var t = "Running \(whereText(s.live?.owner))"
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

    private var meta: String? {
        guard showFolder, let f = s.folderName else { return nil }
        return f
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
                    if let d = s.lastDate {
                        Text(d, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                            .font(.caption.weight(unread ? .semibold : .regular))
                            .foregroundStyle(unread ? Color.primary : Color.secondary)
                    }
                }
                if let (text, color) = detail {
                    Text(text)
                        .font(.subheadline)
                        .foregroundStyle(color)
                        .lineLimit(2)
                }
                if let meta {
                    Label(meta, systemImage: "folder")
                        .labelStyle(SmallIconLabel())
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 13)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .combine)
    }
}

private struct SmallIconLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.imageScale(.small); configuration.title }
    }
}
