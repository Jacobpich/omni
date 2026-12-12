import Foundation

/// The server numbers raw items, including results. Both chat screens display a projection
/// of those items. Local outgoing messages have no server position until acknowledged.
struct ChatTranscript {
    struct Row: Identifiable {
        let item: Item       // a message, or the first step of a folded group
        var group: ToolGroup?
        var id: UUID { item.id }
    }

    private var items: [Item] = []
    private var showTools = false
    private(set) var offset = 0
    private(set) var rows: [Row] = []
    private(set) var toolResults: [String: Item] = [:]
    private(set) var echoes: [Item] = []

    var count: Int { items.count }
    var endsWithReply: Bool { echoes.isEmpty && items.last?.kind == "assistant" }

    var activity: String? {
        guard let last = rows.last else { return nil }
        let step = last.group?.steps.last ?? last.item
        guard step.kind == "tool", let id = step.toolId, toolResults[id] == nil else { return nil }
        return activityText(step.name)
    }

    mutating func load(_ history: [Item], offset: Int, showTools: Bool) {
        items = history
        self.offset = offset
        echoes.removeAll()
        rebuild(showTools: showTools)
    }

    mutating func rebuild(showTools: Bool) {
        self.showTools = showTools
        rows.removeAll(keepingCapacity: true)
        rows.reserveCapacity(items.count)
        toolResults.removeAll(keepingCapacity: true)
        appendRows(from: 0)
    }

    /// An event replaces the entire suffix at 'from'. A gap or edit before the loaded
    /// window needs a fresh snapshot. Never use a pending message to fill a gap.
    mutating func apply(_ event: TranscriptEvent) -> Bool {
        guard event.from >= offset else { return false }
        let start = event.from - offset
        guard start <= items.count else { return false }
        if !echoes.isEmpty {
            echoes.removeAll { echo in event.items.contains { Self.isCopy($0, of: echo) } }
        }

        // Ordinary messages project one-to-one. Rewriting a tool can split a group
        // or uncover an older result with the same id, so rebuild those indexes.
        let removed = items.count - start
        let replacesTools = items[start...].contains { $0.kind == "tool" || $0.kind == "tool_result" }
        items.replaceSubrange(start..., with: event.items)
        if replacesTools {
            rebuild(showTools: showTools)
        } else {
            if removed > 0 { rows.removeLast(removed) }
            appendRows(from: start)
        }
        return true
    }

    private mutating func appendRows(from start: Int) {
        // Finish each changed caption once per batch. Partial text changes can redraw
        // the same rows many times without having to format any of them again.
        var changedGroup: Int?
        for item in items[start...] {
            switch item.kind {
            case "tool_result":
                if let id = item.toolUseId { toolResults[id] = item }
            case "tool" where !showTools:
                if rows.last?.group == nil { rows.append(Row(item: item, group: ToolGroup())) }
                let index = rows.count - 1
                rows[index].group?.append(item)
                changedGroup = index
            default:
                if let changedGroup { rows[changedGroup].group?.updateLabel() }
                changedGroup = nil
                rows.append(Row(item: item))
            }
        }
        if let changedGroup { rows[changedGroup].group?.updateLabel() }
    }

    mutating func addEcho(_ item: Item) {
        echoes.append(item)
    }

    mutating func dropEcho(_ id: UUID) {
        echoes.removeAll { $0.id == id }
    }

    mutating func sent(_ id: UUID) {
        if let i = echoes.firstIndex(where: { $0.id == id }) { echoes[i].pending = false }
    }

    // The recorded copy may include a video path after the text, or pictures alone.
    private static func isCopy(_ real: Item, of echo: Item) -> Bool {
        guard real.kind == "user" else { return false }
        let mine = (echo.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if mine.isEmpty { return (real.images ?? 0) > 0 }
        return (real.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(mine)
    }
}

/// Group steps in display order without encoding their IDs in a message's summary.
/// Only the first three distinct categories contribute to the caption.
struct ToolGroup {
    private(set) var steps: [Item] = []
    private var counts: [(kind: Category, count: Int)] = []

    mutating func append(_ step: Item) {
        steps.append(step)
        let kind = Category(step.name)
        if let i = counts.firstIndex(where: { $0.kind == kind }) {
            counts[i].count += 1
        } else if counts.count < 3 {
            counts.append((kind, 1))
        }
    }

    private(set) var label = ""

    mutating func updateLabel() {
        let text = counts.map { $0.kind.phrase($0.count) }.joined(separator: ", ")
        label = text.prefix(1).uppercased() + text.dropFirst()
    }

    private enum Category {
        case command, edit, read, search, web, agent, other

        init(_ name: String?) {
            let n = (name ?? "").lowercased()
            func has(_ words: String...) -> Bool { words.contains { n.contains($0) } }
            if has("bash", "shell", "exec", "command", "terminal") { self = .command }
            else if has("edit", "write", "patch", "notebook") { self = .edit }
            else if has("read", "view", "cat") { self = .read }
            else if has("grep", "glob", "search", "find", "list", "ls") && !has("web") { self = .search }
            else if has("web", "fetch", "browser", "navigate") { self = .web }
            else if has("agent", "task") { self = .agent }
            else { self = .other }
        }

        func phrase(_ count: Int) -> String {
            let plural = count == 1 ? "" : "s"
            switch self {
            case .command: return "ran \(count) command\(plural)"
            case .edit: return "edited \(count) file\(plural)"
            case .read: return "read \(count) file\(plural)"
            case .search: return count == 1 ? "searched" : "searched \(count) times"
            case .web: return "looked at \(count) web page\(plural)"
            case .agent: return "used \(count) helper\(plural)"
            case .other: return "used \(count) tool\(plural)"
            }
        }
    }
}
