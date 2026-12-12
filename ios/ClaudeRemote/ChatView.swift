import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct ChatView: View {
    let id: String
    @Environment(AppModel.self) private var app
    @Environment(\.sideChatOpened) private var sideChatOpened
    @State private var chat: ChatModel?

    var body: some View {
        Group {
            if let chat { ChatContent(chat: chat) } else { ProgressView() }
        }
        .task {
            if chat == nil {
                let c = ChatModel(id: id, app: app)
                chat = c
                c.start()
                if sideChatOpened == nil { app.panel.chatModel = c }
            }
        }
        .onAppear { app.markSeen(id); if sideChatOpened == nil { app.openChat = id; app.panel.chatModel = chat } }
        .onDisappear { app.markSeen(id); chat?.stop(); if sideChatOpened == nil, app.openChat == id { app.openChat = nil } }
        .onChange(of: app.connected) { _, up in if up { chat?.connect(); Task { await chat?.load() } } }
    }
}

private struct ChatContent: View {
    @Bindable var chat: ChatModel
    @Environment(AppModel.self) private var app
    /// Set when this is the side chat in the panel.
    @Environment(\.sideChatOpened) private var sideChatOpened
    /// What's typed. The chat itself never reads it, only its box does: typing redraws the box, not the conversation.
    @State private var draft = TypedText()
    @State private var attachments = PendingAttachments()
    @State private var showLibrary = false
    @State private var showCamera = false
    @State private var scroller = ChatScroller()
    @State private var renaming = false
    @State private var macMessage: String?
    @State private var newTitle = ""
    @State private var clientId = UUID().uuidString
    @State private var calling = false
    /// A sub-agent picked from the "Waiting on 3 agents" line: its transcript, open over the chat.
    @State private var agentSheet: SubAgent?
    /// How many of the latest rows are laid out. They're laid out in full (not lazily), so the chat's height is
    /// exact and it opens on the real bottom instead of blank space; earlier rows are one tap away.
    @State private var window = 80

    private var approvals: [Approval] { app.approvalInbox.prompts(for: chat.id) }
    private var title: String { chat.summary?.displayTitle ?? app.session(chat.id)?.displayTitle ?? "Chat" }

