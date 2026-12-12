import SwiftUI
import UIKit
import PDFKit

// The Files tab: the chat's folder as a tree, a search across it, and a reader for text, pictures and PDFs.

struct FileEntry: Codable, Hashable { var name: String; var dir: Bool; var size: Double?; var changed: Double? }
private struct FolderList: Codable { var path: String; var parent: String?; var entries: [FileEntry] }
private struct FoundFiles: Codable { var files: [String] }
struct FileContent: Codable, Equatable {
    var path: String; var name: String; var size: Double?; var changed: Double?
    var kind: String; var text: String?; var cut: Bool?
}

@Observable @MainActor
final class FilesModel {
    @ObservationIgnored private weak var app: AppModel?
    private(set) var root: String
    private(set) var children: [String: [FileEntry]] = [:]
    private(set) var expanded: Set<String> = []
    private(set) var error: String?
    private(set) var found: [String]?
    var query = "" { didSet { if query != oldValue { search() } } }
    /// The file being read.
    private(set) var file: FileContent?
    private(set) var fileData: Data?
    private(set) var fileError: String?
    private(set) var opening: String?
    /// Markdown as its source instead of laid out.
    var source = false
    @ObservationIgnored private var searching: Task<Void, Never>?

    init(app: AppModel, root: String) { self.app = app; self.root = root }

    var tabTitle: String { file?.name ?? "Files" }
    var rootName: String { root.isEmpty ? "~" : shortPath(root) == "~" ? "~" : (root as NSString).lastPathComponent }

    struct Row: Identifiable { let path: String; let entry: FileEntry; let depth: Int; var id: String { path } }
    /// The tree as the list draws it: every open folder followed by what's in it.
    var rows: [Row] {
        var out: [Row] = []
        func add(_ dir: String, _ depth: Int) {
            for e in children[dir] ?? [] {
                let p = dir == "/" ? "/" + e.name : dir + "/" + e.name
                out.append(Row(path: p, entry: e, depth: depth))
                if e.dir, expanded.contains(p) { add(p, depth + 1) }
            }
        }
        add(root, 0)
        return out
    }

    func load() async {
        for d in [root] + expanded { await list(d) }
    }

    private func list(_ dir: String) async {
        guard let api = app?.api else { return }
        do {
            let r: FolderList = try await api.get("/api/files?path=" + API.escape(dir))
            if dir == root, r.path != root { root = r.path }       // "" is the home folder
            if children[r.path] != r.entries { children[r.path] = r.entries }
            if dir == root || r.path == root { error = nil }
        } catch { if dir == root { self.error = error.localizedDescription } else { expanded.remove(dir) } }
    }

    func toggle(_ dir: String) {
        if expanded.remove(dir) == nil {
            expanded.insert(dir)
            Task { await list(dir) }
        }
    }

    func setRoot(_ dir: String) {
        root = dir
        expanded = []
        query = ""
        Task { await list(dir) }
    }
    func up() { if root != "/", !root.isEmpty { setRoot((root as NSString).deletingLastPathComponent) } }

    private func search() {
        searching?.cancel()
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { found = nil; return }
        searching = Task {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let api = app?.api else { return }
            let r: FoundFiles? = try? await api.get("/api/files/find?dir=\(API.escape(root))&q=\(API.escape(q))")
            if !Task.isCancelled { found = r?.files ?? [] }
        }
    }

    func openFile(_ path: String) {
        opening = path
        fileError = nil
        Task {
            guard let api = app?.api else { return }
            do {
                let f: FileContent = try await api.get("/api/files/read?path=" + API.escape(path))
                let d = ["image", "pdf"].contains(f.kind) ? try await api.data("/api/files/raw?path=" + API.escape(path)) : nil
                guard opening == path else { return }
                fileData = d
                file = f
            } catch { if opening == path { fileError = error.localizedDescription } }
            if opening == path { opening = nil }
        }
    }
    func closeFile() { file = nil; fileData = nil; fileError = nil; opening = nil }
    func reload() async {
        await load()
        if let p = file?.path { openFile(p) }
    }
}

struct FilesView: View {
    @Bindable var model: FilesModel
    @State private var width: CGFloat = 0

