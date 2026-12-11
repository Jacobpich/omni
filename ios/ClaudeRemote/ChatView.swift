import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct ChatView: View {
    let id: String
    @Environment(AppModel.self) private var app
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
            }
        }
        .onAppear { app.markSeen(id); app.openChat = id }
        .onDisappear { app.markSeen(id); chat?.stop(); if app.openChat == id { app.openChat = nil } }
        .onChange(of: app.connected) { _, up in if up { chat?.connect(); Task { await chat?.load() } } }
    }
}

private struct ChatContent: View {
    @Bindable var chat: ChatModel
    @Environment(AppModel.self) private var app
    @State private var text = ""
    @State private var images: [PendingImage] = []
    @State private var preparingVideos = 0
    @State private var dropping = false
    @State private var picks: [PhotosPickerItem] = []
    @State private var showLibrary = false
    @State private var showCamera = false
    @State private var atBottom = true
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var geo = GeoBox()
    @State private var renaming = false
    @State private var macMessage: String?
    @State private var newTitle = ""
    @State private var clientId = UUID().uuidString
    @State private var calling = false
    /// How many of the latest rows are laid out. They're laid out in full (not lazily), so the chat's height is
    /// exact and it opens on the real bottom instead of blank space; earlier rows are one tap away.
    @State private var window = 80

    private var approvals: [Approval] { app.approvals.values.filter { $0.sessionId == chat.id }.sorted { $0.id < $1.id } }
    private var title: String { chat.summary?.displayTitle ?? app.session(chat.id)?.displayTitle ?? "Chat" }

