import SwiftUI
import UIKit
import UniformTypeIdentifiers
import AVFoundation
import PhotosUI

// MARK: - Images

/// Shrinks a picked, pasted or shot image to something quick to send, as JPEG.
func pendingImage(from img: UIImage) -> PendingImage? {
    let maxSide: CGFloat = 1800
    let k = min(1, maxSide / max(img.size.width, img.size.height, 1))
    let size = CGSize(width: (img.size.width * k).rounded(), height: (img.size.height * k).rounded())
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 1
    let small = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
    guard let jpg = small.jpegData(compressionQuality: 0.85) else { return nil }
    return PendingImage(preview: small, base64: jpg.base64EncodedString())
}

/// Videos Omni accepts from the clipboard, a drop or the library.
let movieTypes: [UTType] = [.movie, .video, .mpeg4Movie, .quickTimeMovie]

/// A video for the message: a 720p copy (quick to send over Tailscale) plus four stills, since Claude reads
/// pictures but can't play video. The Mac gets the file so Claude can look closer if it needs to.
func pendingVideo(from src: URL) async -> PendingImage? {
    let asset = AVURLAsset(url: src)
    guard let dur = try? await asset.load(.duration).seconds, dur.isFinite, dur > 0 else { return nil }
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    gen.maximumSize = CGSize(width: 1600, height: 1600)
    var stills: [UIImage] = []
    for f in [0.05, 0.35, 0.65, 0.95] {
        if let (cg, _) = try? await gen.image(at: CMTime(seconds: dur * f, preferredTimescale: 600)) { stills.append(UIImage(cgImage: cg)) }
    }
    guard let first = stills.first, let cover = pendingImage(from: first) else { return nil }
    let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
    if let ex = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset1280x720) {
        do { try await ex.export(to: out, as: .mp4) } catch { return nil }
    } else { return nil }
    return PendingImage(preview: cover.preview, base64: cover.base64, video: out, seconds: dur,
                        stills: stills.compactMap { pendingImage(from: $0)?.base64 })
}

/// A video picked from the photo library, copied somewhere Omni can read it.
struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { got in
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + (got.file.pathExtension.isEmpty ? "mov" : got.file.pathExtension))
            try FileManager.default.copyItem(at: got.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}

/// An image from the clipboard, for the system Paste button (which pastes without the "Allow Paste" prompt).
struct PastedImage: Transferable {
    let image: UIImage
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .image) { data in
            guard let img = UIImage(data: data) else { throw CocoaError(.fileReadCorruptFile) }
            return PastedImage(image: img)
        }
    }
}

// MARK: - Text field that takes pasted images