    var body: some View {
        // With room for both, the tree stays beside the file.
        let wide = width >= 720, reading = model.file != nil || model.fileError != nil
        HStack(spacing: 0) {
            if wide || !reading { tree.frame(maxWidth: wide && reading ? 260 : .infinity) }
            if wide && reading { Rectangle().fill(Color(.separator)).frame(width: 1) }
            if reading { FileReader(model: model, back: !wide).frame(maxWidth: .infinity) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .task { await model.load() }
    }

    private var tree: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(.secondary)
                TextField("Find in \(model.rootName)", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: PanelLook.text))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onKeyPress(.escape) { model.query = ""; return .handled }
                if !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 11)
            .frame(height: PanelLook.control)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            if let e = model.error {
                PanelMessage(icon: "folder", title: "Can't show this folder", text: e, button: "Try Again") { Task { await model.load() } }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let found = model.found {
                            if found.isEmpty { Text("No files match.").font(.footnote).foregroundStyle(.secondary).padding(10) }
                            ForEach(found, id: \.self) { f in foundRow(f) }
                        } else {
                            rootRow
                            ForEach(model.rows) { r in row(r) }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 12)
                }
            }
        }
    }

    private var rootRow: some View {
        Menu {
            // This folder and the ones it's in.
            let parts = ancestors(model.root)
            ForEach(parts, id: \.self) { p in Button(p == "/" ? "/" : shortPath(p)) { model.setRoot(p) } }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder").font(.system(size: 12)).frame(width: 18)
                Text(model.rootName).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
                Spacer(minLength: 0)
            }
            .font(.system(size: PanelLook.text, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(height: PanelLook.row)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel("Folder \(model.rootName)")
    }

    private func ancestors(_ p: String) -> [String] {
        var out = [p], cur = p
        while cur != "/", !cur.isEmpty { cur = (cur as NSString).deletingLastPathComponent; out.append(cur) }
        return out.filter { !$0.isEmpty && $0 != "/Users" }
    }

    private func row(_ r: FilesModel.Row) -> some View {
        let open = model.expanded.contains(r.path)
        return Button { if r.entry.dir { model.toggle(r.path) } else { model.openFile(r.path) } } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                    .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 12).opacity(r.entry.dir ? 1 : 0)
                Image(systemName: r.entry.dir ? "folder" : fileIcon(r.entry.name)).font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 18)
                Text(r.entry.name).lineLimit(1).truncationMode(.middle).foregroundStyle(r.entry.name.hasPrefix(".") ? .secondary : .primary)
                Spacer(minLength: 6)
                if model.opening == r.path { Spinner(size: 11) }
            }
            .font(.system(size: PanelLook.text))
            .padding(.leading, CGFloat(r.depth) * 16)
        }
        .buttonStyle(PanelRowStyle(lit: model.file?.path == r.path))
        .contextMenu {
            Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = r.path }
            if r.entry.dir { Button("Show Only This Folder", systemImage: "folder") { model.setRoot(r.path) } }
        }
        .accessibilityValue(r.entry.dir ? (open ? "Open" : "Closed") : "")
    }

    private func foundRow(_ f: String) -> some View {
        let full = (model.root == "/" ? "" : model.root) + "/" + f
        return Button { model.openFile(full) } label: {
            HStack(spacing: 8) {
                Image(systemName: fileIcon(f)).font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 18)
                Text((f as NSString).lastPathComponent).lineLimit(1).layoutPriority(1)
                Text((f as NSString).deletingLastPathComponent).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 0)
            }
            .font(.system(size: PanelLook.text))
        }
        .buttonStyle(PanelRowStyle(lit: model.file?.path == full))
    }
}

/// A row of a list in the panel: lit under the pointer, or when it's the one open.
struct PanelRowStyle: ButtonStyle {
    var lit = false
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: PanelLook.row, alignment: .leading)
            .background(Color.primary.opacity(lit ? 0.1 : hover || configuration.isPressed ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
    }
}

func fileIcon(_ name: String) -> String {
    switch (name as NSString).pathExtension.lowercased() {
    case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "ico", "bmp", "tiff": "photo"
    case "pdf": "doc.richtext"
    case "md", "txt", "rtf", "log": "doc.text"
    case "json", "yml", "yaml", "toml", "plist", "xml": "curlybraces"
    case "swift", "js", "mjs", "ts", "tsx", "jsx", "py", "rb", "go", "rs", "c", "h", "m", "cpp", "java", "kt", "css", "html", "sh", "zsh": "chevron.left.forwardslash.chevron.right"
    case "zip", "gz", "tar", "dmg": "shippingbox"
    case "mp4", "mov", "m4v": "film"
    case "mp3", "wav", "m4a", "aiff": "waveform"
    default: "doc"
    }
}