    var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if chat.rows.count > window || chat.offset > 0 {
                        Button("Show earlier messages") {
                            if chat.rows.count > window { window += 80 } else { Task { await chat.loadEarlier(); window += 80 } }
                        }
                        .font(.footnote).frame(maxWidth: .infinity)
                    }
                    if chat.loading && chat.rows.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                    }
                    ForEach(chat.rows.suffix(window)) { item in
                        if item.kind == "toolgroup" {
                            ToolGroupRow(label: item.text ?? "",
                                         steps: (item.summary ?? "").split(separator: "\n").compactMap { chat.toolItems[String($0)] },
                                         results: chat.toolResults)
                        } else if item.kind == "agent" {
                            SubagentRow(item: item, agent: item.toolId.flatMap { chat.agents[$0] }, chatId: chat.id)
                        } else {
                            MessageRow(item: item, result: item.toolId.flatMap { chat.toolResults[$0] },
                                       photos: item.kind == "user" ? chat.sentImages[(item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)] ?? [] : [])
                        }
                    }
                    if !chat.partial.isEmpty {
                        MarkdownView(text: chat.partial)
                    }
                    ForEach(chat.echoes) { item in
                        MessageRow(item: item, result: nil,
                                   photos: chat.sentImages[(item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)] ?? [])
                    }
                    if chat.working || chat.macWorking {
                        HStack(spacing: 8) {
                            if chat.runnerState == "needs_you" {
                                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color.needsYou)
                            } else {
                                Spinner(size: 14)
                            }
                            Text(chat.runnerState == "needs_you" ? "Waiting for you" : (chat.activity.map { "\($0)…" } ?? (chat.macWorking ? macWorkingText : "\(chat.appTitle) is thinking…")))
                                .font(.footnote).foregroundStyle(.secondary)
                                .contentTransition(.opacity)
                                .animation(.easeInOut(duration: 0.2), value: chat.activity)
                        }
                        .padding(.top, 2)
                    } else if let w = chat.waitingOn {
                        BackgroundStatusRow(text: w)
                    }
                    ForEach(chat.waiting) { w in
                        WaitingRow(message: w, appTitle: chat.appTitle) {
                            Task { await chat.waitingAction("now") }
                        } cancel: {
                            Task { await chat.waitingAction("cancel", qid: w.qid) }
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .readingColumn()
            }
            .scrollPosition($position)
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            // Rows are measured lazily, so the content height keeps changing as a chat opens; stay pinned to the
            // real bottom through that (only while following the latest), instead of landing in empty space.
            .defaultScrollAnchor(atBottom ? .bottom : nil, for: .sizeChanges)
            // Follow new content only if the reader was at the bottom when they last scrolled.
            // (Judging it on every geometry change would flip to "not at bottom" as soon as content grows.)
            .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { _, g in geo.last = g }
            .onScrollPhaseChange { old, new in
                if new == .idle, old != .idle, let g = geo.last {
                    atBottom = g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 120
                }
            }
            .onChange(of: chat.bump) { _, _ in
                if atBottom { pinToBottom() }
            }
            .overlay(alignment: .bottomTrailing) {
                if !atBottom {
                    Button {
                        atBottom = true
                        withAnimation(.snappy) { pinToBottom() }
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 38, height: 38)
                            .background(.regularMaterial, in: Circle())
                            .overlay(Circle().stroke(.quaternary))
                            .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 14).padding(.bottom, 10)
                    .transition(.scale.combined(with: .opacity))
                    .accessibilityLabel("Jump to latest")
                }
            }
            .onChange(of: chat.loading) { _, loading in
                if !loading { pinToBottom() }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 8) {
                    if let n = chat.notice {
                        NoticeView(text: n, canFork: chat.noticeCanFork) {
                            chat.notice = nil
                        } fork: {
                            Task { await send(fork: true) }
                        }
                    }
                    ForEach(approvals) { a in ApprovalCard(approval: a) }
                    if approvals.isEmpty, chat.runnerState == nil, let live = chat.live, live.status == "needs_you" {
                        MacWaitingBanner(text: waitingText(live.detail, app: chat.appId), where: whereText(live.owner),
                                         // Claude's prompts on the Mac can come here too, once that's switched on.
                                         hint: isClaudeApp(chat.appId) && app.approveFromMac == false
                                            ? "To answer Claude's prompts from here, switch on Settings › Notifications › Also prompts from the Mac's Claude app." : nil)
                    }
                    composer
                }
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
        // Drop pictures anywhere on the chat (on a Mac: drag the screenshot thumbnail from the corner of the
        // screen, or an image from Finder or a web page) and they join the message like pasted ones.
        .onDrop(of: [.image, .movie, .fileURL], isTargeted: $dropping) { providers in takeDrop(providers) }
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay { Label("Drop to add to your message", systemImage: "photo.badge.plus").font(.headline) }
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        #if targetEnvironment(macCatalyst)
        // A solid dark-grey bar behind the chat name and model, so they read clearly over the scrolling chat.
        .toolbarBackground(Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.09, alpha: 1) : UIColor(white: 0.95, alpha: 1) }), for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        #endif
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(title).font(.subheadline.bold()).lineLimit(1)
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                // Forge chats: call Aster on Forge's voice line, when the Mac has one.
                if chat.appId == "forge", app.provider("forge")?.voice == true {
                    Button { calling = true } label: { Image(systemName: "phone") }
                        .accessibilityLabel("Call Aster")
                }
                Menu {
                    let modes = app.provider(chat.appId)?.modes ?? []
                    if !modes.isEmpty {
                        Picker("Permissions", selection: Binding(
                            get: { chat.permissionMode ?? chat.summary?.permissionMode ?? app.provider(chat.appId)?.defaultMode ?? "default" },
                            set: { m in Task { await chat.setMode(m) } })) {
                            ForEach(modes) { Text($0.label).tag($0.id) }
                        }
                        .pickerStyle(.menu)
                    }
                    // Which model answers in this chat; applies from the next message.
                    let models = switchableModels(app.provider(chat.appId))
                    if !models.isEmpty {
                        Picker("Model", systemImage: "cpu", selection: Binding(
                            get: { chat.currentModel.flatMap { modelChoice($0, in: models)?.id } ?? chat.currentModel ?? "" },
                            set: { chat.chooseModel($0) })) {
                            ForEach(models) { Text($0.label).tag($0.id) }
                        }
                        .pickerStyle(.menu)
                    }
                    Button("Rename", systemImage: "pencil") { newTitle = title; renaming = true }
                    Button("Copy chat ID", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = chat.id.replacingOccurrences(of: #"^(codex|forge|claude-[\w-]+):"#, with: "", options: .regularExpression)
                    }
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
            }
        }
        .alert("Claude app on the Mac", isPresented: Binding(get: { macMessage != nil }, set: { if !$0 { macMessage = nil } })) {
            Button("OK") { macMessage = nil }
        } message: { Text(macMessage ?? "") }
        .alert("Rename chat", isPresented: $renaming) {
            TextField("Title", text: $newTitle)
            Button("Cancel", role: .cancel) {}
            Button("Save") { Task { await chat.rename(newTitle) } }
        }
        .onChange(of: picks) { _, items in Task { await loadPicks(items) } }
        .onChange(of: text) { _, t in app.setDraft(chat.id, t) }
        .task {
            // Whatever was left in the box last time comes back.
            if text.isEmpty, let d = app.drafts[chat.id] { text = d }
            // Testing: `-demoImage` puts a sample photo and text in the box, to check the layout.
            if ProcessInfo.processInfo.arguments.contains("-demoImage"), images.isEmpty {
                let r = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 1200)).image { c in
                    UIColor.systemTeal.setFill(); c.fill(CGRect(x: 0, y: 0, width: 600, height: 1200))
                    UIColor.white.setFill(); c.fill(CGRect(x: 60, y: 200, width: 480, height: 80))
                }
                addImages([r, r])
                text = "Here's the screenshot, what's wrong with this?"
            }
            // Testing: `-demoVideo <file>` adds that video, as if picked from the library.
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-demoVideo"), i + 1 < args.count, images.isEmpty {
                await addVideo(URL(fileURLWithPath: args[i + 1]))
            }
            // Testing: `-call` calls Aster from a Forge chat, as its phone button does.
            if args.contains("-call"), chat.appId == "forge" { calling = true }
        }
        .onChange(of: app.showTools) { _, _ in chat.rebuild() }
        .photosPicker(isPresented: $showLibrary, selection: $picks, maxSelectionCount: 6, matching: .any(of: [.images, .videos]))
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { img in addImages([img]) }.ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $calling) { VoiceCallView() }
        // The call screen covered the chat, which stops its live updates: pick them up again.
        .onChange(of: calling) { _, on in
            if !on { chat.connect(); Task { await chat.load() } }
        }
        // Replies in the app's own typeface: Claude's serif, Codex's sans, Forge's own sizes.
        .environment(\.chatTypography, ChatTypography(app: chat.appId))
    }

    /// Lazy rows are measured as they appear, so settle twice.
    private func pinToBottom() {
        // Scrolling to the last row makes it (and its real height) load; then settle on the true bottom.
        if let last = chat.rows.last?.id { position.scrollTo(id: last, anchor: .bottom) } else { position.scrollTo(edge: .bottom) }
        for delay in [0.1, 0.3, 0.7] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { if atBottom { position.scrollTo(edge: .bottom) } }
        }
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
        if let st = chat.runnerState { bits.append(st == "needs_you" ? "Needs you" : st == "idle" ? "Ready" : chat.waitingOn ?? "Working") }
        else if let live = chat.live {
            let o = ownerLabel(live.owner)
            bits.append(o.isEmpty ? statusLabel(live) : "\(statusLabel(live)) in \(o)")
        }
        if let m = chat.model ?? chat.summary?.model { bits.append(m.replacingOccurrences(of: "claude-", with: "")) }
        bits.append(chat.summary?.shortPath ?? "")
        return bits.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var canSend: Bool {
        preparingVideos == 0 && !(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && images.isEmpty)
    }

    private var composer: some View {
        VStack(spacing: 8) {
            // One box, as in the Claude and ChatGPT apps: photos on top, then the text, then + and Send.
            VStack(alignment: .leading, spacing: 2) {
                if !images.isEmpty || preparingVideos > 0 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(images) { img in
                                Image(uiImage: img.preview).resizable().scaledToFill()
                                    .frame(width: 72, height: 72)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.quaternary))
                                    .overlay(alignment: .bottomLeading) {
                                        if img.video != nil {
                                            Label(Duration.seconds(img.seconds).formatted(.time(pattern: .minuteSecond)), systemImage: "play.fill")
                                                .font(.caption2.bold()).foregroundStyle(.white)
                                                .padding(.horizontal, 5).padding(.vertical, 2)
                                                .background(.black.opacity(0.55), in: Capsule())
                                                .padding(5)
                                        }
                                    }
                                    .overlay(alignment: .topTrailing) {
                                        Button { withAnimation(.snappy) { images.removeAll { $0.id == img.id } } } label: {
                                            Image(systemName: "xmark.circle.fill").font(.system(size: 20)).symbolRenderingMode(.palette)
                                                .foregroundStyle(.white, .black.opacity(0.7))
                                        }
                                        .padding(4)
                                        .accessibilityLabel("Remove photo")
                                    }
                                    .transition(.scale.combined(with: .opacity))
                            }
                            // A video takes a few seconds to shrink and pull stills from.
                            ForEach(0..<preparingVideos, id: \.self) { _ in
                                ProgressView()
                                    .frame(width: 72, height: 72)
                                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                        }
                        .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 2)
                    }
                }
                ComposerField(text: $text, placeholder: "Message \(chat.appTitle)", onImages: { imgs in addImages(imgs) },
                              onVideo: { url in Task { await addVideo(url) } },
                              onSubmit: { if canSend { Task { await send(fork: false) } } },
                              suggestion: chat.working || !images.isEmpty ? nil : chat.suggestion)
                    .padding(.horizontal, 14)
                    .padding(.top, images.isEmpty && preparingVideos == 0 ? 4 : 0)
                HStack(spacing: 8) {
                    Menu {
                        Button { showLibrary = true } label: { Label("Photos & Videos", systemImage: "photo.on.rectangle") }
                        if UIImagePickerController.isSourceTypeAvailable(.camera) {
                            Button { showCamera = true } label: { Label("Take Photo", systemImage: "camera") }
                        }
                        Button { pasteImages() } label: { Label("Paste Image", systemImage: "doc.on.clipboard") }
                            .disabled(!UIPasteboard.general.hasImages)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .background(Color(.tertiarySystemFill), in: Circle())
                    }
                    .accessibilityLabel("Add photos")
                    modeChip
                    ModelMenu(chat: chat)
                    Spacer()
                    sendButton
                }
                .padding(.horizontal, 8).padding(.bottom, 8)
            }
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Color(.separator).opacity(0.4), lineWidth: 0.5))
        }
        .animation(.snappy(duration: 0.25), value: images.count)
    }

    /// How much the chat may do without asking, always in view (like Claude Code's mode line). Tap to change.
    @ViewBuilder private var modeChip: some View {
        let modes = app.provider(chat.appId)?.modes ?? []
        if !modes.isEmpty {
            let current = chat.permissionMode ?? chat.summary?.permissionMode ?? app.provider(chat.appId)?.defaultMode ?? "default"
            let look = modeLook(current)
            Menu {
                Picker("Permissions", selection: Binding(
                    get: { current }, set: { m in Task { await chat.setMode(m) } })) {
                    ForEach(modes) { Text($0.label).tag($0.id) }
                }
            } label: {
                Label(modes.first { $0.id == current }.map { modeShort($0.id, $0.label) } ?? current, systemImage: look.icon)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(look.color)
                    .padding(.horizontal, 10).frame(height: 34)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }
            .accessibilityLabel("Permissions")
        }
    }

    /// Send, or Stop while this phone's run is going and there's nothing typed (as in the Claude and ChatGPT apps).
    @ViewBuilder private var sendButton: some View {
        if chat.working && !canSend {
            Button { Task { await chat.interrupt() } } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Color(.systemBackground))
                    .frame(width: 34, height: 34)
                    .background(Color(uiColor: .label), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop")
        } else {
            Button { Task { await send(fork: false) } } label: {
                Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Color(.systemBackground))
                    .frame(width: 34, height: 34)
                    .background(canSend ? Color(uiColor: .label) : Color(uiColor: .systemGray3), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .accessibilityLabel("Send")
        }
    }

    /// Images dropped on the chat: image data, or image files (a screenshot thumbnail drags its file).
    private func takeDrop(_ providers: [NSItemProvider]) -> Bool {
        var took = false
        for p in providers {
            if let t = movieTypes.first(where: { p.hasItemConformingToTypeIdentifier($0.identifier) }) {
                took = true
                _ = p.loadFileRepresentation(forTypeIdentifier: t.identifier) { url, _ in
                    guard let url else { return }
                    let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + url.pathExtension)
                    guard (try? FileManager.default.copyItem(at: url, to: copy)) != nil else { return }
                    Task { @MainActor in await addVideo(copy) }
                }
            } else if p.canLoadObject(ofClass: UIImage.self) {
                took = true
                _ = p.loadObject(ofClass: UIImage.self) { obj, _ in
                    if let img = obj as? UIImage { DispatchQueue.main.async { addImages([img]) } }
                }
            } else if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                took = true
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    if let u = UTType(filenameExtension: url.pathExtension), movieTypes.contains(where: { u.conforms(to: $0) }) {
                        Task { @MainActor in await addVideo(url) }
                        return
                    }
                    guard let img = UIImage(contentsOfFile: url.path) else { return }
                    DispatchQueue.main.async { addImages([img]) }
                }
            }
        }
        return took
    }

    private func addVideo(_ url: URL) async {
        guard images.count < 8 else { return }
        preparingVideos += 1
        let v = await pendingVideo(from: url)
        preparingVideos -= 1
        if let v { withAnimation(.snappy) { images.append(v) } }
        else { chat.notice = "Couldn't read that video."; chat.noticeCanFork = false }
    }

    private func addImages(_ imgs: [UIImage]) {
        let room = max(0, 8 - images.count)
        let new = imgs.prefix(room).compactMap(pendingImage(from:))
        guard !new.isEmpty else { return }
        withAnimation(.snappy) { images.append(contentsOf: new) }
    }

    private func pasteImages() {
        if let imgs = UIPasteboard.general.images, !imgs.isEmpty { addImages(imgs) }
    }

    /// Clears the box and shows the message at once; if the Mac turns it down, what was typed comes back.
    private func send(fork: Bool) async {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let imgs = images
        guard !t.isEmpty || !imgs.isEmpty, !chat.sending else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        text = ""; images = []
        atBottom = true
        pinToBottom()
        let cid = fork ? UUID().uuidString : clientId
        if let newId = await chat.send(t, images: imgs, fork: fork, clientId: cid) {
            clientId = UUID().uuidString
            if newId != chat.id {
                await app.refresh()
                app.path = [newId]
            }
        } else {
            if text.isEmpty { text = t }
            if images.isEmpty { images = imgs }
        }
    }

    private func loadPicks(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        var imgs: [UIImage] = []
        picks = []
        var movies: [URL] = []
        for item in items {
            if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                if let m = try? await item.loadTransferable(type: PickedMovie.self) { movies.append(m.url) }
            } else if let data = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: data) { imgs.append(img) }
        }
        addImages(imgs)
        for m in movies { await addVideo(m) }
    }
}

