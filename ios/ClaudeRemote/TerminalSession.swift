import Foundation
import UIKit

/// A terminal on the Mac, as the server lists it.
struct TerminalInfo: Codable, Identifiable, Hashable {
    let id: String
    var cwd: String?
    var command: String?
    var cols: Int?
    var rows: Int?
    var lastUsed: Double?
    var attached: Int?

    /// "~/Projects/omni" for "/Users/me/Projects/omni".
    var shortFolder: String { TerminalInfo.short(cwd) }
    var title: String { command?.isEmpty == false ? command! : "Terminal" }

    static func short(_ path: String?) -> String {
        guard let path, !path.isEmpty else { return "" }
        return path.replacingOccurrences(of: #"^/Users/[^/]+"#, with: "~", options: .regularExpression)
    }
}

struct TerminalList: Codable {
    var allowed: Bool
    var terminals: [TerminalInfo]
    var home: String?
    var folder: String?
}

struct TerminalCreated: Codable { var terminal: TerminalInfo }

/// One connection to a terminal on the Mac: its output goes to the screen, keys and size go back.
/// The shell keeps running on the Mac when this goes away; connecting again replays its scrollback.
@Observable
@MainActor
final class TerminalSession {
    enum Phase: Equatable {
        case connecting
        case live
        case reconnecting
        /// The shell is gone: it exited, was closed (here or elsewhere), or the Mac turned Terminal off.
        case ended(String)
    }

    let id: String
    private(set) var phase: Phase = .connecting
    /// The program in front ("zsh", "vim") and the folder it's in, as the Mac sees them.
    private(set) var command: String?
    private(set) var folder: String?

    /// Called with the Mac's output (the scrollback first, after `onReset`).
    @ObservationIgnored var onOutput: ((Data) -> Void)?
    /// The Mac is about to replay the whole screen: start from a clean terminal.
    @ObservationIgnored var onReset: (() -> Void)?

    @ObservationIgnored private let api: API
    @ObservationIgnored private var task: URLSessionWebSocketTask?
    @ObservationIgnored private var receiving: Task<Void, Never>?
    @ObservationIgnored private var retry: Task<Void, Never>?
    /// The screen's size once it's laid out. Until then the Mac keeps the size the terminal was opened with.
    @ObservationIgnored private var size: (cols: Int, rows: Int)?
    @ObservationIgnored private var wanted = false
    @ObservationIgnored private var delay: Double = 1
    private static var ranDebugCommand = false

    init(id: String, api: API, info: TerminalInfo? = nil) {
        self.id = id
        self.api = api
        command = info?.command
        folder = info?.cwd
    }

    var isEnded: Bool { if case .ended = phase { return true } else { return false } }

    /// Attaches (again) to the terminal on the Mac. Does nothing once it has ended.
    func connect() {
        wanted = true
        guard task == nil, !isEnded else { return }
        retry?.cancel(); retry = nil
        guard var parts = URLComponents(url: api.base, resolvingAgainstBaseURL: true) else { return }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        parts.path = "/api/terminals/\(id)/socket"
        if let size { parts.queryItems = [URLQueryItem(name: "cols", value: String(size.cols)), URLQueryItem(name: "rows", value: String(size.rows))] }
        guard let url = parts.url else { return }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(api.token, forHTTPHeaderField: "x-token")
        let t = URLSession.shared.webSocketTask(with: req)
        t.maximumMessageSize = 8 << 20
        task = t
        if phase != .reconnecting { phase = .connecting }
        t.resume()
        receiving = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let m = try await t.receive()
                    self?.handle(m, from: t)
                } catch {
                    self?.dropped(t, error)
                    return
                }
            }
        }
    }

    /// Lets go of the connection (leaving the screen, or the app going to the background). The shell keeps running.
    func disconnect() {
        wanted = false
        retry?.cancel(); retry = nil
        receiving?.cancel(); receiving = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        if phase == .live { phase = .reconnecting }
    }

    func send(_ data: Data) {
        guard let task, phase == .live, !data.isEmpty else { return }
        task.send(.data(data)) { _ in }
    }

    func resize(cols: Int, rows: Int) {
        guard cols > 1, rows > 0 else { return }
        if let size, size == (cols, rows) { return }
        size = (cols, rows)
        sendSize()
    }

    /// Also sent on every hello: a size that changed while the connection was still opening never reached the Mac.
    private func sendSize() {
        guard let task, let size, phase == .live else { return }
        let msg = #"{"type":"resize","cols":\#(size.cols),"rows":\#(size.rows)}"#
        task.send(.string(msg)) { _ in }
    }

    /// Closes the terminal on the Mac: its shell and everything running in it.
    func close() async {
        disconnect()
        phase = .ended("Closed")
        let _: OK? = try? await api.post("/api/terminals/\(id)/close")
    }

    private struct OK: Decodable { var ok: Bool? }
    private struct Control: Decodable {
        var type: String
        var command: String?
        var cwd: String?
        var reason: String?
        var code: Int?
        var signal: String?
    }

    private func handle(_ m: URLSessionWebSocketTask.Message, from t: URLSessionWebSocketTask) {
        guard t === task else { return }
        switch m {
        case .data(let d):
            onOutput?(d)
        case .string(let s):
            guard let c = try? JSONDecoder().decode(Control.self, from: Data(s.utf8)) else { return }
            switch c.type {
            case "hello":
                phase = .live
                delay = 1
                sendSize()
                if let v = c.command { command = v }
                if let v = c.cwd { folder = v }
                onReset?()
                // Testing: `-terminalRun <command>` types a command into the first terminal opened.
                let a = ProcessInfo.processInfo.arguments
                if !Self.ranDebugCommand, let i = a.firstIndex(of: "-terminalRun"), i + 1 < a.count {
                    Self.ranDebugCommand = true
                    let line = Data((a[i + 1] + "\r").utf8)
                    Task { try? await Task.sleep(for: .milliseconds(700)); self.send(line) }
                }
            case "status":
                if let v = c.command { command = v }
                if let v = c.cwd { folder = v }
            case "exit":
                phase = .ended("Process completed")
            case "closed":
                let why: String = switch c.reason {
                case "idle": "Closed after 30 minutes with nobody attached"
                case "turned off": "Terminal was turned off on the Mac"
                case "restart": "Omni on the Mac restarted"
                default: "Closed"
                }
                phase = .ended(why)
            default: break
            }
        @unknown default: break
        }
    }

    private func dropped(_ t: URLSessionWebSocketTask, _ error: Error) {
        guard t === task else { return }
        task = nil
        receiving = nil
        guard !isEnded else { return }
        let http = t.response as? HTTPURLResponse
        switch http?.statusCode {
        case 404?: phase = .ended("This terminal has ended"); return
        case 403?: phase = .ended(http?.value(forHTTPHeaderField: "x-omni-error") ?? "Terminal is turned off on the Mac"); return
        case 401?: phase = .ended("The Mac didn't accept Omni's key"); return
        default: break
        }
        guard wanted else { return }
        phase = .reconnecting
        let wait = delay
        delay = min(delay * 2, 10)
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }
}

