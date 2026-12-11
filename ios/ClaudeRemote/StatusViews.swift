import SwiftUI

extension Color {
    static let working = Color.blue
    static let needsYou = Color.orange
    static let active = Color.green
    static let unread = Color.blue
    static let finished = Color.red
}

/// A dot that softly pulses, drawn from the clock so it keeps going inside reused list cells.
struct PulseDot: View {
    let color: Color
    var size: CGFloat = 10

    var body: some View {
        TimelineView(.animation) { t in
            let p = (sin(t.date.timeIntervalSinceReferenceDate * 4) + 1) / 2   // 0…1
            ZStack {
                Circle().fill(color.opacity(0.28)).frame(width: size * (1.5 + 0.5 * p), height: size * (1.5 + 0.5 * p))
                Circle().fill(color).frame(width: size, height: size)
            }
        }
    }
}

/// A spinning arc. Drawn from the clock, so it keeps turning inside reused list cells
/// (a repeatForever animation or ProgressView can stall there).
struct Spinner: View {
    var color: Color = .working
    var size: CGFloat = 14

    var body: some View {
        TimelineView(.animation) { t in
            let turn = t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9
            Circle()
                .trim(from: 0.08, to: 0.78)
                .stroke(color, style: StrokeStyle(lineWidth: max(1.6, size * 0.15), lineCap: .round))
                .rotationEffect(.degrees(turn * 360))
                .frame(width: size, height: size)
        }
        .accessibilityLabel("Working")
    }
}

/// The dot at the start of a chat row: orange needs you, pulsing blue running, green active (open), none otherwise.
struct ChatStateIcon: View {
    let state: ChatState

    var body: some View {
        Group {
            switch state {
            case .needsYou:
                PulseDot(color: .needsYou).accessibilityLabel("Needs you")
            case .working:
                PulseDot(color: .working).accessibilityLabel("Running")
            case .active:
                Circle().fill(Color.active).frame(width: 9, height: 9).accessibilityLabel("Active")
            case .idle:
                Color.clear
            }
        }
        .frame(width: 18, height: 18)
    }
}

/// The status mark on the corner of a chat's app icon: pulsing orange needs you, pulsing blue running, green active.
struct StatusBadge: View {
    let state: ChatState

    var body: some View {
        switch state {
        case .needsYou:
            ring(PulseDot(color: .needsYou, size: 9)).accessibilityLabel("Needs you")
        case .working:
            ring(PulseDot(color: .working, size: 9)).accessibilityLabel("Running")
        case .active:
            ring(Circle().fill(Color.active).frame(width: 10, height: 10)).accessibilityLabel("Active")
        case .idle:
            EmptyView()
        }
    }

    private func ring(_ v: some View) -> some View {
        v.frame(width: 14, height: 14)
            .background(Circle().fill(Color(.systemBackground)).frame(width: 14, height: 14))
    }
}

/// "3m", "2h", "1d": how long something has been going on.
func shortDuration(since ms: Double?) -> String? {
    guard let ms, ms > 0 else { return nil }
    let s = max(0, Date().timeIntervalSince1970 - ms / 1000)
    if s < 60 { return nil }
    if s < 3600 { return "\(Int(s / 60))m" }
    if s < 86400 { return "\(Int(s / 3600))h" }
    return "\(Int(s / 86400))d"
}

/// Where a running or waiting chat is being driven from, as a short phrase.
func whereText(_ owner: String?) -> String {
    switch owner {
    case "remote": "from this phone"
    case "desktop": "in the Mac app"
    case "cli": "in a terminal"
    case "codex-app": "in the Codex app"
    case "forge-app": "in Forge"
    case "shared": "on the Mac"
    default: "on the Mac"
    }
}

/// A tool's name as what the chat is doing, in plain words.
func activityText(_ name: String?) -> String {
    let n = (name ?? "").lowercased()
    func has(_ words: String...) -> Bool { words.contains { n.contains($0) } }
    if has("bash", "shell", "exec", "command", "terminal") { return "Running a command" }
    if has("edit", "write", "patch", "notebook") { return "Editing files" }
    if has("grep", "glob", "search", "find", "list", "ls") { return "Searching" }
    if has("read", "view", "cat") { return "Reading files" }
    if has("web", "fetch", "browser", "navigate") { return "Looking on the web" }
    if has("agent", "task", "workflow") { return "Working with helpers" }
    if has("todo", "plan") { return "Planning" }
    if has("screenshot", "computer", "click", "simulator") { return "Using the computer" }
    return "Working"
}

/// "Ran 3 commands, read 2 files": a short summary of a run of tool steps, as Claude shows it.
func toolGroupLabel(_ names: [String?]) -> String {
    var counts: [(String, String, Int)] = []   // (key, noun, count) in first-seen order
    func add(_ key: String, _ noun: String) {
        if let i = counts.firstIndex(where: { $0.0 == key }) { counts[i].2 += 1 } else { counts.append((key, noun, 1)) }
    }
    for raw in names {
        let n = (raw ?? "").lowercased()
        func has(_ w: String...) -> Bool { w.contains { n.contains($0) } }
        if has("bash", "shell", "exec", "command", "terminal") { add("ran", "command") }
        else if has("edit", "write", "patch", "notebook") { add("edited", "file") }
        else if has("read", "view", "cat") { add("read", "file") }
        else if has("grep", "glob", "search", "find", "list", "ls") && !has("web") { add("searched", "search") }
        else if has("web", "fetch", "browser", "navigate") { add("web", "page") }
        else if has("agent", "task") { add("agent", "helper") }
        else { add("used", "tool") }
    }
    func phrase(_ c: (String, String, Int)) -> String {
        let plural = c.2 == 1 ? c.1 : c.1 + "s"
        switch c.0 {
        case "ran": return "ran \(c.2) \(plural)"
        case "edited": return "edited \(c.2) \(plural)"
        case "read": return "read \(c.2) \(plural)"
        case "searched": return c.2 == 1 ? "searched" : "searched \(c.2) times"
        case "web": return "looked at \(c.2) web \(plural)"
        case "agent": return "used \(c.2) \(plural)"
        default: return "used \(c.2) \(plural)"
        }
    }
    let text = counts.prefix(3).map(phrase).joined(separator: ", ")
    return text.prefix(1).uppercased() + text.dropFirst()
}


/// How a permission mode looks under the message box: a shield whose color says how freely the chat acts, as in
/// the Codex app. Orange asks first, red asks nothing. Codex and Forge use other ids ("auto" there asks first).
func modeLook(_ id: String, app: String) -> (icon: String, color: Color) {
    if !isClaudeApp(app) {
        switch id {
        case "auto": return ("exclamationmark.shield", .orange)
        case "read-only": return ("lock.shield", .blue)
        case "full-access": return ("shield.slash", .red)
        default: return ("shield", .secondary)   // the app's own config decides
        }
    }
    switch id {
    case "acceptEdits": return ("checkmark.shield", .primary)
    case "plan": return ("list.bullet.clipboard", .blue)
    case "auto": return ("bolt.shield", .green)
    case "bypassPermissions", "dontAsk": return ("shield.slash", .red)
    default: return ("exclamationmark.shield", .orange)
    }
}