    var body: some View {
        ChatPage(scroller: scroller) {
            if chat.transcript.rows.count > window || chat.transcript.offset > 0 {
                Button("Show earlier messages") {
                    if chat.transcript.rows.count > window { window += 80 } else { Task { await chat.loadEarlier(); window += 80 } }
                }
                .font(.footnote).frame(maxWidth: .infinity)
            }
            if chat.loading && chat.transcript.rows.isEmpty {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            }
            ForEach(chat.transcript.rows.suffix(window)) { row in
                TranscriptRow(row: row, results: chat.transcript.toolResults, agents: chat.agents,
                              chatId: chat.id, sentImages: chat.sentImages)
            }
            if !chat.partial.isEmpty {
                MarkdownView(text: chat.partial)
            }
            ForEach(chat.transcript.echoes) { item in
                MessageRow(item: item, result: nil,
                           photos: chat.sentImages[(item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)] ?? [])
            }
            if chat.compacting {
                CompactingStatusRow()
            } else if chat.working || chat.macWorking {
                WorkingRow(text: chat.runnerState == "needs_you" ? "Waiting for you" : (chat.transcript.activity.map { "\($0)…" } ?? (chat.macWorking ? macWorkingText : "\(chat.appTitle) is thinking…")),
                           needsYou: chat.runnerState == "needs_you")
            } else if let w = chat.waitingOn {
                BackgroundStatusRow(text: w, agents: chat.runningAgents) { agentSheet = $0 }
            }
            ForEach(chat.waiting) { w in
                WaitingRow(message: w, appTitle: chat.appTitle, heldByApp: chat.appId == "codex" || chat.appId == "forge") {
                    Task { await chat.waitingAction("now") }
                } retry: {
                    Task { await chat.waitingAction("retry", qid: w.qid) }
                } cancel: {
                    Task { await chat.waitingAction("cancel", qid: w.qid) }
                }
            }
        } bottom: {
            if let n = chat.notice {
                NoticeView(text: n, canFork: chat.noticeCanFork) {
                    chat.notice = nil
                } fork: {
                    Task { await send(fork: true) }
                }
            }
            if !approvals.isEmpty { ApprovalStack(approvals: approvals) }
            if approvals.isEmpty, chat.runnerState == nil, let live = chat.live, live.status == "needs_you" {
                MacWaitingBanner(text: waitingText(live.detail, app: chat.appId), where: whereText(live.owner),
                                 // Claude's prompts on the Mac can come here too, once that's switched on.
                                 hint: isClaudeApp(chat.appId) && app.approveFromMac == false
                                    ? "To answer Claude's prompts from here, switch on Settings › Notifications › Also prompts from the Mac's Claude app." : nil)
            }
            ChatComposer(chat: chat, draft: draft, attachments: attachments, showLibrary: $showLibrary, showCamera: $showCamera) {
                await send(fork: false)
            }
        }
        .onChange(of: chat.bump) { _, _ in scroller.contentChanged() }
        .onChange(of: chat.loading) { _, loading in
            if !loading { scroller.pin() }
        }
        // Here rather than on the status line, so the transcript stays open when that agent finishes.
        .sheet(item: $agentSheet) { a in
            if let aid = a.agentId { SubagentSheet(chatId: chat.id, agentId: aid, initial: a).environment(app) }
        }
        // Drop pictures anywhere on the chat and they join the message like pasted ones.
        .modifier(AttachmentDrop(attachments: attachments))
        .navigationBarTitleDisplayMode(.inline)
        #if targetEnvironment(macCatalyst)
        .macTitleBar()
        #endif
        .toolbar {
            #if !targetEnvironment(macCatalyst)
            // Mac: nothing up there; the name is in the sidebar and the model in the message box.
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(title).font(.subheadline.bold()).lineLimit(1)
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            #endif
            ToolbarItemGroup(placement: .topBarTrailing) {
                // Forge chats: call Aster on Forge's voice line, when the Mac has one.
                if chat.appId == "forge", app.provider("forge")?.voice == true {
                    Button { calling = true } label: { Image(systemName: "phone") }
                        .accessibilityLabel("Call Aster")
                }
                // The model and the permission shield are on the message box, not in here.
                Menu {
                    Button("Rename", systemImage: "pencil") { newTitle = title; renaming = true }
                    Button("Copy chat ID", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = chat.id.replacingOccurrences(of: #"^(codex|forge|claude-[\w-]+):"#, with: "", options: .regularExpression)
                    }
                    #if !targetEnvironment(macCatalyst)
                    // The panel's tabs, in this chat's folder (on a Mac they're beside the chat).
                    if app.terminalAllowed != nil {
                        Section {
                            ForEach([PanelKind.terminal, .browser, .files, .changes, .simulator, .tasks], id: \.self) { k in
                                Button(k.title, systemImage: k.icon) { app.panel.show(k) }
                            }
                        }
                    }
                    #endif
                    if chat.appId == "claude" {
                        Button("Show on Mac", systemImage: "desktopcomputer.and.arrow.down") {
                            Task { macMessage = await app.syncMac() }
                        }
                    }
                    if chat.held {
                        Button(chat.appId == "codex" ? "Let go so the Codex app can write" : "Hand back to the Mac", systemImage: "desktopcomputer") {
                            Task { await chat.release() }
                        }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                #if targetEnvironment(macCatalyst)
                if app.terminalAllowed != nil, sideChatOpened == nil { PanelButton() }
                #endif
            }
        }
        #if !targetEnvironment(macCatalyst)
        .fullScreenCover(isPresented: Binding(get: { sideChatOpened == nil && app.panel.key == chat.id && app.panel.isOpen },
                                              set: { if !$0 { app.panel.hide() } })) {
            SidePanelView().environment(app)
        }
        #endif
        .alert("Claude app on the Mac", isPresented: Binding(get: { macMessage != nil }, set: { if !$0 { macMessage = nil } })) {
            Button("OK") { macMessage = nil }
        } message: { Text(macMessage ?? "") }
        .alert("Rename chat", isPresented: $renaming) {
            TextField("Title", text: $newTitle)
            Button("Cancel", role: .cancel) {}
            Button("Save") { Task { await chat.rename(newTitle) } }
        }
        .task {
            attachments.onError = { [chat] message in chat.notice = message; chat.noticeCanFork = false }
            // Whatever was left in the box last time comes back.
            if draft.text.isEmpty, let d = app.draft(chat.id) { draft.text = d }
            // Testing: `-demoImage` puts a sample photo and text in the box, to check the layout.
            if ProcessInfo.processInfo.arguments.contains("-demoImage"), attachments.items.isEmpty {
                let r = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 1200)).image { c in
                    UIColor.systemTeal.setFill(); c.fill(CGRect(x: 0, y: 0, width: 600, height: 1200))
                    UIColor.white.setFill(); c.fill(CGRect(x: 60, y: 200, width: 480, height: 80))
                }
                attachments.add([r, r])
                draft.text = "Here's the screenshot, what's wrong with this?"
            }
            // Testing: `-demoVideo <file>` adds that video, as if picked from the library.
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-demoVideo"), i + 1 < args.count, attachments.items.isEmpty {
                await attachments.addVideo(URL(fileURLWithPath: args[i + 1]))
            }
            // Testing: `-call` calls Aster from a Forge chat, as its phone button does.
            if args.contains("-call"), chat.appId == "forge" { calling = true }
        }
        .onChange(of: app.showTools) { _, _ in chat.updateToolVisibility() }
        .modifier(AttachmentSources(attachments: attachments, library: $showLibrary, camera: $showCamera))
        .fullScreenCover(isPresented: $calling) { VoiceCallView { calling = false }.environment(app) }
        // The call screen covered the chat, which stops its live updates: pick them up again.
        .onChange(of: calling) { _, on in
            if !on { chat.connect(); Task { await chat.load() } }
        }
        // Replies in the app's own typeface: Claude's serif, Codex's sans, Forge's own sizes.
        .environment(\.chatTypography, ChatTypography(app: chat.appId))
    }

