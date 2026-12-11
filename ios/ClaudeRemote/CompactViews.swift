import SwiftUI

// Compacting: a chat squeezing its earlier conversation into a summary to make room. While it runs, the chat
// and its row say so with their own mark (arrows closing on a line, squeezing), not the thinking spinner or the
// working pulse. Afterwards a divider marks the spot, with the summary folded under it.

private let compactSymbol = "arrow.down.and.line.horizontal.and.arrow.up"

/// The compacting mark: it squeezes in and out. Drawn from the clock, like Spinner and PulseDot, so it keeps
/// going inside reused list cells.
struct CompactingGlyph: View {
    var color: Color = .working
    var size: CGFloat = 14

    var body: some View {
        TimelineView(.animation) { t in
            let p = (1 - cos(t.date.timeIntervalSinceReferenceDate * 2 * .pi / 1.4)) / 2   // 0…1…0 every 1.4 s
            Image(systemName: compactSymbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(color)
                .scaleEffect(x: 1, y: 1 - 0.34 * p)
                .opacity(1 - 0.25 * p)
                .frame(width: size + 4, height: size + 4)
        }
        .accessibilityHidden(true)
    }
}

/// Under the chat while it compacts, in place of "Claude is thinking…".
struct CompactingStatusRow: View {
    var body: some View {
        HStack(spacing: 8) {
            CompactingGlyph(size: 13)
            Text("Compacting conversation…").font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.top, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Compacting conversation")
    }
}

/// A chat row's line in the list while it compacts.
struct CompactingLabel: View {
    var body: some View {
        HStack(spacing: 5) {
            CompactingGlyph(size: 11)
            Text("Compacting conversation…")
        }
        .font(.subheadline)
        .foregroundStyle(Color.working)
        .lineLimit(1)
    }
}

/// Where the chat compacted: "Conversation compacted · 3:42 PM" between two hairlines. Tap it to read the
/// summary the chat kept (Claude chats; Codex and Forge keep none).
struct CompactDivider: View {
    let info: CompactInfo
    /// Testing: `-openCompact` opens every divider's summary, to check the layout.
    @State private var open = ProcessInfo.processInfo.arguments.contains("-openCompact")
    @Environment(\.displayScale) private var scale

    private var summary: String? { info.summary.flatMap { $0.isEmpty ? nil : $0 } }

    private var label: String {
        guard let ms = info.at, ms > 0 else { return "Conversation compacted" }
        let d = Date(timeIntervalSince1970: ms / 1000)
        let when = Calendar.current.isDateInToday(d)
            ? d.formatted(date: .omitted, time: .shortened)
            : d.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        return "Conversation compacted · \(when)"
    }

    /// "Automatically, as the conversation filled up · 367K tokens before"
    private var how: String? {
        var bits: [String] = []
        if info.trigger == "auto" { bits.append("Automatically, as the conversation filled up") }
        if info.trigger == "manual" { bits.append("With /compact") }
        if let t = info.tokens, t > 0 { bits.append(t >= 1000 ? "\(t / 1000)K tokens before" : "\(t) tokens before") }
        return bits.isEmpty ? nil : bits.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 8) {
            if summary != nil {
                Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: { line(chevron: true) }
                    .buttonStyle(.plain)
                    .accessibilityHint(open ? "Hides the summary" : "Shows the summary of the earlier conversation")
            } else {
                line(chevron: false)
            }
            if open, let summary {
                VStack(alignment: .leading, spacing: 6) {
                    if let how { Text(how).font(.caption2).foregroundStyle(.tertiary) }
                    ScrollView {
                        Text(Self.styled(summary))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 360)
                }
                .padding(12)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .padding(.vertical, 6)
    }

    private func line(chevron: Bool) -> some View {
        HStack(spacing: 10) {
            hairline
            HStack(spacing: 5) {
                Image(systemName: compactSymbol).imageScale(.small)
                Text(label)
                if chevron {
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
            }
            .lineLimit(1)
            .layoutPriority(1)
            hairline
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }

    private var hairline: some View {
        Rectangle().fill(Color(.separator)).frame(height: 1 / max(scale, 1))
    }

    /// The summary's bold, italics and code, with its own line breaks and lists kept as written.
    private static func styled(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}