/// A growing multi-line text view. Paste (long-press → Paste, or ⌘V) with an image on the clipboard
/// adds the image to the message instead of doing nothing, as SwiftUI's TextField does.
struct ComposerField: UIViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var maxLines = 6
    var onImages: ([UIImage]) -> Void
    var onVideo: ((URL) -> Void)? = nil
    /// On a Mac keyboard, Return sends (Shift-Return starts a new line).
    var onSubmit: (() -> Void)? = nil
    /// Claude Code's guess at your next message: gray in the empty box; swipe right on it (Tab on a Mac) to use it.
    var suggestion: String? = nil
    /// Puts the cursor in the box (keyboard up) when it appears and again whenever this changes. Nil: only on a tap.
    var focus: Int? = nil

    func makeUIView(context: Context) -> PasteTextView {
        let v = PasteTextView()
        v.delegate = context.coordinator
        v.font = .preferredFont(forTextStyle: .body)
        v.adjustsFontForContentSizeCategory = true
        v.backgroundColor = .clear
        v.textContainerInset = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        v.textContainer.lineFragmentPadding = 0
        v.isScrollEnabled = false
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.basePlaceholder = placeholder
        v.onImages = onImages
        v.onVideo = onVideo
        v.onSubmit = onSubmit
        v.suggestion = suggestion
        v.text = text
        v.refreshPlaceholder()
        context.coordinator.focus = focus
        if focus != nil { v.focusWhenShown = true }
        return v
    }

    func updateUIView(_ v: PasteTextView, context: Context) {
        context.coordinator.parent = self
        v.onImages = onImages
        v.onVideo = onVideo
        v.onSubmit = onSubmit
        v.basePlaceholder = placeholder
        v.suggestion = suggestion
        if v.text != text { v.text = text }
        v.refreshPlaceholder()
        if focus != context.coordinator.focus {
            context.coordinator.focus = focus
            if focus != nil {
                if v.window != nil { DispatchQueue.main.async { v.becomeFirstResponder() } } else { v.focusWhenShown = true }
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView v: PasteTextView, context: Context) -> CGSize? {
        let w = proposal.width ?? 280
        var fit = v.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude))
        let line = v.font?.lineHeight ?? 22
        let cap = line * CGFloat(maxLines) + v.textContainerInset.top + v.textContainerInset.bottom
        // A suggestion can run to a few lines; the empty box grows to show it.
        if v.text.isEmpty, !v.placeholder.isHidden {
            let ph = v.placeholder.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height
            fit.height = max(fit.height, ph + v.textContainerInset.top + v.textContainerInset.bottom)
        }
        let scroll = fit.height > cap
        if v.isScrollEnabled != scroll { DispatchQueue.main.async { v.isScrollEnabled = scroll } }
        return CGSize(width: w, height: min(fit.height, cap))
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposerField
        var focus: Int?
        init(parent: ComposerField) { self.parent = parent }
        func textViewDidChange(_ v: UITextView) {
            parent.text = v.text
            (v as? PasteTextView)?.refreshPlaceholder()
        }
    }
}

final class PasteTextView: UITextView {
    var onImages: (([UIImage]) -> Void)?
    var onVideo: ((URL) -> Void)?
    private var clipboardVideoType: String? {
        UIPasteboard.general.types.first { t in UTType(t).map { u in movieTypes.contains { u.conforms(to: $0) } } ?? false }
    }
    var onSubmit: (() -> Void)?
    /// Become first responder as soon as the box is on screen.
    var focusWhenShown = false
    let placeholder = UILabel()
    var basePlaceholder = ""
    var suggestion: String? {
        didSet { if oldValue != suggestion { refreshPlaceholder(); invalidateIntrinsicContentSize() } }
    }
    private let swipe = UISwipeGestureRecognizer()
    private let swipeRules = SwipeRules()
    private var showsSuggestion: Bool { text.isEmpty && !(suggestion ?? "").isEmpty }