    private var macWorkingText: String {
        switch chat.live?.owner {
        case "codex-app": "Running in the Codex app"
        case "cli": "Running in a terminal"
        default: "Running on the Mac"
        }
    }

    private var subtitle: String {
        var bits: [String] = []
        if chat.appId != "claude" || AppCatalog.severalClaudes { bits.append(chat.appTitle) }
        if let st = chat.runnerState { bits.append(st == "needs_you" ? "Needs you" : st == "idle" ? "Ready" : chat.compacting ? "Compacting" : chat.waitingOn ?? "Working") }
        else if let live = chat.live {
            let o = ownerLabel(live.owner)
            bits.append(o.isEmpty ? statusLabel(live) : "\(statusLabel(live)) in \(o)")
        }
        if let m = chat.model ?? chat.summary?.model { bits.append(m.replacingOccurrences(of: "claude-", with: "")) }
        bits.append(chat.summary?.shortPath ?? "")
        return bits.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Clears the box and shows the message at once; if the Mac turns it down, what was typed comes back.
    private func send(fork: Bool) async {
        let t = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let imgs = attachments.items
        guard !t.isEmpty || !imgs.isEmpty, !chat.sending else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        draft.text = ""; attachments.items = []
        scroller.follow()
        let cid = fork ? UUID().uuidString : clientId
        if let newId = await chat.send(t, images: imgs, fork: fork, clientId: cid) {
            clientId = UUID().uuidString
            if newId != chat.id {
                await app.refresh()
                if let sideChatOpened { sideChatOpened(newId) } else { app.path = [newId] }
            }
        } else {
            if draft.text.isEmpty { draft.text = t }
            if attachments.items.isEmpty { attachments.items = imgs }
        }
    }
}

/// What's typed in a chat's message box.
@Observable @MainActor final class TypedText { var text = "" }

/// One box, as in the Claude, ChatGPT and Codex apps (and the new-chat screen): photos on top, then the text,
/// then +, the model, the permission shield and Send.
private struct ChatComposer: View {
    let chat: ChatModel
    @Bindable var draft: TypedText
    let attachments: PendingAttachments
    @Binding var showLibrary: Bool
    @Binding var showCamera: Bool
    let send: () async -> Void
    @Environment(AppModel.self) private var app

