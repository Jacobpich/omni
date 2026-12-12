import SwiftUI

/// Lightweight Markdown: code blocks, headings, lists, quotes, tables (monospaced, in a box), inline styles.
/// Set in the chat's own typeface (`chatTypography`, from the chat's app).
struct MarkdownView: View {
    let text: String
    @Environment(\.chatTypography) private var type
    /// Line and paragraph spacing grow with Dynamic Type, like the text.
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1
    private var blocks: [MDBlock] { MDBlock.parse(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: type.blockSpacing * textScale) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in
                switch b {
                case .code(let code):
                    CodeBox(code: code)
                case .heading(let level, let t):
                    Text(inline(t)).font(type.heading(level))
                        .padding(.top, 4)
                case .bullet(let marker, let t, let indent):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(marker).foregroundStyle(.secondary).monospacedDigit()
                        Text(inline(t)).lineSpacing(type.listLeading * textScale)
                    }
                    .font(type.body)
                    .padding(.leading, CGFloat(indent) * 14)
                    // Its dot, the gap and the text are each rounded up to whole pixels, which can make the row a
                    // third of a point wider than offered; held to the offer, it can't widen the chat.
                    .exactWidth()
                case .quote(let t):
                    Text(inline(t)).font(type.body).lineSpacing(type.leading * textScale).foregroundStyle(.secondary)
                        .padding(.leading, 10)
                        .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 3) }
                case .table(let t):
                    TableBox(table: t)
                case .rule:
                    Divider()
                case .paragraph(let t):
                    Text(inline(t)).font(type.body).lineSpacing(type.leading * textScale)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func inline(_ s: String) -> AttributedString {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                           failurePolicy: .returnPartiallyParsedIfPossible)
        var a = (try? AttributedString(markdown: Self.linkify(s), options: opts)) ?? AttributedString(s)
        for run in a.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                a[run.range].font = type.code
                a[run.range].backgroundColor = Color(.tertiarySystemFill)
            }
            if run.link != nil {
                a[run.range].foregroundColor = .accentColor
                a[run.range].underlineStyle = .single
            }
        }
        return a
    }
}

private let urlPattern = try! NSRegularExpression(pattern: #"(?<![\(\[<])(https?://[^\s<>()\[\]`]+[^\s<>()\[\]`.,;:!?'"])"#)

extension MarkdownView {
    /// Bare web addresses become clickable links (ones already in [text](url) or `code` are left alone).
    static func linkify(_ s: String) -> String {
        guard s.contains("http") else { return s }
        var out = ""
        var inCode = false
        // Split on backticks so `code` stays untouched.
        for (i, part) in s.components(separatedBy: "`").enumerated() {
            if i > 0 { out += "`"; inCode.toggle() }
            if inCode { out += part; continue }
            let ns = part as NSString
            out += urlPattern.stringByReplacingMatches(in: part, range: NSRange(location: 0, length: ns.length),
                                                       withTemplate: "[$1]($1)")
        }
        return out
    }
}

/// A command or code from a reply, the way Claude shows it: a box you can read at a glance, with a
/// Copy button. Shell commands get light coloring (the command itself, flags, quoted text and addresses).
struct CodeBox: View {
    let code: String
    @Environment(\.chatTypography) private var type
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            // Long lines scroll sideways inside the box (only when there's more to see); the chat stays put.
            ScrollView(.horizontal, showsIndicators: false) {
                Text(Self.highlight(code))
                    .font(type.code)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.vertical, 12).padding(.leading, 14).padding(.trailing, 4)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            Button {
                UIPasteboard.general.string = code
                withAnimation { copied = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { withAnimation { copied = false } }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(copied ? Color.green : Color.secondary)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 6).padding(.trailing, 6)
            .help("Copy")
            .accessibilityLabel(copied ? "Copied" : "Copy")
        }
        .exactWidth()
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }

    /// Light shell coloring: first word of each line, -flags, "quoted"/'quoted' text and URLs/paths.
    static func highlight(_ code: String) -> AttributedString {
        var out = AttributedString()
        let blue = Color(red: 0.45, green: 0.68, blue: 1.0), green = Color(red: 0.55, green: 0.80, blue: 0.45)
        let lines = code.components(separatedBy: "\n")
        for (li, line) in lines.enumerated() {
            if li > 0 { out += AttributedString("\n") }
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
                var c = AttributedString(line); c.foregroundColor = .secondary; out += c; continue
            }
            var first = true
            var afterPipe = false
            // Keep spacing exactly: split on single spaces.
            for (wi, word) in line.components(separatedBy: " ").enumerated() {
                if wi > 0 { out += AttributedString(" ") }
                var w = AttributedString(word)
                if word.isEmpty { continue }
                if (first || afterPipe) && word.first?.isLetter == true || (first && word.hasPrefix("./")) {
                    w.foregroundColor = blue; first = false; afterPipe = false
                } else if word.hasPrefix("-") {
                    w.foregroundColor = .secondary
                } else if word.hasPrefix("\"") || word.hasPrefix("'") || word.contains("://") || word.hasPrefix("/") || word.hasPrefix("~") {
                    w.foregroundColor = green
                }
                if ["|", "&&", "||", ";"].contains(word) { afterPipe = true; first = false }
                else if first { first = false }
                out += w
            }
        }
        return out
    }
}

