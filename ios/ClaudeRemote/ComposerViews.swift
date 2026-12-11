import SwiftUI
import UIKit
import UniformTypeIdentifiers
import AVFoundation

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

/// Which model answers in this chat, beside the permission mode under the message box. Tap to switch: it applies
/// from the next message and sticks for the chat. Same look as the mode button; on a narrow phone the name
/// shortens before anything else does.
struct ModelMenu: View {
    let chat: ChatModel
    @Environment(AppModel.self) private var app

    var body: some View {
        let p = app.provider(chat.appId)
        let models = switchableModels(p)
        if !models.isEmpty {
            let current = chat.currentModel ?? p?.defaultModel
            let name = current.map { modelShortName($0, in: models) } ?? "Default"
            Menu {
                Section("Model") {
                    Picker("Model", selection: Binding(
                        get: { current.flatMap { modelChoice($0, in: models)?.id } ?? current ?? "" },
                        set: { chat.chooseModel($0) })) {
                        ForEach(models) { Text($0.label).tag($0.id) }
                    }
                }
            } label: {
                Text(name)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 10).frame(height: 34)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }
            .layoutPriority(-1)
            .accessibilityLabel("Model")
            .accessibilityValue(name)
        }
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