    private var canSend: Bool {
        attachments.preparing == 0 && !(draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.items.isEmpty)
    }

    var body: some View {
        MessageBox(text: $draft.text, placeholder: "Message \(chat.appTitle)", attachments: attachments,
                   suggestion: chat.working || !attachments.items.isEmpty ? nil : chat.suggestion,
                   onSubmit: { if canSend { Task { await send() } } }) {
            AddMenu(attachments: attachments, library: $showLibrary, camera: $showCamera)
            ModelMenu(chat: chat)
            Spacer(minLength: 4)
            PermissionMenu(modes: app.provider(chat.appId)?.modes ?? [],
                           current: chat.permissionMode ?? chat.summary?.permissionMode ?? app.provider(chat.appId)?.defaultMode ?? "default",
                           app: chat.appId) { m in Task { await chat.setMode(m) } }
            SendButton(canSend: canSend, stop: chat.working ? { Task { await chat.interrupt() } } : nil) {
                Task { await send() }
            }
        }
        .onChange(of: draft.text) { _, t in app.setDraft(chat.id, t) }
    }
}

/// Keeps a conversation on its latest message while the reader is there, and still while they've scrolled up.
@Observable @MainActor final class ChatScroller {
    var atBottom = true
    var position = ScrollPosition(edge: .bottom)
    @ObservationIgnored let geo = GeoBox()

    /// Shows the very bottom: the latest row and the status line under it. The marker at the end and the bottom
    /// edge are the same spot, and it asks for one, then the other, so each call really scrolls (asking again for
    /// the position it already has can do nothing). Rows can still settle a moment after they appear (pictures,
    /// a long reply), so it looks again shortly after, unless the reader has scrolled since.
    func pin() {
        func go() {
            position.scrollTo(id: "bottom", anchor: .bottom)
            DispatchQueue.main.async { self.position.scrollTo(edge: .bottom) }
        }
        go()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            if self.atBottom, !self.geo.touching, let g = self.geo.last, !g.isAtBottom { go() }
        }
    }

    /// You sent something: back to the latest, wherever you were.
    func follow() { atBottom = true; pin() }

    /// New content. Never under the reader's finger, or while a flick is still moving the chat.
    func contentChanged() { if atBottom, !geo.touching { pin() } }
}

