import SwiftUI

// What an assistant's conversation holds besides plain messages (Aster's calls, jobs and steps), drawn with the
// chats' own rows and type, so an assistant looks like any other chat in Omni.

/// A call with Aster, as the Mac sends it next to the call's text (providers/assistants.mjs).
struct AsterCall: Codable, Hashable {
    struct Turn: Codable, Hashable {
        /// "you" or "aster".
        var speaker: String
        var text: String

        var isYou: Bool { speaker == "you" }
    }

    var id: String?
    /// When it started and ended, in ms since 1970. No end while it's going.
    var start: Double?
    var end: Double?
    var turns: [Turn] = []
    /// Steps she took on the call, if forge-voice kept them.
    var tools: [VoiceToolUse]?

    var isGoing: Bool { end == nil }

    private enum CodingKeys: String, CodingKey { case id, start, end, turns, tools }

    /// Whatever part of a call this app can't read is left out, not the conversation.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        start = try? c.decodeIfPresent(Double.self, forKey: .start)
        end = try? c.decodeIfPresent(Double.self, forKey: .end)
        turns = (try? c.decodeIfPresent([Turn].self, forKey: .turns)) ?? []
        tools = try? c.decodeIfPresent([VoiceToolUse].self, forKey: .tools)
    }
}

extension AssistantMessage {
    private enum Keys: String, CodingKey { case role, content, at, id, kind, call, tools }

    /// A newer Mac may describe a call or a step in a way this app doesn't know: the message still shows, as text.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        role = try c.decode(String.self, forKey: .role)
        content = try c.decode(String.self, forKey: .content)
        at = try? c.decodeIfPresent(Double.self, forKey: .at)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        kind = try? c.decodeIfPresent(String.self, forKey: .kind)
        call = try? c.decodeIfPresent(AsterCall.self, forKey: .call)
        tools = try? c.decodeIfPresent([VoiceToolUse].self, forKey: .tools)
    }

    var date: Date? { at.map { Date(timeIntervalSince1970: $0 / 1000) } }
}

// MARK: - Look

/// Words and times for the conversation, as Forge's AsterConversationFormat has them.
enum AssistantFormat {
    /// A time over the messages at the start, after a quiet half hour, or on a new day.
    static func showsStamp(_ date: Date?, after previous: Date?, first: Bool, calendar: Calendar = .current) -> Bool {
        guard let date else { return false }
        if first { return true }
        guard let previous else { return false }
        return date.timeIntervalSince(previous) > 30 * 60 || !calendar.isDate(date, inSameDayAs: previous)
    }

    /// "Today 3:04 PM", "Yesterday 3:04 PM", "Monday 3:04 PM", "Dec 7 3:04 PM".
    static func stamp(_ date: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone))
        if calendar.isDate(date, inSameDayAs: now) { return "Today \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday \(time)"
        }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 99
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        style = days < 7 ? style.weekday(.wide) : style.day().month(.abbreviated)
        return "\(date.formatted(style)) \(time)"
    }

    /// "Call · 4 min", "Call · 40 sec", "Call · now".
    static func callTitle(_ call: AsterCall) -> String {
        guard let end = call.end else { return "Call · now" }
        return "Call · " + length(max(0, (end - (call.start ?? end)) / 1000))
    }

    /// "40 sec", "4 min", "1 hr 5 min".
    static func length(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds.rounded())
        if whole < 60 { return "\(max(whole, 1)) sec" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? "\(hours) hr" : "\(hours) hr \(rest) min"
    }

    /// "Searched the web, Read a web page" or "Searched the web and 3 more".
    static func toolSummary(_ tools: [VoiceToolUse]) -> String {
        var titles: [String] = []
        for tool in tools where !titles.contains(tool.title) { titles.append(tool.title) }
        if titles.count <= 2 { return titles.joined(separator: ", ") }
        return "\(titles[0]) and \(titles.count - 1) more"
    }
}

// MARK: - Rows

/// One message in an assistant's conversation, drawn with the chats' own rows: yours in a bubble, the reply as text,
/// and steps, jobs and calls as a quiet grey line that opens.
struct AssistantMessageRow: View {
    let message: AssistantMessage

    var body: some View {
        if message.role == "user" {
            MessageRow(item: Item(kind: "user", text: message.content), result: nil)
        } else if let call = message.call {
            CallRow(title: AssistantFormat.callTitle(call), id: call.id, turns: call.turns, tools: call.tools ?? [])
        } else if let call = SpelledOutCall(message) {
            CallRow(title: call.title, turns: call.turns)
        } else if let job = AssistantJob(message) {
            QuietRow(label: job.title) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(job.task).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                    ForEach(message.tools ?? []) { AssistantStepRow(tool: $0) }
                }
            }
            if !job.result.isEmpty { MarkdownView(text: job.result) }
        } else {
            if let tools = message.tools, !tools.isEmpty { StepsRow(tools: tools) }
            if !message.content.isEmpty { MarkdownView(text: message.content) }
        }
    }
}

/// A call as a Mac with an older Omni Connect writes it: "📞 **Call · 46 sec**", then "**You:** …" and "**Aster:** …" lines.
struct SpelledOutCall {
    let title: String
    let turns: [AsterCall.Turn]

    init?(_ m: AssistantMessage) {
        guard m.role != "user", m.content.hasPrefix("📞 **Call") else { return nil }
        let lines = m.content.components(separatedBy: "\n")
        title = lines[0].replacingOccurrences(of: "📞 ", with: "").replacingOccurrences(of: "**", with: "")
        var t: [AsterCall.Turn] = []
        for l in lines.dropFirst() {
            if l.hasPrefix("**You:** ") { t.append(.init(speaker: "you", text: String(l.dropFirst("**You:** ".count)))) }
            else if l.hasPrefix("**Aster:** ") { t.append(.init(speaker: "aster", text: String(l.dropFirst("**Aster:** ".count)))) }
            else if !t.isEmpty { t[t.count - 1].text += "\n" + l }
        }
        turns = t
    }
}

