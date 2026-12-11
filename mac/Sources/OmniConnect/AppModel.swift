import Foundation
import ServiceManagement

/// Everything the menu and the settings window show, kept fresh from the server.
@MainActor
final class AppModel: ObservableObject {
    let server = ServerManager()

    @Published var answering = false          // /api/hello answers with edition "connect"
    @Published var portTaken = false          // something else answers on our port
    @Published var tailscaleIP: String?
    @Published var status: AdminStatus?
    @Published var statusError: String?
    @Published var pair: PairCode?
    @Published var pairError: String?
    @Published var openAtLogin = SMAppService.mainApp.status == .enabled
    @Published var loginError: String?

    var api: AdminAPI { AdminAPI(port: server.port) }
    private var timer: Timer?
    var settingsVisible = false
    private var lastStatusAt = Date.distantPast

    enum Summary { case running, starting, notRunning, tailscaleOff }

    var summary: Summary {
        if !server.running { return .notRunning }
        if !answering { return .starting }
        if tailscaleIP == nil { return .tailscaleOff }
        return .running
    }

    var summaryText: String {
        switch summary {
        case .running: return "Omni Connect is running"
        case .starting: return portTaken ? "Port \(server.port) is in use by another app" : "Starting…"
        case .notRunning: return "Not running"
        case .tailscaleOff: return "Running — Tailscale is off"
        }
    }

    func begin() {
        server.start()
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func tick() {
        tailscaleIP = tailscaleIPv4()
        Task {
            do {
                let h = try await api.hello()
                answering = h.edition == "connect"
                portTaken = h.edition != "connect"
            } catch {
                answering = false
                portTaken = false
            }
            if settingsVisible, answering, Date().timeIntervalSince(lastStatusAt) > 15 { await refresh() }
        }
    }

    func refresh() async {
        lastStatusAt = Date()
        do {
            status = try await api.status()
            statusError = nil
        } catch {
            statusError = error.localizedDescription
        }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Waits (up to ~20 s) for the server to answer; true when it does.
    func waitForServer() async -> Bool {
        for _ in 0..<40 {
            if let h = try? await api.hello(), h.edition == "connect" { answering = true; return true }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return false
    }

    func newCode() async {
        pairError = nil
        guard await waitForServer() else { pairError = "The server isn't answering yet."; return }
        do { pair = try await api.pairCode() } catch { pairError = error.localizedDescription }
    }

    func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        openAtLogin = SMAppService.mainApp.status == .enabled
        if on && SMAppService.mainApp.status == .requiresApproval {
            loginError = "Allow Omni Connect in System Settings › General › Login Items."
        }
    }

    func changePort(_ p: Int) {
        guard (1024...65535).contains(p), p != server.port else { return }
        server.port = p
        answering = false
        status = nil
        pair = nil
        server.restart()
    }
}
