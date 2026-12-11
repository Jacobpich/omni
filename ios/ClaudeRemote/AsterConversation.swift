import SwiftUI

// Aster's conversation as Forge's own apps show it (ForgeUI's AsterConversationView and CallToolRows): your texts
// and hers as bubbles, the time over them after a quiet half hour or on a new day, each call as a "Call · 4 min"
// card that opens to what you each said, and the steps she took in a few words each. Forge draws it in its own
// dark greys; here the same shapes take the system's light and dark colors.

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

/// Forge's sizes for her conversation as text styles, so Dynamic Type still works: on iPhone the styles nearest
/// Forge's iPhone points; on a Mac, where Catalyst sets every style smaller, the ones nearest Forge's Mac points.
enum AsterType {
    #if targetEnvironment(macCatalyst)
    static let body = Font.TextStyle.body
    static let line = Font.TextStyle.body
    static let small = Font.TextStyle.callout
    static let smaller = Font.TextStyle.subheadline
    static let tiny = Font.TextStyle.footnote
    #else
    /// 16 pt: the texts.
    static let body = Font.TextStyle.callout
    /// 15 pt: a call's title and what was said on it.
    static let line = Font.TextStyle.subheadline
    /// 13 pt: a call card's first line, a step's name.
    static let small = Font.TextStyle.footnote
    /// 12 pt: times, who's speaking, a step's detail.
    static let smaller = Font.TextStyle.caption
    /// 11 pt: the "job" tag.
    static let tiny = Font.TextStyle.caption2
    #endif
}

/// Forge's greys, as the system's light and dark colors.
enum AsterColor {
    /// Her bubbles and the call cards (Forge's surface).
    static let card = Color(.secondarySystemBackground)
    /// Your bubbles, the call icon's circle and the cards' edges (Forge's surface3, surface2 and line).
    static let fill = Color(.systemGray5)
    /// Times, who's speaking, and the steps' marks (Forge's faint).
    static let faint = Color(.tertiaryLabel)
}

/// Words and times for the conversation, as Forge's AsterConversationFormat has them.
enum AsterFormat {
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