    #if targetEnvironment(macCatalyst)
    /// Return sends (Shift-Return or Option-Return adds a line). A key command takes priority over the text
    /// view's own newline, which a plain key-press hook doesn't always get to see first.
    override var keyCommands: [UIKeyCommand]? {
        guard onSubmit != nil else { return super.keyCommands }
        let send = UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(sendFromKeyboard))
        send.wantsPriorityOverSystemBehavior = true
        let enter = UIKeyCommand(input: "\u{3}", modifierFlags: [], action: #selector(sendFromKeyboard))   // keypad Enter
        enter.wantsPriorityOverSystemBehavior = true
        var cmds = [send, enter]
        if showsSuggestion {
            // Tab takes the gray suggestion, as in Claude Code.
            let tab = UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(acceptSuggestion))
            tab.wantsPriorityOverSystemBehavior = true
            cmds.append(tab)
        }
        return cmds + (super.keyCommands ?? [])
    }

    @objc private func sendFromKeyboard() {
        if markedTextRange != nil { insertText("\n"); return }   // finishing a dictation/IME word
        onSubmit?()
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if let onSubmit, let key = presses.first?.key, key.keyCode == .keyboardReturnOrEnter || key.keyCode == .keypadEnter,
           !key.modifierFlags.contains(.shift), !key.modifierFlags.contains(.alternate), markedTextRange == nil {
            onSubmit()
            return
        }
        super.pressesBegan(presses, with: event)
    }
    #endif

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        placeholder.textColor = .placeholderText
        placeholder.font = .preferredFont(forTextStyle: .body)
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.numberOfLines = 4
        placeholder.lineBreakMode = .byTruncatingTail
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(equalTo: frameLayoutGuide.leadingAnchor),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: frameLayoutGuide.trailingAnchor),
            placeholder.topAnchor.constraint(equalTo: topAnchor, constant: 8),
        ])
        // Swipe right across the gray suggestion to put it in the box.
        swipe.direction = .right
        swipe.addTarget(self, action: #selector(acceptSuggestion))
        swipeRules.canBegin = { [weak self] in self?.showsSuggestion ?? false }
        swipe.delegate = swipeRules
        addGestureRecognizer(swipe)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard focusWhenShown, window != nil else { return }
        focusWhenShown = false
        DispatchQueue.main.async { [weak self] in self?.becomeFirstResponder() }
    }

    func refreshPlaceholder() {
        placeholder.isHidden = !text.isEmpty
        placeholder.text = showsSuggestion ? suggestion : basePlaceholder
        if showsSuggestion, let s = suggestion {
            accessibilityHint = "Suggested: \(s). Swipe right to use it."
            accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Use suggestion") { [weak self] _ in
                self?.acceptSuggestion(); return true
            }]
        } else {
            accessibilityHint = nil
            accessibilityCustomActions = nil
        }
    }

    @objc func acceptSuggestion() {
        guard showsSuggestion, let s = suggestion else { return }
        text = s
        delegate?.textViewDidChange?(self)   // tells SwiftUI, which keeps the draft
        selectedRange = NSRange(location: (s as NSString).length, length: 0)
        invalidateIntrinsicContentSize()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), UIPasteboard.general.hasImages || clipboardVideoType != nil { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        let pb = UIPasteboard.general
        if let t = clipboardVideoType, let data = pb.data(forPasteboardType: t) {
            let ext = UTType(t)?.preferredFilenameExtension ?? "mov"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
            if (try? data.write(to: url)) != nil { onVideo?(url); return }
        }
        if pb.hasImages, let imgs = pb.images, !imgs.isEmpty {
            onImages?(imgs)
            return
        }
        super.paste(sender)
    }
}

/// The suggestion swipe only starts over a suggestion and works alongside the text view's own gestures. While a
/// suggestion shows, the swipe-back-from-anywhere gesture (and other pans around the box) wait for it, so a swipe
/// right on the suggestion fills the box instead of leaving the chat. With no suggestion it fails at once.
private final class SwipeRules: NSObject, UIGestureRecognizerDelegate {
    var canBegin: () -> Bool = { false }
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { canBegin() }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other.view === g.view
    }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other.view !== g.view && other is UIPanGestureRecognizer
    }
}

// MARK: - Attachments

/// Pictures and videos waiting to go with a message. A chat's message box and the new-chat screen each keep one;
/// they're added from the + menu, by pasting, by dropping them on the screen, or from the library or camera.
@Observable
@MainActor
final class PendingAttachments {
    var items: [PendingImage] = []
    /// Videos still being shrunk (that takes a few seconds each).
    var preparing = 0
    /// Something couldn't be added (a video that won't read).
    @ObservationIgnored var onError: (String) -> Void = { _ in }

    var isEmpty: Bool { items.isEmpty && preparing == 0 }

    func add(_ imgs: [UIImage]) {
        let room = max(0, 8 - items.count)
        let new = imgs.prefix(room).compactMap(pendingImage(from:))
        guard !new.isEmpty else { return }
        withAnimation(.snappy) { items.append(contentsOf: new) }
    }

    func addVideo(_ url: URL) async {
        guard items.count < 8 else { return }
        preparing += 1
        let v = await pendingVideo(from: url)
        preparing -= 1
        if let v { withAnimation(.snappy) { items.append(v) } } else { onError("Couldn't read that video.") }
    }

    func remove(_ id: UUID) {
        withAnimation(.snappy) { items.removeAll { $0.id == id } }
    }

    func paste() {
        if let imgs = UIPasteboard.general.images, !imgs.isEmpty { add(imgs) }
    }

