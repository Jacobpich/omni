import Foundation
import Darwin

/// Where Omni Connect keeps its things, and the folders the server searches for command-line tools.
enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let dataDir = home.appendingPathComponent("Library/Application Support/Omni Connect", isDirectory: true)
    static let configFile = dataDir.appendingPathComponent("config.json")
    static let logFile = dataDir.appendingPathComponent("server.log")
    static let pidFile = dataDir.appendingPathComponent("server.pid")

    /// Folders that hold `claude`, `codex` (Forge lives in ~/.forge/bin) on a typical Mac.
    static var toolDirs: [String] {
        [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin"]
    }

    static var searchPath: String {
        (toolDirs + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":")
    }

    /// The bundled server folder (Contents/Resources/server), or OMNI_SERVER_DIR when run from source.
    static var serverDir: URL? {
        if let p = ProcessInfo.processInfo.environment["OMNI_SERVER_DIR"] { return URL(fileURLWithPath: p) }
        guard let r = Bundle.main.resourceURL?.appendingPathComponent("server") else { return nil }
        return FileManager.default.fileExists(atPath: r.appendingPathComponent("server.mjs").path) ? r : nil
    }

    /// The bundled Node runtime, or OMNI_NODE / the first `node` in the tool folders when run from source.
    static var node: URL? {
        if let p = ProcessInfo.processInfo.environment["OMNI_NODE"] { return URL(fileURLWithPath: p) }
        if let r = Bundle.main.resourceURL?.appendingPathComponent("node/bin/node"),
           FileManager.default.isExecutableFile(atPath: r.path) { return r }
        for d in toolDirs {
            let p = d + "/node"
            if FileManager.default.isExecutableFile(atPath: p) { return URL(fileURLWithPath: p) }
        }
        return nil
    }

    static func findTool(_ name: String) -> String? {
        for d in toolDirs {
            let p = d + "/" + name
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }
}

/// The Tailscale address of this Mac, read straight from the network interfaces (100.64.0.0/10 on a utun).
func tailscaleIPv4() -> String? {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
    defer { freeifaddrs(ifaddr) }
    var p: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = p {
        defer { p = cur.pointee.ifa_next }
        guard let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
        let name = String(cString: cur.pointee.ifa_name)
        guard name.hasPrefix("utun") else { continue }
        var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
        let s = String(cString: buf)
        let parts = s.split(separator: ".").compactMap { Int($0) }
        if parts.count == 4, parts[0] == 100, (64...127).contains(parts[1]) { return s }
    }
    return nil
}

/// `Omni Connect --serve`: the headless server runner that macOS (launchd) keeps alive in the background.
/// It runs node server.mjs as its child, writes its output to server.log, and passes stop signals on.
/// Running it from Omni Connect's own executable keeps privacy permissions attributed to Omni Connect.
enum ServeMode {
    static func run() -> Int32 {
        try? FileManager.default.createDirectory(at: Paths.dataDir, withIntermediateDirectories: true)
        rotateLog()
        let fm = FileManager.default
        if !fm.fileExists(atPath: Paths.logFile.path) { fm.createFile(atPath: Paths.logFile.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        let log = try? FileHandle(forWritingTo: Paths.logFile)
        _ = try? log?.seekToEnd()
        func say(_ s: String) { log?.write(Data("\(ServerManager.stamp.string(from: Date()))  — \(s) —\n".utf8)) }

        guard let node = Paths.node else { say("Couldn't find the Node runtime inside Omni Connect."); return 78 }
        guard let dir = Paths.serverDir else { say("Couldn't find the Omni server inside Omni Connect."); return 78 }
        let port = ServerManager.savedPort
        if !fm.fileExists(atPath: Paths.configFile.path) {
            let data = try? JSONSerialization.data(withJSONObject: ["port": port], options: [.prettyPrinted])
            fm.createFile(atPath: Paths.configFile.path, contents: data, attributes: [.posixPermissions: 0o600])
        }

        let p = Process()
        p.executableURL = node
        p.arguments = [dir.appendingPathComponent("server.mjs").path]
        p.currentDirectoryURL = dir
        var env = ProcessInfo.processInfo.environment
        for k in env.keys where k == "CLAUDECODE" || k.hasPrefix("CLAUDE_CODE_") || k == "NODE_OPTIONS" { env.removeValue(forKey: k) }
        env["OMNI_DATA_DIR"] = Paths.dataDir.path
        env["OMNI_EDITION"] = "connect"
        env["CR_PORT"] = String(port)
        env["PATH"] = Paths.searchPath
        env["HOME"] = Paths.home.path
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = log ?? FileHandle.nullDevice
        p.standardError = log ?? FileHandle.nullDevice

        // Pass launchd's stop request on to the server, and make sure it's gone after a few seconds.
        var sources: [DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            src.setEventHandler {
                p.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
            }
            src.resume(); sources.append(src)
        }
        do { try p.run() } catch { say("Couldn't start the server: \(error.localizedDescription)"); return 1 }
        try? String(p.processIdentifier).write(to: Paths.pidFile, atomically: true, encoding: .utf8)
        try? ServerManager.buildStamp.write(to: ServerManager.stampFile, atomically: true, encoding: .utf8)
        say("server started in the background (port \(port), pid \(p.processIdentifier))")
        p.waitUntilExit()
        try? FileManager.default.removeItem(at: Paths.pidFile)
        say("server stopped (\(p.terminationReason == .uncaughtSignal ? "signal" : "exit") \(p.terminationStatus))")
        withExtendedLifetime(sources) {}
        return p.terminationStatus
    }

    private static func rotateLog() {
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: Paths.logFile.path))?[.size] as? Int, size > 5_000_000 {
            let old = Paths.dataDir.appendingPathComponent("server.old.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: Paths.logFile, to: old)
        }
    }
}

/// Installs and watches the background service (a LaunchAgent) that runs the Omni server.
/// macOS starts it at login and restarts it whenever it stops — whether or not this app is open.
@MainActor
final class ServerManager: ObservableObject {
    nonisolated static let defaultPort = 8790
    static let maxLines = 2000
    static let label = "app.omni.connect.server"
    static var plistURL: URL { Paths.home.appendingPathComponent("Library/LaunchAgents/\(label).plist") }
    static var domain: String { "gui/\(getuid())" }

    @Published private(set) var running = false
    @Published private(set) var lastError: String?
    @Published private(set) var logLines: [String] = []
    @Published private(set) var logVersion = 0

    private var timer: Timer?
    private var logOffset: UInt64 = 0
    private var partial = ""

    /// Identifies this build of the app (the server code ships inside it).
    nonisolated static var stampFile: URL { Paths.dataDir.appendingPathComponent("server.build") }
    nonisolated static var buildStamp: String {
        let exe = Bundle.main.executablePath ?? ""
        let date = (try? FileManager.default.attributesOfItem(atPath: exe))?[.modificationDate] as? Date
        return "\(exe) \(Bundle.main.infoDictionary?["CFBundleVersion"] ?? "") \(date?.timeIntervalSince1970 ?? 0)"
    }

    nonisolated static var savedPort: Int {
        let p = UserDefaults.standard.integer(forKey: "serverPort")
        return (1024...65535).contains(p) ? p : defaultPort
    }

    var port: Int {
        get { Self.savedPort }
        set { UserDefaults.standard.set(newValue, forKey: "serverPort") }
    }

    init() {
        try? FileManager.default.createDirectory(at: Paths.dataDir, withIntermediateDirectories: true)
        loadLogTail()
    }

    // MARK: start / stop

    /// Makes sure the background service is installed, current, and loaded. Safe to call every launch.
    func start() {
        guard let exe = Bundle.main.executablePath else { fail("Couldn't find Omni Connect's own program."); return }
        endOldChildServer()
        let plist = Self.plist(exe: exe)
        let old = try? Data(contentsOf: Self.plistURL)
        let changed = old != plist
        if changed {
            try? FileManager.default.createDirectory(at: Self.plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            do { try plist.write(to: Self.plistURL, options: .atomic) } catch { fail("Couldn't install the background service: \(error.localizedDescription)"); return }
        }
        let loaded = Self.launchctl(["print", "\(Self.domain)/\(Self.label)"]).status == 0
        // After an update the service is still running the old build: restart it on this one.
        if loaded && !changed, (try? String(contentsOf: Self.stampFile, encoding: .utf8)) != Self.buildStamp {
            append("— Omni Connect was updated; restarting the server on the new version —")
            _ = Self.launchctl(["kickstart", "-k", "\(Self.domain)/\(Self.label)"])
        }
        if loaded && changed { _ = Self.launchctl(["bootout", "\(Self.domain)/\(Self.label)"]); usleep(500_000) }
        if !loaded || changed {
            let r = Self.launchctl(["bootstrap", Self.domain, Self.plistURL.path])
            if r.status != 0 && Self.launchctl(["print", "\(Self.domain)/\(Self.label)"]).status != 0 {
                fail("Couldn't start the background service: \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
        _ = Self.launchctl(["enable", "\(Self.domain)/\(Self.label)"])
        poll()
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.poll() } }
        }
    }

    /// Restarts the server process (the service stays installed).
    func restart() {
        lastError = nil
        let r = Self.launchctl(["kickstart", "-k", "\(Self.domain)/\(Self.label)"])
        if r.status != 0 { start() }
        poll()
    }

    /// Quitting the menu-bar app leaves the server running on purpose.
    func stopNow() {}

    private func poll() {
        let r = Self.launchctl(["print", "\(Self.domain)/\(Self.label)"])
        let isRunning = r.status == 0 && r.output.contains("state = running")
        if isRunning != running { running = isRunning }
        if isRunning { if lastError?.hasPrefix("The server") == true { lastError = nil } }
        else if r.status == 0, let code = r.output.range(of: #"last exit code = (\d+)"#, options: .regularExpression).map({ String(r.output[$0]) }), !code.hasSuffix(" 0") {
            lastError = "The server stopped (\(code)). macOS restarts it automatically…"
        }
        readNewLog()
    }

    private func fail(_ msg: String) { lastError = msg; append("— \(msg) —") }

    /// Older versions ran the server as a child of this app; end one left over so the port is free.
    private func endOldChildServer() {
        guard let s = try? String(contentsOf: Paths.pidFile, encoding: .utf8), let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1, kill(pid, 0) == 0 else { return }
        let ppid = Int32(Self.run("/bin/ps", ["-o", "ppid=", "-p", String(pid)]).output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        if ppid == getpid() {   // only our own child, never the background service's
            kill(pid, SIGTERM)
        }
    }

    private static func plist(exe: String) -> Data {
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [exe, "--serve"],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": 10,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
            "WorkingDirectory": Paths.dataDir.path,
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": Paths.dataDir.appendingPathComponent("launchd.log").path,
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)) ?? Data()
    }

    nonisolated static func launchctl(_ args: [String]) -> (status: Int32, output: String) { run("/bin/launchctl", args) }

    nonisolated static func run(_ exe: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    // MARK: logs (read from server.log, which the background service writes)

    private func loadLogTail() {
        guard let h = try? FileHandle(forReadingFrom: Paths.logFile) else { return }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        let start = end > 200_000 ? end - 200_000 : 0
        try? h.seek(toOffset: start)
        let data = (try? h.readToEnd()) ?? Data()
        logOffset = end
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        if start > 0, !lines.isEmpty { lines.removeFirst() }
        partial = lines.popLast() ?? ""
        logLines = Array(lines.suffix(Self.maxLines))
        logVersion &+= 1
    }

    private func readNewLog() {
        guard let h = try? FileHandle(forReadingFrom: Paths.logFile) else { return }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        if end < logOffset { logOffset = 0; partial = "" }          // the log was rotated
        guard end > logOffset else { return }
        try? h.seek(toOffset: logOffset)
        let data = (try? h.readToEnd()) ?? Data()
        logOffset = end
        var lines = (partial + String(decoding: data, as: UTF8.self)).components(separatedBy: "\n")
        partial = lines.removeLast()
        guard !lines.isEmpty else { return }
        logLines.append(contentsOf: lines)
        if logLines.count > Self.maxLines { logLines.removeFirst(logLines.count - Self.maxLines) }
        logVersion &+= 1
    }

    private func append(_ line: String) {
        logLines.append("\(Self.stamp.string(from: Date()))  \(line)")
        if logLines.count > Self.maxLines { logLines.removeFirst(logLines.count - Self.maxLines) }
        logVersion &+= 1
    }

    nonisolated static let stamp: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f
    }()
}