    /// The first thing you said on the call (or she did, if you didn't), for its card while it's shut.
    static func callGist(_ call: AsterCall) -> String {
        guard let said = call.turns.first(where: \.isYou) ?? call.turns.first else { return "" }
        return (said.isYou ? "You: " : "Aster: ") + said.text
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

/// One of Aster's messages, as Forge shows it.
struct AsterMessageRow: View {
    let message: AssistantMessage
    /// What she's doing while she writes it, before its first words.
    var step: String?

    var body: some View {
        if message.role == "user" {
            AsterOwnerBubble(text: message.content)
        } else if let call = message.call {
            AsterCallCard(call: call, date: message.date)
        } else if message.content.isEmpty {
            AsterTyping(step: step)
        } else {
            AsterBubble(text: message.content, tools: message.tools ?? [])
        }
    }
}

/// The time over the messages after a quiet while: "Today 11:54 AM".
struct AsterStamp: View {
    let date: Date

    var body: some View {
        Text(AsterFormat.stamp(date))
            .font(.system(AsterType.smaller, weight: .medium))
            .foregroundStyle(AsterColor.faint)
            .frame(maxWidth: .infinity)
            .padding(.top, 16)
            .padding(.bottom, 6)
    }
}

/// A text from you, on the right.
struct AsterOwnerBubble: View {
    let text: String

    var body: some View {
        HStack {
            Spacer(minLength: 64)
            Text(text)
                .font(.system(AsterType.body))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(AsterColor.fill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// Her text, on the left, with the steps she took for it above.
struct AsterBubble: View {
    let text: String
    var tools: [VoiceToolUse] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !tools.isEmpty { AsterToolsLine(tools: tools) }
            HStack {
                MarkdownView(text: text)
                    .environment(\.chatTypography, .forge)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(AsterColor.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(AsterColor.fill))
                Spacer(minLength: 48)
            }
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Call · 4 min" and the first thing said; opens to what each of you said.
struct AsterCallCard: View {
    let call: AsterCall
    /// When it started, for VoiceOver (the time over it shows it on screen).
    var date: Date?
    @State private var open: Bool

    init(call: AsterCall, date: Date? = nil) {
        self.call = call
        self.date = date
        // Testing: `-openCall <call id>` opens that call's card.
        let args = ProcessInfo.processInfo.arguments
        let wanted = args.firstIndex(of: "-openCall").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        _open = State(initialValue: wanted != nil && wanted == call.id)
    }

    var body: some View {
        let title = AsterFormat.callTitle(call)
        let tools = call.tools ?? []
        let opens = !call.turns.isEmpty || !tools.isEmpty
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy) { open.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: call.isGoing ? "phone.fill" : "phone")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(call.isGoing ? Color.green : Color.secondary)
                        .frame(width: 28, height: 28)
                        .background(AsterColor.fill, in: Circle())
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.system(AsterType.line, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text(call.turns.isEmpty ? "Nothing was said" : AsterFormat.callGist(call))
                            .font(.system(AsterType.small))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if opens {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AsterColor.faint)
                            .rotationEffect(.degrees(open ? 180 : 0))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!opens)
            .accessibilityLabel([title, date.map { AsterFormat.stamp($0) }].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint(!opens ? "" : open ? "Hide what was said" : "Show what was said")
            if open {
                Rectangle().fill(AsterColor.fill).frame(height: 1)
                VStack(alignment: .leading, spacing: 8) {
                    if !tools.isEmpty { AsterToolsLine(tools: tools) }
                    ForEach(Array(call.turns.enumerated()), id: \.offset) { _, turn in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(turn.isYou ? "You" : "Aster")
                                .font(.system(AsterType.smaller, weight: .semibold))
                                .foregroundStyle(AsterColor.faint)
                            Text(turn.text)
                                .font(.system(AsterType.line))
                                .foregroundStyle(turn.isYou ? Color.secondary : Color.primary)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(AsterColor.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(AsterColor.fill))
        .frame(maxWidth: 520, alignment: .leading)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Searched the web, Read a web page", which opens to the steps themselves.
struct AsterToolsLine: View {
    let tools: [VoiceToolUse]
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if open {
                ForEach(tools) { AsterToolRow(tool: $0) }
            }
            Button {
                withAnimation(.snappy) { open.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Text(open ? "Hide steps" : AsterFormat.toolSummary(tools))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(open ? 180 : 0))
                }
                .font(.system(AsterType.smaller, weight: .medium))
                .foregroundStyle(AsterColor.faint)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 4)
    }
}

/// One step she took: a mark for how it went, a few words, and maybe a line more.
struct AsterToolRow: View {
    let tool: VoiceToolUse

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            // As tall as the name's line, so the mark sits beside it.
            mark
                .frame(width: 14, height: 18)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(tool.title)
                        .font(.system(AsterType.small, weight: .medium))
                        .foregroundStyle(tool.state == .failed ? Color.secondary : Color.primary.opacity(0.85))
                    if tool.source == "job" {
                        Text("job")
                            .font(.system(AsterType.tiny, weight: .medium))
                            .foregroundStyle(AsterColor.faint)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(AsterColor.fill, in: Capsule())
                    }
                }
                .lineLimit(1)
                if let detail = tool.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(AsterType.smaller))
                        .foregroundStyle(AsterColor.faint)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibility)
    }

    @ViewBuilder private var mark: some View {
        switch tool.state {
        case .running:
            ProgressView().controlSize(.mini)
        case .done:
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(AsterColor.faint)
        case .failed:
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.orange)
        case .needsYes:
            Image(systemName: "questionmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.orange)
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

/// While she writes: the step she's on, and three dots that rise in turn.
struct AsterTyping: View {
    var step: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let step {
                AsterToolRow(tool: VoiceToolUse(id: "step", source: "aster", title: step, state: .running))
                    .padding(.leading, 4)
            }
            TypingDots()
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Three dots that rise in turn, in a bubble like hers.
struct TypingDots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 4) {
                ForEach(0 ..< 3) { index in
                    let phase = (time * 2.2 - Double(index) * 0.22).truncatingRemainder(dividingBy: 1)
                    Circle()
                        .fill(Color.secondary)
                        .frame(width: 7, height: 7)
                        .opacity(0.45 + 0.55 * max(0, sin(phase * .pi)))
                        .offset(y: -2.5 * max(0, sin(phase * .pi)))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(AsterColor.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(AsterColor.fill))
        }
        .accessibilityLabel("Aster is writing")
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
                        .font(.system(AsterType.smaller, weight: .medium))
                        .foregroundStyle(AsterColor.faint)
                }
                .buttonStyle(.plain)
            }
            ForEach(lines.suffix(lines.count - hidden)) { line in
                if let tool = line.tool { AsterToolRow(tool: tool) }
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