    func load(_ picks: [PhotosPickerItem]) async {
        var imgs: [UIImage] = []
        var movies: [URL] = []
        for item in picks {
            if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                if let m = try? await item.loadTransferable(type: PickedMovie.self) { movies.append(m.url) }
            } else if let data = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: data) { imgs.append(img) }
        }
        add(imgs)
        for m in movies { await addVideo(m) }
    }

    /// Things dropped on the screen: image data, or image and video files (a screenshot thumbnail drags its file).
    func take(_ providers: [NSItemProvider]) -> Bool {
        var took = false
        for p in providers {
            if let t = movieTypes.first(where: { p.hasItemConformingToTypeIdentifier($0.identifier) }) {
                took = true
                _ = p.loadFileRepresentation(forTypeIdentifier: t.identifier) { url, _ in
                    guard let url else { return }
                    let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + url.pathExtension)
                    guard (try? FileManager.default.copyItem(at: url, to: copy)) != nil else { return }
                    Task { @MainActor in await self.addVideo(copy) }
                }
            } else if p.canLoadObject(ofClass: UIImage.self) {
                took = true
                _ = p.loadObject(ofClass: UIImage.self) { obj, _ in
                    guard let img = obj as? UIImage else { return }
                    Task { @MainActor in self.add([img]) }
                }
            } else if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                took = true
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    if let u = UTType(filenameExtension: url.pathExtension), movieTypes.contains(where: { u.conforms(to: $0) }) {
                        Task { @MainActor in await self.addVideo(url) }
                        return
                    }
                    guard let img = UIImage(contentsOfFile: url.path) else { return }
                    Task { @MainActor in self.add([img]) }
                }
            }
        }
        return took
    }
}

/// What a message's pictures become for the Mac: each picture as JPEG, and each video uploaded first, with a line in
/// the text saying where it is and a few stills from it sent as pictures (Claude reads pictures, not video).
func messagePayload(_ text: String, _ items: [PendingImage], api: API) async throws -> (text: String, images: [[String: String]]) {
    var sendText = text
    var pictures: [String] = []
    for img in items {
        guard let v = img.video else { pictures.append(img.base64); continue }
        let path = try await api.upload(v, ext: "mp4")
        let secs = Int(img.seconds.rounded())
        sendText += (sendText.isEmpty ? "" : "\n\n") + "[Video, \(secs) s: \(path) — \(img.stills.count) stills from it are attached]"
        pictures.append(contentsOf: img.stills)
    }
    return (sendText, pictures.map { ["type": "image/jpeg", "data": $0] })
}

/// The photo library and camera for the + menu; what's picked joins the message.
struct AttachmentSources: ViewModifier {
    let attachments: PendingAttachments
    @Binding var library: Bool
    @Binding var camera: Bool
    @State private var picks: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $library, selection: $picks, maxSelectionCount: 6, matching: .any(of: [.images, .videos]))
            .fullScreenCover(isPresented: $camera) {
                CameraPicker { img in attachments.add([img]) }.ignoresSafeArea()
            }
            .onChange(of: picks) { _, items in
                guard !items.isEmpty else { return }
                picks = []
                Task { await attachments.load(items) }
            }
    }
}

/// Pictures and videos dropped anywhere on the screen join the message, as pasted ones do (on a Mac: the screenshot
/// thumbnail from the corner of the screen, or an image from Finder or a web page).
struct AttachmentDrop: ViewModifier {
    let attachments: PendingAttachments
    @State private var dropping = false

    func body(content: Content) -> some View {
        content
            .onDrop(of: [.image, .movie, .fileURL], isTargeted: $dropping) { providers in attachments.take(providers) }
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
    }
}

/// Pictures waiting to go, in a row along the top of the message box. Each has an × to take it out.
struct AttachmentStrip: View {
    let attachments: PendingAttachments

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(attachments.items) { img in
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
                            Button { attachments.remove(img.id) } label: {
                                Image(systemName: "xmark.circle.fill").font(.system(size: 20)).symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.7))
                            }
                            .padding(4)
                            .accessibilityLabel("Remove photo")
                        }
                        .transition(.scale.combined(with: .opacity))
                }
                // A video takes a few seconds to shrink and pull stills from.
                ForEach(0..<attachments.preparing, id: \.self) { _ in
                    ProgressView()
                        .frame(width: 72, height: 72)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 2)
        }
    }
}

// MARK: - Message box