final class GeoBox { var last: ScrollGeometry? }

/// Your message waiting on the Mac for the chat's turn there to end. Send now stops that turn and sends it.
private struct WaitingRow: View {
    let message: WaitingMessage
    let appTitle: String
    var sendNow: () -> Void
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
                Text(message.error.map { "Couldn't send: \($0)" } ?? "Sends when \(appTitle) finishes on the Mac")
                    .font(.caption2).foregroundStyle(message.error == nil ? Color.secondary : Color.red)
                HStack(spacing: 14) {
                    Button("Cancel", role: .destructive, action: cancel)
                    Button("Send now") { confirming = true }.bold()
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

private struct NoticeView: View {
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

struct MessageRow: View {
    let item: Item
    let result: Item?
    var photos: [UIImage] = []

    var body: some View {
        switch item.kind {
        case "user":
            HStack {
                Spacer(minLength: 56)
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
                            .lineSpacing(3)
                            .padding(.horizontal, 16).padding(.vertical, 11)
                            .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                    if item.pending {
                        Text("Sending…").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .opacity(item.pending ? 0.6 : 1)
                .animation(.easeOut(duration: 0.2), value: item.pending)
            }
            .padding(.top, 10)          // a little air above each of your messages, so turns read apart
        case "assistant":
            MarkdownView(text: item.text ?? "")
        case "image":
            MadePictures(refs: item.imageRefs ?? [])
        case "tool":
            ToolRow(item: item, result: result)
        case "system":
            Text(item.text ?? "").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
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
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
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
    @ViewBuilder func readingColumn() -> some View {
        #if targetEnvironment(macCatalyst)
        self.containerRelativeFrame(.horizontal) { w, _ in min(w - 24, min(880, max(560, w * 0.68))) }
            .frame(maxWidth: .infinity)
        #else
        self
        #endif
    }
}