/// A Markdown table, the way Claude shows one: in its own box like a code block, the columns lined up and the
/// header row in bold. One wider than the reply scrolls sideways inside the box; the chat around it never moves.
struct TableBox: View {
    let table: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(Self.styled(table))
                .font(.system(.caption, design: .monospaced))
                .lineSpacing(3)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.vertical, 10).padding(.horizontal, 12)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .exactWidth()
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }

    /// The first row (the header) in bold; monospaced bold is as wide as regular, so the columns stay lined up.
    static func styled(_ table: String) -> AttributedString {
        let lines = table.components(separatedBy: "\n")
        var header = AttributedString(lines.first ?? "")
        header.inlinePresentationIntent = .stronglyEmphasized
        guard lines.count > 1 else { return header }
        return header + AttributedString("\n" + lines.dropFirst().joined(separator: "\n"))
    }
}

enum MDBlock {
    case code(String), heading(Int, String), bullet(String, String, Int), quote(String), table(String), rule, paragraph(String)

    static func parse(_ src: String) -> [MDBlock] {
        let lines = src.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
        var out: [MDBlock] = []
        var i = 0
        var para: [String] = []
        func flush() { if !para.isEmpty { out.append(.paragraph(para.joined(separator: "\n"))); para = [] } }
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let fence = String(trimmed.prefix(3))
                var buf: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) { buf.append(lines[i]); i += 1 }
                i += 1
                out.append(.code(buf.joined(separator: "\n")))
                continue
            }
            if trimmed.isEmpty { flush(); i += 1; continue }
            if let m = trimmed.firstMatch(of: #/^(#{1,6})\s+(.*)$/#) {
                flush(); out.append(.heading(m.1.count, String(m.2))); i += 1; continue
            }
            if trimmed.wholeMatch(of: #/(-{3,}|\*{3,}|_{3,})/#) != nil { flush(); out.append(.rule); i += 1; continue }
            if trimmed.hasPrefix("|") && trimmed.hasSuffix("|") {
                flush()
                var rows: [[String]] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix("|") && t.hasSuffix("|") else { break }
                    let cells = t.dropFirst().dropLast().split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                    if !cells.allSatisfy({ $0.allSatisfy { "-: ".contains($0) } }) { rows.append(cells) }
                    i += 1
                }
                let cols = rows.map(\.count).max() ?? 0
                var widths = Array(repeating: 0, count: cols)
                for r in rows { for (k, c) in r.enumerated() { widths[k] = max(widths[k], c.count) } }
                let text = rows.map { r in r.enumerated().map { k, c in c.padding(toLength: widths[k], withPad: " ", startingAt: 0) }.joined(separator: "  ") }
                    .joined(separator: "\n")
                out.append(.table(text.replacingOccurrences(of: "**", with: "")))
                continue
            }
            if trimmed.hasPrefix(">") {
                flush()
                var buf: [String] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    buf.append(String(lines[i].trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces)); i += 1
                }
                out.append(.quote(buf.joined(separator: "\n")))
                continue
            }
            if let m = line.firstMatch(of: #/^(\s*)([-*+]|\d+[.)])\s+(.*)$/#) {
                flush()
                let marker = m.2.first?.isNumber == true ? String(m.2) : "•"
                out.append(.bullet(marker, String(m.3), m.1.count / 2))
                i += 1
                continue
            }
            para.append(line)
            i += 1
        }
        flush()
        return out
    }
}