/// The rounded message box, the same in a chat and on the new-chat screen (like the Codex and Claude apps): pictures
/// waiting to go on top, then the text, then a row of controls (+, the model, the permission shield, Send).
struct MessageBox<Controls: View>: View {
    @Binding var text: String
    let placeholder: String
    /// Nil where only text can be sent (assistants).
    let attachments: PendingAttachments?
    /// What to do with a picture pasted into a box that only takes text.
    var onPicture: () -> Void = {}
    var suggestion: String? = nil
    var focus: Int? = nil
    let onSubmit: () -> Void
    @ViewBuilder var controls: Controls

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let attachments, !attachments.isEmpty { AttachmentStrip(attachments: attachments) }
            ComposerField(text: $text, placeholder: placeholder,
                          onImages: { imgs in if let attachments { attachments.add(imgs) } else { onPicture() } },
                          onVideo: { url in if let attachments { Task { await attachments.addVideo(url) } } else { onPicture() } },
                          onSubmit: onSubmit, suggestion: suggestion, focus: focus)
                .padding(.horizontal, 14)
                .padding(.top, attachments?.isEmpty ?? true ? 4 : 0)
            HStack(spacing: 6) { controls }
                .padding(.leading, 6).padding(.trailing, 8).padding(.bottom, 8)
        }
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Color(.separator).opacity(0.4), lineWidth: 0.5))
        .animation(.snappy(duration: 0.25), value: attachments?.items.count)
        .animation(.snappy(duration: 0.25), value: attachments?.preparing)
    }
}

/// The + at the start of the box's controls: photos and videos, the camera, or a picture on the clipboard.
struct AddMenu: View {
    let attachments: PendingAttachments
    @Binding var library: Bool
    @Binding var camera: Bool
    @ScaledMetric(relativeTo: .title3) private var side: CGFloat = 34

    var body: some View {
        Menu {
            Button { library = true } label: { Label("Photos & Videos", systemImage: "photo.on.rectangle") }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button { camera = true } label: { Label("Take Photo", systemImage: "camera") }
            }
            Button { attachments.paste() } label: { Label("Paste Image", systemImage: "doc.on.clipboard") }
                .disabled(!UIPasteboard.general.hasImages)
        } label: {
            Image(systemName: "plus")
                .font(.title3)
                .foregroundStyle(.primary)
                .frame(width: side, height: side)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Add photos")
    }
}

/// How much the chat may do without asking: a shield whose color shows the mode (see `modeLook`). Tap to change.
struct PermissionMenu: View {
    let modes: [Choice]
    let current: String
    let app: String
    let pick: (String) -> Void
    @ScaledMetric(relativeTo: .title3) private var side: CGFloat = 34

    var body: some View {
        if !modes.isEmpty {
            let look = modeLook(current, app: app)
            Menu {
                Picker("Permissions", selection: Binding(get: { current }, set: pick)) {
                    ForEach(modes) { m in Label(m.label, systemImage: modeLook(m.id, app: app).icon).tag(m.id) }
                }
            } label: {
                Image(systemName: look.icon)
                    .font(.title3)
                    .foregroundStyle(look.color)
                    .frame(width: side, height: side)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Permissions")
            .accessibilityValue(modes.first { $0.id == current }?.label ?? current)
        }
    }
}

/// Send (an arrow in a circle), or Stop while this phone's run is going and nothing is typed, as in the Claude and
/// ChatGPT apps. A spinner while a new chat starts.
struct SendButton: View {
    let canSend: Bool
    var busy = false
    var stop: (() -> Void)? = nil
    let send: () -> Void
    @ScaledMetric(relativeTo: .subheadline) private var side: CGFloat = 34

