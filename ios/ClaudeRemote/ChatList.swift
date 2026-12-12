import Foundation

/// One snapshot for the chat list and app badges on both iPhone and Mac.
/// Indices in this snapshot always refer to the same array of sessions.
struct ChatList {
    struct Badge {
        var needs = 0
        var working = 0
    }

    struct Group: Identifiable {
        let title: String
        let count: Int   // top-level chats only
        let rows: [Row]
        var id: String { title }
    }

    struct Row: Identifiable {
        let s: ChatSummary
        let depth: Int
        var fold: Fold?
        var parentTitle: String?
        var showFolder = true
        var divider = true
        var foldBelow = false
        var id: String { fold == nil ? s.id : "fold:" + s.id }
    }

    struct Fold {
        let count: Int
        let unread: Int
        let open: Bool
    }

    static let needsTitle = "Needs you"
    static let workingTitle = "Running"
    private enum Priority { case needs, working, normal }

    private let sessions: [ChatSummary]
    private var byID: [String: Int] = [:]
    private var priority: [Priority] = []
    private(set) var badges: [String: Badge] = [:]
    let waiting: [Approval]

    init(sessions: [ChatSummary], approvals: [String: Approval]) {
        self.sessions = sessions
        let pending = Set(approvals.values.map(\.sessionId))
        byID.reserveCapacity(sessions.count)
        priority.reserveCapacity(sessions.count)
        for (index, chat) in sessions.enumerated() {
            byID[chat.id] = byID[chat.id] ?? index
            // Badges cover all unarchived chats, regardless of the current search or filter.
            if chat.archived == true {
                priority.append(.normal)
            } else if chat.isWaiting || pending.contains(chat.id) {
                priority.append(.needs)
                badges["all", default: Badge()].needs += 1
                badges[chat.app, default: Badge()].needs += 1
            } else if chat.isWorking {
                priority.append(.working)
                badges["all", default: Badge()].working += 1
                badges[chat.app, default: Badge()].working += 1
            } else {
                priority.append(.normal)
            }
        }
        // A prompt can arrive before its chat appears in the next session refresh.
        let known = byID
        waiting = approvals.values.filter { known[$0.sessionId] == nil }
    }

    func groups(filter: String, provider: String, search: String, expanded: Set<String>,
                selected: String?, isUnread: (ChatSummary) -> Bool) -> [Group] {
        let query = search.lowercased()
        let archived = filter == "archived"
        let visible = sessions.indices.filter { i in
            let chat = sessions[i]
            guard (chat.archived == true) == archived, provider == "all" || provider == chat.app else { return false }
            if filter == "active" && priority[i] == .normal { return false }
            if query.isEmpty { return true }
            return "\(chat.displayTitle) \(chat.cwd ?? "") \(chat.model ?? "")".lowercased().contains(query)
        }
        guard !visible.isEmpty else { return [] }

        var tree = ChatTree(size: sessions.count)
        for i in visible {
            tree.include(i, parent: parent(of: i), activity: sessions[i].lastActivity ?? 0)
        }
        tree.rollUp(visible, promoted: { priority[$0] != .normal }, unread: { isUnread(sessions[$0]) })

        var needs: [Int] = [], working: [Int] = [], roots: [Int] = []
        for i in visible {
            switch priority[i] {
            case .needs: needs.append(i)
            case .working: working.append(i)
            case .normal:
                if tree.nodes[i].parent == nil { roots.append(i) }
            }
        }

        // Keep the selected chat visible in the Mac sidebar, even inside a collapsed family.
        var open = expanded
        var current = selected.flatMap { byID[$0] }
        while let i = current, let parent = tree.nodes[i].parent {
            open.insert(sessions[parent].id)
            current = parent
        }

        var groups: [Group] = []
        func append(_ title: String, _ top: [Int]) {
            guard !top.isEmpty else { return }
            let rows = rows(top, tree: tree, expanded: open, searching: !query.isEmpty)
            groups.append(Group(title: title, count: top.count, rows: rows))
        }
        append(Self.needsTitle, needs)
        append(Self.workingTitle, working)
        append(archived ? "Archived" : "Chats", roots)
        return groups
    }

    private func parent(of i: Int) -> Int? {
        guard let id = sessions[i].parentId, id != sessions[i].id else { return nil }
        return byID[id]
    }

    private func rows(_ top: [Int], tree: ChatTree, expanded: Set<String>, searching: Bool) -> [Row] {
        var result: [Row] = []
        var stack: [(Int, Int)] = []
        func push(_ indices: [Int], depth: Int) {
            // A stack reverses order, so push oldest first. Preserve input order for ties.
            let sorted = indices.sorted { tree.nodes[$0].latest > tree.nodes[$1].latest }
            for i in sorted.reversed() { stack.append((i, depth)) }
        }

        push(top, depth: 0)
        while let (i, depth) = stack.popLast() {
            let chat = sessions[i]
            let node = tree.nodes[i]
            var row = Row(s: chat, depth: depth)
            if let parent = node.parent {
                row.showFolder = chat.folderName != sessions[parent].folderName
            } else if let from = parent(of: i) {
                row.parentTitle = sessions[from].displayTitle
            }
            row.foldBelow = !node.children.isEmpty
            row.divider = !row.foldBelow
            result.append(row)
            guard row.foldBelow else { continue }

            let open = searching || expanded.contains(chat.id)
            let fold = Fold(count: node.children.count, unread: node.unread, open: open)
            result.append(Row(s: chat, depth: depth, fold: fold))
            if open { push(node.children, depth: depth + 1) }
        }
        if !result.isEmpty { result[result.count - 1].divider = false }
        return result
    }
}

/// A chat has at most one parent. Walk each parent chain once, then visit it in reverse
/// to count descendants without recursive calls or a separate traversal for each fold.
private struct ChatTree {
    struct Node {
        var parent: Int?
        var children: [Int] = []
        var latest: Double = 0
        var unread = 0
        var visible = false
        var visited = false
    }

    var nodes: [Node]

    init(size: Int) {
        nodes = Array(repeating: Node(), count: size)
    }

    mutating func include(_ i: Int, parent: Int?, activity: Double) {
        nodes[i] = Node(parent: parent, latest: activity, visible: true)
    }

    mutating func rollUp(_ visible: [Int], promoted: (Int) -> Bool, unread: (Int) -> Bool) {
        var parentsFirst: [Int] = []
        var path: [Int] = []
        for start in visible where !nodes[start].visited {
            var current: Int? = start
            while let i = current, nodes[i].visible, !nodes[i].visited {
                nodes[i].visited = true
                path.append(i)
                current = nodes[i].parent
            }
            // A missing or filtered parent makes its child a root. Break malformed cycles
            // at the first repeated chat so no family disappears or renders twice.
            if let i = current, let cycleStart = path.firstIndex(of: i) {
                nodes[i].parent = nil
                parentsFirst.append(path.remove(at: cycleStart))
            }
            parentsFirst.append(contentsOf: path.reversed())
            path.removeAll(keepingCapacity: true)
        }
        for i in parentsFirst.reversed() {
            guard let parent = nodes[i].parent, nodes[parent].visible else {
                nodes[i].parent = nil
                continue
            }
            nodes[parent].latest = max(nodes[parent].latest, nodes[i].latest)
            // A running or waiting chat still moves the family up, but has its own fold.
            if promoted(i) {
                nodes[i].parent = nil
            } else {
                nodes[parent].unread += nodes[i].unread + (unread(i) ? 1 : 0)
            }
        }
        for i in visible {
            if let parent = nodes[i].parent { nodes[parent].children.append(i) }
        }
    }
}
