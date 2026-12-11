import SwiftUI

/// Lightweight Markdown: code blocks, headings, lists, quotes, tables (as monospaced), inline styles.
struct MarkdownView: View {
    let text: String
    private var blocks: [MDBlock] { MDBlock.parse(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in
                switch b {
                case .code:
                    // Commands and code in a reply aren't shown at all, like tool steps.
                    EmptyView()
                case .heading(let level, let t):
                    Text(inline(t)).font(level <= 1 ? .title3.bold() : level == 2 ? .headline : .subheadline.bold())
                        .padding(.top, 4)
                case .bullet(let marker, let t, let indent):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(marker).foregroundStyle(.secondary).monospacedDigit()
                        Text(inline(t))
                    }
                    .padding(.leading, CGFloat(indent) * 14)
                case .quote(let t):
                    Text(inline(t)).foregroundStyle(.secondary)
                        .padding(.leading, 10)
                        .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 3) }
                case .table(let t):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(t).font(.system(.caption, design: .monospaced))
                    }
                case .rule:
                    Divider()
                case .paragraph(let t):
                    Text(inline(t))
                }
            }
        }
        .textSelection(.enabled)
    }

    private func inline(_ s: String) -> AttributedString {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                           failurePolicy: .returnPartiallyParsedIfPossible)
        var a = (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
        for run in a.runs where run.inlinePresentationIntent?.contains(.code) == true {
            a[run.range].font = .system(.callout, design: .monospaced)
            a[run.range].backgroundColor = Color(.secondarySystemBackground)
        }
        return a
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