    var body: some View {
        if let stop, !canSend {
            Button(action: stop) {
                Image(systemName: "stop.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color(.systemBackground))
                    .frame(width: side, height: side)
                    .background(Color(uiColor: .label), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop")
        } else {
            Button(action: send) {
                Group {
                    if busy { ProgressView().tint(Color(.systemBackground)) }
                    else { Image(systemName: "arrow.up").font(.subheadline.weight(.bold)) }
                }
                .foregroundStyle(Color(.systemBackground))
                .frame(width: side, height: side)
                .background(canSend || busy ? Color(uiColor: .label) : Color(uiColor: .systemGray3), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canSend || busy)
            .accessibilityLabel("Send")
        }
    }
}

// MARK: - Model button

/// The models a chat can switch to: the app's list from the Mac, without "Default" and Codex profiles (a profile
/// can only be picked when a chat starts). The model button and the ⋯ menu share it.
func switchableModels(_ p: ProviderInfo?) -> [Choice] {
    (p?.models ?? []).filter { !$0.id.isEmpty && !$0.id.hasPrefix("profile:") }
}

/// The list entry for a model the Mac named: the same id, a dated one ("claude-haiku-5-5-20261001"), one with
/// a context suffix ("claude-sonnet-5-5[1m]"), or an alias ("haiku").
func modelChoice(_ id: String, in models: [Choice]) -> Choice? {
    let m = id.lowercased().replacingOccurrences(of: #"\[.*\]$"#, with: "", options: .regularExpression)
    return models.first { $0.id.lowercased() == m }
        ?? models.first { m.hasPrefix($0.id.lowercased() + "-") }
        ?? models.first { $0.id.lowercased().split(separator: "-").contains(Substring(m)) }
}

/// A model's name for tight spots: its label in the app's list ("Sonnet 5.5"), else the id without "claude-".
func modelShortName(_ id: String, in models: [Choice]) -> String {
    modelChoice(id, in: models)?.label ?? id.replacingOccurrences(of: "claude-", with: "")
}

/// The model under the message box as plain text, like the Codex app: the model's name, then the effort in gray
/// when the app has efforts. Tap to pick. Codex profiles (only when a chat starts) get their own section.
struct ModelPicker: View {
    let models: [Choice]
    /// The picked id, matched against `models`.
    let selection: String
    let name: String
    let choose: (String) -> Void
    var efforts: [Choice] = []
    var effort = ""
    var chooseEffort: (String) -> Void = { _ in }

    var body: some View {
        if !models.isEmpty {
            let plain = models.filter { $0.group != "profile" }
            let profiles = models.filter { $0.group == "profile" }
            let effortName = efforts.first { $0.id == effort }?.label
            Menu {
                Picker("Model", selection: Binding(get: { selection }, set: choose)) {
                    Section("Model") { ForEach(plain) { Text($0.label).tag($0.id) } }
                    if !profiles.isEmpty {
                        Section("Profiles") { ForEach(profiles) { Text($0.label).tag($0.id) } }
                    }
                }
                if !efforts.isEmpty {
                    Picker("Effort", selection: Binding(get: { effort }, set: chooseEffort)) {
                        Section("Effort") {
                            Text("Default").tag("")
                            ForEach(efforts) { Text($0.label).tag($0.id) }
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(name).fontWeight(.semibold).foregroundStyle(.primary)
                    if let effortName { Text(effortName).foregroundStyle(.secondary) }
                }
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 4)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .layoutPriority(-1)
            .accessibilityLabel("Model")
            .accessibilityValue([name, effortName].compactMap { $0 }.joined(separator: ", "))
        }
    }
}

/// Which model answers in this chat. Tap to switch: it applies from the next message and sticks for the chat. On a
/// narrow phone the name shortens before anything else does.
struct ModelMenu: View {
    let chat: ChatModel
    @Environment(AppModel.self) private var app

    var body: some View {
        let p = app.provider(chat.appId)
        let models = switchableModels(p)
        let current = chat.currentModel ?? p?.defaultModel
        ModelPicker(models: models,
                    selection: current.flatMap { modelChoice($0, in: models)?.id } ?? current ?? "",
                    name: current.map { modelShortName($0, in: models) } ?? "Default",
                    choose: { chat.chooseModel($0) })
    }
}

// MARK: - Camera

struct CameraPicker: UIViewControllerRepresentable {
    var onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let c = UIImagePickerController()
        c.sourceType = .camera
        c.delegate = context.coordinator
        return c
    }
    func updateUIViewController(_ c: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ p: CameraPicker) { parent = p }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let img = info[.originalImage] as? UIImage { parent.onImage(img) }
            parent.dismiss()
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}