private struct FileReader: View {
    let model: FilesModel
    let back: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button { model.closeFile() } label: { PanelIcon(back ? "chevron.left" : "xmark") }.buttonStyle(.plain)
                    .accessibilityLabel(back ? "Back to the files" : "Close file")
                Text(path).font(.system(size: PanelLook.text)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 8)
                if model.opening != nil { Spinner(size: 12) }
                if isMarkdown {
                    Button(model.source ? "Preview" : "Source") { model.source.toggle() }
                        .buttonStyle(.plain).font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                }
                if let t = model.file?.text {
                    Button { UIPasteboard.general.string = t } label: { PanelIcon("doc.on.doc") }.buttonStyle(.plain).accessibilityLabel("Copy the text")
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var isMarkdown: Bool { ["md", "markdown"].contains(((model.file?.name ?? "") as NSString).pathExtension.lowercased()) }
    private var path: String {
        guard let p = model.file?.path else { return "" }
        return p.hasPrefix(model.root + "/") ? String(p.dropFirst(model.root.count + 1)) : shortPath(p)
    }

    @ViewBuilder private var content: some View {
        if let e = model.fileError {
            PanelMessage(icon: "doc", title: "Can't open this file", text: e)
        } else if let f = model.file {
            switch f.kind {
            case "text":
                let text = f.text ?? ""
                if text.isEmpty { PanelMessage(icon: "doc", title: "This file is empty") }
                else if isMarkdown, !model.source, text.utf8.count < 200_000 {
                    ScrollView { MarkdownView(text: text).padding(.horizontal, 18).padding(.vertical, 8).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity) }
                } else {
                    VStack(spacing: 0) {
                        CodeView(text: text, name: f.name)
                        if f.cut == true { Text("Only the first part is shown.").font(.footnote).foregroundStyle(.secondary).padding(8) }
                    }
                }
            case "image":
                if let d = model.fileData, let i = UIImage(data: d) {
                    Image(uiImage: i).resizable().scaledToFit().frame(maxWidth: i.size.width, maxHeight: i.size.height).padding(16)
                } else { PanelMessage(icon: "photo", title: "Can't show this picture") }
            case "pdf":
                if let d = model.fileData { PDFBox(data: d) }
            default:
                PanelMessage(icon: "doc", title: f.name, text: "There's no preview for this kind of file\(f.size.map { " (\(ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)))" } ?? "").")
            }
        }
    }
}

struct FilesMenuItems: View {
    let model: FilesModel
    var body: some View {
        Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.reload() } }
        Button("Go Up a Folder", systemImage: "arrow.up") { model.up() }.disabled(model.root == "/")
        Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = model.file?.path ?? model.root }
    }
}

private struct PDFBox: UIViewRepresentable {
    let data: Data
    func makeUIView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.backgroundColor = .systemBackground
        return v
    }
    func updateUIView(_ v: PDFView, context: Context) {
        if context.coordinator.shown != data { context.coordinator.shown = data; v.document = PDFDocument(data: data) }
    }
    final class Shown { var shown: Data? }
    func makeCoordinator() -> Shown { Shown() }
}

// MARK: - Reading code

/// A whole text file, with line numbers and quiet colors. One text view, so a selection can run across lines.
private struct CodeView: UIViewRepresentable {
    let text: String
    let name: String

    func makeUIView(context: Context) -> UITextView {
        let lines = NumberedLines()
        let store = NSTextStorage()
        let box = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        box.widthTracksTextView = true
        lines.allowsNonContiguousLayout = true
        lines.addTextContainer(box)
        store.addLayoutManager(lines)
        let v = UITextView(frame: .zero, textContainer: box)
        v.isEditable = false
        v.backgroundColor = .clear
        v.alwaysBounceVertical = true
        return v
    }

