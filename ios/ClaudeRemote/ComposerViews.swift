import SwiftUI
import UIKit
import UniformTypeIdentifiers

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
    /// On a Mac keyboard, Return sends (Shift-Return starts a new line).
    var onSubmit: (() -> Void)? = nil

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
        v.placeholder.text = placeholder
        v.onImages = onImages
        v.onSubmit = onSubmit
        v.text = text
        v.refreshPlaceholder()
        return v
    }

    func updateUIView(_ v: PasteTextView, context: Context) {
        context.coordinator.parent = self
        v.onImages = onImages
        v.onSubmit = onSubmit
        v.placeholder.text = placeholder
        if v.text != text { v.text = text; v.refreshPlaceholder() }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView v: PasteTextView, context: Context) -> CGSize? {
        let w = proposal.width ?? 280
        let fit = v.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude))
        let line = v.font?.lineHeight ?? 22
        let cap = line * CGFloat(maxLines) + v.textContainerInset.top + v.textContainerInset.bottom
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
    var onSubmit: (() -> Void)?
    let placeholder = UILabel()

    #if targetEnvironment(macCatalyst)
    /// Return sends (Shift-Return or Option-Return adds a line). A key command takes priority over the text
    /// view's own newline, which a plain key-press hook doesn't always get to see first.
    override var keyCommands: [UIKeyCommand]? {
        guard onSubmit != nil else { return super.keyCommands }
        let send = UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(sendFromKeyboard))
        send.wantsPriorityOverSystemBehavior = true
        let enter = UIKeyCommand(input: "\u{3}", modifierFlags: [], action: #selector(sendFromKeyboard))   // keypad Enter
        enter.wantsPriorityOverSystemBehavior = true
        return [send, enter] + (super.keyCommands ?? [])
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
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(equalTo: leadingAnchor),
            placeholder.topAnchor.constraint(equalTo: topAnchor, constant: 8),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func refreshPlaceholder() { placeholder.isHidden = !text.isEmpty }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), UIPasteboard.general.hasImages { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        let pb = UIPasteboard.general
        if pb.hasImages, let imgs = pb.images, !imgs.isEmpty {
            onImages?(imgs)
            return
        }
        super.paste(sender)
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