extension AppModel {
    /// What the Mac says about its terminals. Older Omni on the Mac has none: `terminalAllowed` stays nil.
    func loadTerminals() async {
        guard let api else { return }
        do {
            let r: TerminalList = try await api.get("/api/terminals")
            terminalAllowed = r.allowed
            if r.terminals != terminals { terminals = r.terminals }
            terminalFolder = r.folder ?? r.home
        } catch let e as APIError where e.status == 404 {
            terminalAllowed = nil
        } catch {}
    }

    /// Opens a new terminal on the Mac (in `folder`, or the last folder used there) and shows it.
    func openTerminal(in folder: String? = nil) async {
        guard let api else { return }
        var body: [String: Any] = TerminalSize.estimate()
        if let folder, !folder.isEmpty { body["cwd"] = folder }
        do {
            let r: TerminalCreated = try await api.post("/api/terminals", body)
            terminals.insert(r.terminal, at: 0)
            showTerminal(r.terminal.id)
        } catch {
            terminalError = (error as? APIError)?.message ?? error.localizedDescription
        }
    }

    /// Shows a terminal that's open on the Mac (reattaching to it).
    func showTerminal(_ id: String) {
        let key = "terminal:" + id
        if path.last != key { path.append(key) }
    }

    /// The session for a terminal: kept while its screen is open elsewhere in the app too.
    func terminalSession(_ id: String) -> TerminalSession? {
        guard let api else { return nil }
        if let s = terminalSessions[id] { return s }
        let s = TerminalSession(id: id, api: api, info: terminals.first { $0.id == id })
        terminalSessions[id] = s
        return s
    }

    func closeTerminal(_ id: String) async {
        if let s = terminalSessions[id] { await s.close() }
        else if let api { let _: [String: Bool]? = try? await api.post("/api/terminals/\(id)/close") }
        terminals.removeAll { $0.id == id }
        terminalSessions[id] = nil
        await loadTerminals()
    }
}

/// The terminal's text size, kept across launches; pinch or the menu changes it.
enum TerminalSize {
    static let key = "terminalFontSize"
    static let range: ClosedRange<CGFloat> = 8...28
    static var defaultSize: CGFloat {
        #if targetEnvironment(macCatalyst)
        13
        #else
        12
        #endif
    }
    static var current: CGFloat {
        let v = UserDefaults.standard.double(forKey: key)
        return v > 0 ? min(max(CGFloat(v), range.lowerBound), range.upperBound) : defaultSize
    }
    static func font(_ size: CGFloat = current) -> UIFont { .monospacedSystemFont(ofSize: size, weight: .regular) }

    /// Columns and rows for a new terminal before its screen is laid out, from the window and text size.
    static func estimate() -> [String: Any] {
        let f = font()
        let cell = ("W" as NSString).size(withAttributes: [.font: f])
        let bounds = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.coordinateSpace.bounds }.first
            ?? CGRect(x: 0, y: 0, width: 390, height: 844)
        #if targetEnvironment(macCatalyst)
        let width = max(300, bounds.width - 440), height = max(200, bounds.height - 120)
        #else
        let width = bounds.width - 8, height = bounds.height * 0.5
        #endif
        return ["cols": max(20, Int(width / max(cell.width, 1))), "rows": max(5, Int(height / max(f.lineHeight, 1)))]
    }
}