/// The page every conversation in Omni is on, chats and assistants alike: the same column, the same spacing, the
/// jump-to-latest button, and the message box (with anything that sits over it) at the bottom.
struct ChatPage<Rows: View, Bottom: View>: View {
    @Bindable var scroller: ChatScroller
    @ViewBuilder var rows: Rows
    @ViewBuilder var bottom: Bottom

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                rows
                // The very bottom, padding and all, so scrolling to it and to the bottom edge land on the same spot.
                Color.clear.frame(height: 11).id("bottom")
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .readingColumn()
        }
        .scrollPosition($scroller.position)
        .scrollDismissesKeyboard(.interactively)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        // While following the latest, stay on the real bottom as the content grows (a chat opening, a reply
        // coming in); otherwise the rows stay exactly where the reader left them.
        .defaultScrollAnchor(scroller.atBottom ? .bottom : nil, for: .sizeChanges)
        // Follow new content only while the reader is at the bottom. That's judged from their own scrolling
        // (as they drag, and where they stop), never from content growing under them.
        .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { _, g in
            scroller.geo.last = g
            if scroller.geo.touching, g.isAtBottom != scroller.atBottom { scroller.atBottom = g.isAtBottom }
        }
        .onScrollPhaseChange { old, new in
            scroller.geo.phase = new
            // Only after the reader's own scrolling: when Jump to latest (or following) has just animated here, the
            // last measure is from on the way down, and would leave the button up and stop the following.
            if new == .idle, old == .tracking || old == .interacting || old == .decelerating, let g = scroller.geo.last {
                scroller.atBottom = g.isAtBottom
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !scroller.atBottom {
                Button {
                    withAnimation(.snappy) { scroller.follow() }
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 38, height: 38)
                        .background(.regularMaterial, in: Circle())
                        .overlay(Circle().stroke(.quaternary))
                        .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 14).padding(.bottom, 10)
                .transition(.scale.combined(with: .opacity))
                .accessibilityLabel("Jump to latest")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) { bottom }
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .padding(.bottom, 6)
                .readingColumn()
                #if targetEnvironment(macCatalyst)
                .padding(.bottom, 8)
                .background(Color(.systemBackground).opacity(0.94))
                #else
                .background(.bar)
                #endif
        }
        .floatingCards()
    }
}

/// The quiet line under a conversation while a reply is on its way: "Claude is thinking…", or the step it's on.
struct WorkingRow: View {
    let text: String
    var needsYou = false

    var body: some View {
        HStack(spacing: 8) {
            if needsYou {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color.needsYou)
            } else {
                Spinner(size: 14)
            }
            Text(text)
                .font(.footnote).foregroundStyle(.secondary)
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.2), value: text)
        }
        .padding(.top, 2)
    }
}

/// The chat's scroll state that isn't drawn: kept out of SwiftUI's sight so reading it never redraws the chat.
final class GeoBox {
    var last: ScrollGeometry?
    var phase: ScrollPhase = .idle
    /// The reader's finger is on the chat, or it's still gliding from a flick.
    var touching: Bool { phase == .tracking || phase == .interacting || phase == .decelerating }
}

extension ScrollGeometry {
    /// How far the chat is scrolled up from its very bottom (0 there). The container is the part between the
    /// bars, which sit over the content as insets.
    var fromBottom: CGFloat { contentSize.height - containerSize.height - contentInsets.top - contentOffset.y }
    /// At the bottom, or close enough that following new content doesn't move the reader noticeably.
    var isAtBottom: Bool { fromBottom <= 20 }
}

/// Your message waiting on the Mac for the chat's turn there to end. Send now stops that turn and sends it.
/// A Codex or Forge chat waits instead for the program that has it open on the Mac (the Codex app) to let go:
/// nothing here can stop that, so it offers Try now, which sends if the chat is free and otherwise says why.
/// One that couldn't be sent is no longer waiting: it says why, with Retry and Dismiss, and keeps its text.
private struct WaitingRow: View {
    let message: WaitingMessage
    let appTitle: String
    /// Waiting for another program to let go of the chat (Codex, Forge), not for a Claude turn to end.
    var heldByApp = false
    var sendNow: () -> Void
    var retry: () -> Void
    var cancel: () -> Void
    @State private var confirming = false