    func updateUIView(_ v: UITextView, context: Context) {
        let c = context.coordinator
        guard c.text != text || c.name != name else { return }
        c.text = text; c.name = name
        (v.layoutManager as? NumberedLines)?.index(text)
        let digits = CGFloat(max(3, String(text.utf8.reduce(1) { $1 == 10 ? $0 + 1 : $0 }).count))
        v.textContainerInset = UIEdgeInsets(top: 4, left: digits * 7.3 + 22, bottom: 16, right: 10)
        v.textStorage.setAttributedString(CodeColors.color(text, file: name))
        v.setContentOffset(.zero, animated: false)
    }
    final class Shown { var text: String?; var name: String? }
    func makeCoordinator() -> Shown { Shown() }
}

private final class NumberedLines: NSLayoutManager {
    private var starts: [Int] = [0]
    func index(_ s: String) {
        let n = s as NSString
        starts = [0]
        var at = 0
        while at < n.length {
            let r = n.range(of: "\n", range: NSRange(location: at, length: n.length - at))
            guard r.location != NSNotFound else { break }
            at = r.location + 1
            starts.append(at)
        }
    }

    override func drawBackground(forGlyphRange glyphs: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphs, at: origin)
        let look: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: UIColor.tertiaryLabel]
        enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, g, _ in
            let c = self.characterIndexForGlyph(at: g.location)
            // The first piece of a line only: what wraps under it has no number.
            var lo = 0, hi = self.starts.count - 1
            while lo < hi { let m = (lo + hi + 1) / 2; if self.starts[m] <= c { lo = m } else { hi = m - 1 } }
            guard self.starts[lo] == c else { return }
            let s = "\(lo + 1)" as NSString, w = s.size(withAttributes: look).width
            s.draw(at: CGPoint(x: origin.x - 12 - w, y: origin.y + rect.minY + 1.5), withAttributes: look)
        }
    }
}

/// Comments, strings, numbers and the common keywords, close enough for reading in any language.
enum CodeColors {
    static let font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static func pair(_ dark: UInt32, _ light: UInt32) -> UIColor {
        UIColor { let v = $0.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1) }
    }
    private static let colors: [(String, UIColor)] = [
        ("c", pair(0x7F868F, 0x6B737C)), ("s", pair(0x9CCB86, 0x2B7A3D)), ("k", pair(0xC99BEA, 0x8B2FB0)), ("n", pair(0xE0B172, 0x9A5B00)),
    ]
    private static let words = "func|let|var|const|function|return|if|else|for|while|in|of|import|from|export|default|class|struct|enum|extension|protocol|interface|type|static|private|public|fileprivate|internal|final|override|init|self|this|super|guard|switch|case|break|continue|do|try|catch|throw|throws|async|await|new|nil|null|undefined|true|false|None|True|False|def|lambda|with|as|is|not|and|or|pass|yield|elif|except|finally|raise|fn|impl|pub|use|mut|match|package|void|int|char|bool|string|weak|some|any|where|typealias|deinit|then|fi|done|esac|echo|local|readonly"

    static func color(_ text: String, file: String) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = 2.5
        let out = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor.label, .paragraphStyle: p])
        guard text.utf8.count < 250_000 else { return out }
        let ext = (file as NSString).pathExtension.lowercased()
        if ["txt", "md", "log", "csv", ""].contains(ext) { return out }
        let hash = ["py", "rb", "sh", "zsh", "bash", "yml", "yaml", "toml", "pl", "r", "conf"].contains(ext)
        let comment = hash ? "#[^\n]*" : ["html", "xml", "plist", "svg"].contains(ext) ? "<!--[\\s\\S]*?-->" : ["json"].contains(ext) ? "(?!)" : "//[^\n]*|/\\*[\\s\\S]*?\\*/"
        let pattern = "(?<c>\(comment))|(?<s>\"(?:\\\\.|[^\"\\\\\n])*\"|'(?:\\\\.|[^'\\\\\n])*'|`(?:\\\\.|[^`\\\\])*`)|(?<k>\\b(?:\(words))\\b)|(?<n>\\b(?:0x[0-9a-fA-F]+|\\d[\\d_.]*)\\b)"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return out }
        re.enumerateMatches(in: text, range: NSRange(location: 0, length: out.length)) { m, _, _ in
            guard let m else { return }
            for (name, color) in colors {
                let r = m.range(withName: name)
                if r.location != NSNotFound { out.addAttribute(.foregroundColor, value: color, range: r); return }
            }
        }
        return out
    }
}