/// A background job as the Mac writes it: "⚙️ **Job** (done): the task", then what came of it.
struct AssistantJob {
    let title: String
    let task: String
    let result: String

    init?(_ m: AssistantMessage) {
        guard m.role != "user", m.content.hasPrefix("⚙️ **Job** (") else { return nil }
        let lines = m.content.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let head = lines[0].dropFirst("⚙️ **Job** (".count)
        guard let close = head.range(of: "): ") else { return nil }
        title = "Job · " + head[..<close.lowerBound]
        task = String(head[close.upperBound...])
        result = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }
}

/// A quiet grey line that opens, as a chat's "Ran 3 commands ›" does.
struct QuietRow<Content: View>: View {
    let label: String
    var failed = false
    @State private var open: Bool
    let content: Content

    init(label: String, failed: Bool = false, open: Bool = false, @ViewBuilder content: () -> Content) {
        self.label = label; self.failed = failed
        _open = State(initialValue: open)
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                HStack(spacing: 5) {
                    Text(label).lineLimit(1)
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
                content
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }
}

/// The steps she took for a reply: "Searched the web, Read a web page ›".
struct StepsRow: View {
    let tools: [VoiceToolUse]

    var body: some View {
        QuietRow(label: AssistantFormat.toolSummary(tools), failed: tools.contains { $0.state == .failed }) {
            VStack(alignment: .leading, spacing: 8) { ForEach(tools) { AssistantStepRow(tool: $0) } }
        }
    }
}

/// "Call · 4 min ›", which opens to what each of you said, as a chat would show it.
struct CallRow: View {
    let title: String
    var id: String? = nil
    let turns: [AsterCall.Turn]
    var tools: [VoiceToolUse] = []

    var body: some View {
        if turns.isEmpty && tools.isEmpty {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
        } else {
            QuietRow(label: title, open: Self.wanted.map { $0 == id || $0 == "all" } ?? false) {
                VStack(alignment: .leading, spacing: 10) {
                    if !tools.isEmpty { StepsRow(tools: tools) }
                    ForEach(Array(turns.enumerated()), id: \.offset) { _, turn in SpokenLine(text: turn.text, isYou: turn.isYou) }
                }
            }
        }
    }

    /// Testing: `-openCall <call id>` (or `all`) opens that call.
    private static let wanted: String? = {
        let args = ProcessInfo.processInfo.arguments
        return args.firstIndex(of: "-openCall").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }()
}

/// Something said on a call: yours in a bubble, hers as a reply, as in a chat.
struct SpokenLine: View {
    let text: String
    let isYou: Bool

    var body: some View {
        if isYou { MessageRow(item: Item(kind: "user", text: text), result: nil) } else { MarkdownView(text: text) }
    }
}

/// One step she took: a few words, maybe a line more, and how it went. Set as a chat's tool rows are.
struct AssistantStepRow: View {
    let tool: VoiceToolUse

    var body: some View {
        HStack(spacing: 8) {
            Text(tool.title).font(.caption.bold()).foregroundStyle(.primary).lineLimit(1)
            if let detail = tool.detail, !detail.isEmpty {
                Text(detail).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
            }
            if tool.source == "job" { Text("job").font(.caption2).foregroundStyle(.tertiary) }
            Spacer(minLength: 4)
            mark.font(.caption2)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibility)
    }

    @ViewBuilder private var mark: some View {
        switch tool.state {
        case .running: ProgressView().controlSize(.mini)
        case .done: Image(systemName: "checkmark").foregroundStyle(.secondary)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .needsYes: Image(systemName: "questionmark.circle.fill").foregroundStyle(Color.needsYou)
        }
    }

    private var accessibility: String {
        let how = switch tool.state {
        case .running: "running"
        case .done: "done"
        case .failed: "didn't work"
        case .needsYes: "waiting for your yes"
        }
        return [tool.source == "job" ? "Job: \(tool.title)" : tool.title, tool.detail, how].compactMap { $0 }.joined(separator: ", ")
    }
}

// MARK: - On a call

/// The call's transcript as Forge shows it: what was said, with the steps Aster and her job took between, a run of
/// them kept together.
enum CallTranscriptItem: Identifiable {
    case line(VoiceCall.Line)
    case tools([VoiceCall.Line])

    var id: UUID {
        switch self {
        case .line(let line): line.id
        case .tools(let lines): lines[0].id
        }
    }

    static func items(_ lines: [VoiceCall.Line]) -> [CallTranscriptItem] {
        var items: [CallTranscriptItem] = []
        for line in lines {
            if line.speaker == .tool, case .tools(let run)? = items.last {
                items[items.count - 1] = .tools(run + [line])
            } else if line.speaker == .tool {
                items.append(.tools([line]))
            } else {
                items.append(.line(line))
            }
        }
        return items
    }
}

/// A run of steps, lighter than what was said: the last few, and the rest behind "N earlier steps".
struct AsterToolGroup: View {
    let lines: [VoiceCall.Line]
    @State private var expanded = false

    static let shown = 3

    var body: some View {
        let hidden = expanded ? 0 : max(0, lines.count - Self.shown)
        VStack(alignment: .leading, spacing: 5) {
            if hidden > 0 {
                Button {
                    withAnimation(.snappy) { expanded = true }
                } label: {
                    Text("\(hidden) earlier step\(hidden == 1 ? "" : "s")")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            ForEach(lines.suffix(lines.count - hidden)) { line in
                if let tool = line.tool { AssistantStepRow(tool: tool) }
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