    var body: some View {
        HStack {
            Spacer(minLength: 56)
            VStack(alignment: .trailing, spacing: 6) {
                if let n = message.images, n > 0 {
                    Label("\(n) photo\(n > 1 ? "s" : "")", systemImage: "photo").font(.caption).foregroundStyle(.secondary)
                }
                if !message.text.isEmpty {
                    Text(message.text).textSelection(.enabled)
                        .lineSpacing(3)
                        .padding(.horizontal, 16).padding(.vertical, 11)
                        .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .opacity(0.6)
                }
                Text(message.didFail ? "Couldn't send: \(message.error ?? "unknown error")" : caption)
                    .font(.caption2).foregroundStyle(message.didFail ? Color.red : Color.secondary)
                    .multilineTextAlignment(.trailing)
                HStack(spacing: 14) {
                    if message.didFail {
                        Button("Dismiss", role: .destructive, action: cancel)
                        Button("Retry", action: retry).bold()
                    } else if heldByApp {
                        Button("Cancel", role: .destructive, action: cancel)
                        Button("Try now", action: sendNow).bold()
                    } else {
                        Button("Cancel", role: .destructive, action: cancel)
                        Button("Send now") { confirming = true }.bold()
                    }
                }
                .font(.caption)
                .buttonStyle(.borderless)
            }
        }
        .padding(.top, 10)
        .confirmationDialog("Send now?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Stop the Mac and send", action: sendNow)
            Button("Keep waiting", role: .cancel) {}
        } message: {
            Text("\(appTitle) is still working on this chat on the Mac. Sending now stops that and sends your message.")
        }
    }

    private var caption: String {
        heldByApp ? "Sends by itself when \(appTitle) on the Mac lets go of this chat" : "Sends when \(appTitle) finishes on the Mac"
    }
}

/// The chat is stopped on a prompt in the Mac app or a terminal, which can't be answered from here.
private struct MacWaitingBanner: View {
    let text: String
    let `where`: String
    var hint: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color.needsYou).font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(text) \(`where`)").font(.subheadline.weight(.semibold))
                Text("Answer it on the Mac. Once it's answered, you can keep going here.").font(.caption).foregroundStyle(.secondary)
                if let hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.needsYou.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.needsYou.opacity(0.5)))
    }
}

struct NoticeView: View {
    let text: String
    let canFork: Bool
    let dismiss: () -> Void
    let fork: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                Text(text).font(.footnote)
                Spacer()
                Button(action: dismiss) { Image(systemName: "xmark").font(.caption) }.foregroundStyle(.secondary)
            }
            if canFork {
                Button("Send as a separate copy instead", action: fork).font(.footnote.bold())
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - Messages

/// A main chat and its agents share the same rows. Only the sender has local photos.
struct TranscriptRow: View {
    let row: ChatTranscript.Row
    let results: [String: Item]
    let agents: [String: SubAgent]
    let chatId: String
    var sentImages: [String: [UIImage]] = [:]

    var body: some View {
        let item = row.item
        if let group = row.group {
            ToolGroupRow(label: group.label, steps: group.steps, results: results)
        } else if item.kind == "agent" {
            SubagentRow(item: item, agent: item.toolId.flatMap { agents[$0] }, chatId: chatId)
        } else {
            MessageRow(item: item, result: item.toolId.flatMap { results[$0] },
                       photos: item.kind == "user" ? sentImages[(item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)] ?? [] : [])
        }
    }
}

struct MessageRow: View {
    let item: Item
    let result: Item?
    var photos: [UIImage] = []

    var body: some View {
        switch item.kind {
        case "user":
            HStack {
                Spacer(minLength: 44)
                VStack(alignment: .trailing, spacing: 6) {
                    if !photos.isEmpty {
                        SentPictures(pictures: photos.map { .local($0) })
                    } else if let refs = item.imageRefs, !refs.isEmpty {
                        // Pictures you attached, as the Mac has them (after the app restarts, or from another device).
                        SentPictures(pictures: refs.map { .remote($0) })
                    } else if let n = item.images, n > 0 {
                        Label("\(n) photo\(n > 1 ? "s" : "")", systemImage: "photo").font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                    if let t = item.text, !t.isEmpty {
                        Text(t).textSelection(.enabled)
                            .lineSpacing(4)
                            .padding(.horizontal, 18).padding(.vertical, 13)
                            .background(Color.userBubble, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    }
                    if item.pending {
                        Text("Sending…").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .opacity(item.pending ? 0.6 : 1)
                .animation(.easeOut(duration: 0.2), value: item.pending)
            }
            .padding(.top, 14).padding(.bottom, 6)   // air around each of your messages, so turns read apart
        case "assistant":
            MarkdownView(text: item.text ?? "")
        case "image":
            MadePictures(refs: item.imageRefs ?? [])
        case "tool":
            ToolRow(item: item, result: result)
        case "system":
            if let c = item.compact { CompactDivider(info: c) }
            else { Text(item.text ?? "").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity) }
        default:
            EmptyView()
        }
    }
}

/// A run of tool steps as one quiet grey line ("Ran 3 commands, read 2 files ›"), like Claude.
/// Click it to see each step.
struct ToolGroupRow: View {
    let label: String
    let steps: [Item]
    let results: [String: Item]
    @State private var open = false

    private var failed: Bool { steps.contains { $0.toolId.flatMap { results[$0] }?.isError == true } }
    /// The last few pictures the steps returned, shown under the folded line (each step shows its own when open).
    private var latestPictures: [ImageRef] {
        Array(steps.flatMap { $0.toolId.flatMap { results[$0] }?.imageRefs ?? [] }.suffix(3))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                HStack(spacing: 5) {
                    Text(label)
                    if failed { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption2) }
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(steps) { t in ToolRow(item: t, result: t.toolId.flatMap { results[$0] }) }
                }
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if !latestPictures.isEmpty {
                ChatImageStrip(refs: latestPictures)
            }
        }
    }
}

struct ToolRow: View {
    let item: Item
    let result: Item?
    @State private var open = false

    private var shortName: String {
        let n = item.name ?? "Tool"
        if n.hasPrefix("mcp__"), let last = n.components(separatedBy: "__").last { return last }
        return n
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                HStack(spacing: 8) {
                    Text(shortName).font(.caption.bold()).foregroundStyle(.primary)
                    Text((item.summary ?? "").components(separatedBy: "\n").first ?? "")
                        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    if let r = result {
                        Image(systemName: r.isError == true ? "exclamationmark.triangle.fill" : "checkmark")
                            .font(.caption2).foregroundStyle(r.isError == true ? Color.red : Color.secondary)
                    } else {
                        ProgressView().controlSize(.mini)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let refs = result?.imageRefs, !refs.isEmpty {
                ChatImageStrip(refs: refs)
                    .padding(.horizontal, 10).padding(.bottom, 10)
            }
            if open {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.summary ?? "").font(.system(.caption2, design: .monospaced))
                        if let r = result?.text, !r.isEmpty {
                            Divider()
                            Text(r).font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(10)
                    .exactWidth()
                }
                .frame(maxHeight: 300)
            }
        }
        .background(Color(.secondarySystemBackground).opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
    }
}

extension View {
    /// On a Mac the chat reads like Claude's: a centered column about two-thirds of the window wide
    /// (never narrower than 560 points or wider than 880). On iPhone it fills the screen as before.
    /// Either way it's exactly as wide as it's offered (`exactWidth`), so a chat never pans sideways.
    @ViewBuilder func readingColumn() -> some View {
        #if targetEnvironment(macCatalyst)
        self.containerRelativeFrame(.horizontal) { w, _ in min(w - 24, min(880, max(560, w * 0.68))) }
            .exactWidth(alignment: .center)
        #else
        self.exactWidth()
        #endif
    }

    /// Exactly the width offered: never narrower, and never wider whatever's inside. Text and stacks round their
    /// sizes up to whole pixels, so a row can come back a third of a point wider than it was offered (a list item:
    /// its dot, the gap and the text, each rounded up). A vertical ScrollView takes its content's width, so that
    /// third of a point made the chat wider than the screen, and a scroll view whose content is wider than it
    /// pans sideways, the whole chat with it. Put this on what a ScrollView scrolls.
    func exactWidth(alignment: Alignment = .leading) -> some View {
        frame(minWidth: 0, maxWidth: .infinity, alignment: alignment)
    }
}
