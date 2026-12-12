import SwiftUI
import UIKit
import ImageIO

// The iOS Simulator tab: a simulator running on the Mac, live, that you can touch, type into and scroll. The Mac sends
// its screen as pictures, the next one only once this side has drawn the last, so a slow connection shows fewer of them
// rather than falling behind.

struct SimDevice: Codable, Hashable, Identifiable { var id: String; var name: String; var kind: String?; var system: String?; var state: String }
private struct SimList: Codable { var simulators: [SimDevice] }

@Observable @MainActor
final class SimulatorModel {
    @ObservationIgnored private weak var app: AppModel?
    private(set) var devices: [SimDevice]?
    private(set) var error: String?
    private(set) var device: SimDevice?
    /// "Starting…", or nothing while the picture is live.
    private(set) var status: String?
    private(set) var live = false
    /// The screen's own size, for its shape.
    private(set) var size = CGSize(width: 1206, height: 2622)
    private(set) var touchable = true
    @ObservationIgnored var onFrame: ((CGImage) -> Void)?
    /// iPhone: brings the keyboard up for typing into the simulator, or puts it away.
    @ObservationIgnored var onKeyboard: (() -> Void)?
    @ObservationIgnored private(set) var last: CGImage?
    @ObservationIgnored private var task: URLSessionWebSocketTask?
    @ObservationIgnored private var receiving: Task<Void, Never>?
    @ObservationIgnored private var wantedHeight = 1400
    @ObservationIgnored private var wanted = false
    private static let key = "panelSimulator"

    init(app: AppModel) { self.app = app }

    var tabTitle: String { device?.name ?? "iOS Simulator" }

    func load() async {
        guard let api = app?.api else { return }
        do {
            let r: SimList = try await api.get("/api/simulators")
            if r.simulators != devices { devices = r.simulators }
            error = nil
            // The one used last if it's on, or the only one that is.
            if device == nil, status == nil {
                let on = r.simulators.filter { $0.state == "on" }
                let saved = UserDefaults.standard.string(forKey: Self.key)
                if let d = on.first(where: { $0.id == saved }) ?? (on.count == 1 ? on.first : nil) { show(d) }
            }
        } catch { if devices == nil { self.error = error.localizedDescription } }
    }

    /// Shows a simulator, starting it first when it's off.
    func show(_ d: SimDevice) {
        disconnect()
        last = nil
        error = nil
        device = d
        UserDefaults.standard.set(d.id, forKey: Self.key)
        guard d.state != "on" else { connect(); return }
        status = "Starting \(d.name)…"
        Task {
            guard let api = app?.api else { return }
            do {
                let _: OKResponse = try await api.post("/api/simulators/\(d.id)/start")
                guard device?.id == d.id else { return }
                device?.state = "on"
                connect()
                await load()
            } catch { if device?.id == d.id { status = nil; self.error = error.localizedDescription } }
        }
    }

    /// Back to the list.
    func leave() { disconnect(); device = nil; status = nil; last = nil; error = nil; Task { await load(auto: false) } }
    private func load(auto: Bool) async {
        if let api = app?.api, let r: SimList = try? await api.get("/api/simulators") { devices = r.simulators }
    }

    func shutDown() {
        guard let d = device, let api = app?.api else { return }
        disconnect()
        status = "Shutting down…"
        Task {
            let _: OKResponse? = try? await api.post("/api/simulators/\(d.id)/stop")
            leave()
        }
    }

    func resume() { if device?.state == "on", task == nil { connect() } }

    func connect() {
        wanted = true
        guard task == nil, let d = device, let api = app?.api, var parts = URLComponents(url: api.base, resolvingAgainstBaseURL: true) else { return }
        if !live { status = status ?? "Connecting…" }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        parts.path = "/api/simulators/\(d.id)/socket"
        parts.queryItems = [URLQueryItem(name: "h", value: String(wantedHeight))]
        guard let u = parts.url else { return }
        var req = URLRequest(url: u, timeoutInterval: 130)      // the first one ever builds a small helper on the Mac
        req.setValue(api.token, forHTTPHeaderField: "x-token")
        let t = URLSession.shared.webSocketTask(with: req)
        t.maximumMessageSize = 24 << 20
        task = t
        t.resume()
        receiving = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    switch try await t.receive() {
                    case .data(let d):
                        let image = await Self.decode(d)
                        guard let self, self.task === t else { return }
                        if let image { self.last = image; self.onFrame?(image) }
                        if !self.live { self.live = true; self.status = nil }
                        self.tell(["t": "ok"])
                    case .string(let s): self?.heard(s)
                    @unknown default: break
                    }
                } catch {
                    self?.dropped(t)
                    return
                }
            }
        }
    }

    private nonisolated static func decode(_ d: Data) async -> CGImage? {
        guard let s = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(s, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    private func heard(_ s: String) {
        struct Info: Decodable { var state: String?; var width: Double?; var height: Double?; var touch: Bool?; var error: String? }
        guard let i = try? JSONDecoder().decode(Info.self, from: Data(s.utf8)) else { return }
        if let e = i.error { disconnect(); status = nil; error = e }
        if i.state == "off" { disconnect(); leave() }
        if let w = i.width, let h = i.height, w > 0, h > 0 { size = CGSize(width: w, height: h) }
        if let t = i.touch { touchable = t }
    }

    private func dropped(_ t: URLSessionWebSocketTask) {
        guard task === t else { return }
        task = nil
        live = false
        let why = (t.response as? HTTPURLResponse).flatMap { $0.statusCode == 101 ? nil : $0.value(forHTTPHeaderField: "x-omni-error") }
        if let why { status = nil; error = why; return }
        guard wanted else { return }
        status = "Reconnecting…"
        Task { try? await Task.sleep(for: .seconds(2)); if wanted { connect() } }
    }

    func disconnect() {
        wanted = false
        receiving?.cancel(); receiving = nil
        task?.cancel(with: .goingAway, reason: nil); task = nil
        live = false
    }

    private func tell(_ o: [String: Any]) {
        guard let task, let d = try? JSONSerialization.data(withJSONObject: o), let s = String(data: d, encoding: .utf8) else { return }
        task.send(.string(s)) { _ in }
    }

    // MARK: Using it

    func setHeight(_ px: CGFloat) {
        let h = min(2800, max(400, Int(px / 100) * 100))
        guard h != wantedHeight else { return }
        wantedHeight = h
        tell(["t": "size", "h": h])
    }
    func touch(_ phase: String, _ a: CGPoint, _ b: CGPoint? = nil) {
        var m: [String: Any] = ["t": "touch", "p": phase, "x": a.x, "y": a.y]
        if let b { m["x2"] = b.x; m["y2"] = b.y }
        tell(m)
    }
    func key(_ usage: Int, _ modifiers: [Int] = []) { tell(["t": "key", "k": usage, "m": modifiers]) }
    func press(_ button: String) { tell(["t": "button", "b": button]) }
    func type(_ text: String) { for c in text { if let (k, shift) = SimKeys.usage(c) { key(k, shift ? [SimKeys.shift] : []) } } }
}

/// Characters as the keys of a US keyboard, which is what a simulator has.
enum SimKeys {
    static let shift = 0xE1
    static func usage(_ c: Character) -> (Int, Bool)? {
        guard let v = c.unicodeScalars.first?.value else { return nil }
        switch c {
        case "a"..."z": return (Int(v) - 97 + 4, false)
        case "A"..."Z": return (Int(v) - 65 + 4, true)
        case "1"..."9": return (Int(v) - 49 + 30, false)
        case "0": return (39, false)
        case "\n", "\r": return (40, false)
        case "\t": return (43, false)
        case " ": return (44, false)
        default: break
        }
        let plain: [Character: Int] = ["-": 45, "=": 46, "[": 47, "]": 48, "\\": 49, ";": 51, "'": 52, "’": 52, "`": 53, ",": 54, ".": 55, "/": 56]
        if let k = plain[c] { return (k, false) }
        let shifted: [Character: Int] = ["!": 30, "@": 31, "#": 32, "$": 33, "%": 34, "^": 35, "&": 36, "*": 37, "(": 38, ")": 39, "_": 45, "+": 46,
                                         "{": 47, "}": 48, "|": 49, ":": 51, "\"": 52, "“": 52, "”": 52, "~": 53, "<": 54, ">": 55, "?": 56]
        return shifted[c].map { ($0, true) }
    }
}

// MARK: - On screen

struct SimulatorPanel: View {
    let model: SimulatorModel

    var body: some View {
        VStack(spacing: 0) {
            if let d = model.device {
                bar(d)
                if let e = model.error {
                    PanelMessage(icon: "iphone", title: "Can't show \(d.name)", text: e, button: "Try Again") { model.show(d) }
                } else {
                    screen
                }
            } else if let e = model.error {
                PanelMessage(icon: "iphone", title: "No simulators", text: e, button: "Try Again") { Task { await model.load() } }
            } else if let all = model.devices {
                if all.isEmpty { PanelMessage(icon: "iphone", title: "No simulators", text: "Add one in Xcode › Window › Devices and Simulators.") } else { list(all) }
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .task { await model.load(); model.resume() }
        .onDisappear { model.disconnect() }
    }

    private func bar(_ d: SimDevice) -> some View {
        HStack(spacing: 2) {
            Menu {
                let all = model.devices ?? []
                let on = all.filter { $0.state == "on" }, off = all.filter { $0.state != "on" }
                if !on.isEmpty { Section("Running") { ForEach(on) { s in pick(s, d) } } }
                Section("Start another") { ForEach(off) { s in pick(s, d) } }
            } label: {
                HStack(spacing: 6) {
                    Text(d.name).fontWeight(.medium)
                    Text(d.system ?? "").foregroundStyle(.secondary)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                }
                .font(.system(size: PanelLook.text))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(height: PanelLook.control)
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .accessibilityLabel("Simulator")
            .accessibilityValue(d.name)
            Spacer(minLength: 8)
            Group {
                #if !targetEnvironment(macCatalyst)
                Button { model.onKeyboard?() } label: { PanelIcon("keyboard") }.accessibilityLabel("Keyboard")
                #endif
                Button { model.press("home") } label: { PanelIcon("house") }.accessibilityLabel("Home")
                Button { model.press("lock") } label: { PanelIcon("lock") }.accessibilityLabel("Lock")
            }
            .disabled(!model.live)
            .opacity(model.live ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func pick(_ s: SimDevice, _ now: SimDevice) -> some View {
        Button { if s.id != now.id { model.show(s) } } label: {
            if s.id == now.id { Label(s.name, systemImage: "checkmark") } else { Text(s.name) }
            Text(s.system ?? "")
        }
    }

    private var screen: some View {
        GeometryReader { g in
            let bezel: CGFloat = 7, shape = model.size.width / model.size.height
            let h = min(g.size.height - 26, (g.size.width - 40) / shape), w = h * shape
            let phone = model.device?.kind != "ipad", round = (phone ? 0.145 : 0.035) * min(w, h)
            ZStack {
                SimScreen(model: model)
                    .opacity(model.live ? 1 : 0.35)
                if let s = model.status {
                    HStack(spacing: 8) { Spinner(color: .white, size: 13); Text(s) }.font(.footnote).foregroundStyle(.white)
                }
            }
            .frame(width: max(40, w), height: max(40, h))
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: round, style: .continuous))
            .padding(bezel)
            .background(Color.black, in: RoundedRectangle(cornerRadius: round + bezel, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: round + bezel, style: .continuous).strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
            .position(x: g.size.width / 2, y: (h + bezel * 2) / 2 + 2)
        }
        .padding(.bottom, 8)
    }

    private func list(_ all: [SimDevice]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                let on = all.filter { $0.state == "on" }, off = all.filter { $0.state != "on" }
                if !on.isEmpty { heading("Running"); ForEach(on) { row($0) } }
                heading(on.isEmpty ? "Choose a simulator to start" : "Start another").padding(.top, on.isEmpty ? 0 : 12)
                ForEach(off) { row($0) }
            }
            .frame(maxWidth: 420)
            .padding(.horizontal, 16).padding(.vertical, 22)
            .frame(maxWidth: .infinity)
        }
    }
    private func heading(_ s: String) -> some View { Text(s).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.bottom, 6) }
    private func row(_ d: SimDevice) -> some View {
        Button { model.show(d) } label: {
            HStack(spacing: 10) {
                Image(systemName: d.kind == "ipad" ? "ipad" : "iphone").font(.system(size: 14)).foregroundStyle(.secondary).frame(width: 20)
                Text(d.name).lineLimit(1)
                Spacer(minLength: 8)
                Text(d.system ?? "").font(.footnote).foregroundStyle(.secondary)
            }
            .font(.callout)
        }
        .buttonStyle(CardRowStyle())
    }
}

struct SimulatorMenuItems: View {
    let model: SimulatorModel
    var body: some View {
        if model.device != nil {
            Button("Home", systemImage: "house") { model.press("home") }.disabled(!model.live)
            Button("Siri", systemImage: "mic") { model.press("siri") }.disabled(!model.live)
            Button("Copy Screenshot", systemImage: "camera") { if let i = model.last { UIPasteboard.general.image = UIImage(cgImage: i) } }.disabled(model.last == nil)
            Section {
                Button("All Simulators", systemImage: "list.bullet") { model.leave() }
                Button("Shut Down", systemImage: "power", role: .destructive) { model.shutDown() }
            }
        }
    }
}

/// The picture, and everything done to it: fingers or the pointer, a trackpad's scrolling, and the keyboard.
private struct SimScreen: UIViewRepresentable {
    let model: SimulatorModel
    func makeUIView(context: Context) -> SimScreenView { SimScreenView(model: model) }
    func updateUIView(_ v: SimScreenView, context: Context) {}
    static func dismantleUIView(_ v: SimScreenView, coordinator: ()) { v.model.onFrame = nil; v.model.onKeyboard = nil }
}

private final class SimScreenView: UIView, UIKeyInput {
    let model: SimulatorModel
    private var fingers: [UITouch] = []
    private var wheel: CGPoint?

    init(model: SimulatorModel) {
        self.model = model
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        focusEffect = nil
        layer.contentsGravity = .resize
        layer.contents = model.last
        model.onFrame = { [weak self] i in
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self?.layer.contents = i
            CATransaction.commit()
        }
        model.onKeyboard = { [weak self] in
            guard let self else { return }
            _ = isFirstResponder ? resignFirstResponder() : becomeFirstResponder()
        }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        pan.allowedScrollTypesMask = .all
        pan.allowedTouchTypes = []
        addGestureRecognizer(pan)
        isAccessibilityElement = true
        accessibilityLabel = "Simulator screen"
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.height > 60 { model.setHeight(bounds.height * max(2, traitCollection.displayScale)) }
    }

    private func place(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(1, max(0, p.x / max(1, bounds.width))), y: min(1, max(0, p.y / max(1, bounds.height))))
    }

    private func report(_ phase: String, _ e: UIEvent?) {
        guard let f = fingers.first else { return }
        let a = place(f.location(in: self))
        var b = fingers.count > 1 ? place(fingers[1].location(in: self)) : nil
        // ⌥ adds a second finger opposite the first, as in Simulator.
        if b == nil, e?.modifierFlags.contains(.alternate) == true { b = CGPoint(x: 1 - a.x, y: 1 - a.y) }
        model.touch(phase, a, b)
    }

    override func touchesBegan(_ t: Set<UITouch>, with e: UIEvent?) {
        #if targetEnvironment(macCatalyst)
        if !isFirstResponder { becomeFirstResponder() }
        #endif
        for x in t where fingers.count < 2 { fingers.append(x) }
        report("down", e)
    }
    override func touchesMoved(_ t: Set<UITouch>, with e: UIEvent?) { report("move", e) }
    override func touchesEnded(_ t: Set<UITouch>, with e: UIEvent?) {
        if fingers.allSatisfy({ t.contains($0) }) { report("up", e); fingers = [] } else { fingers.removeAll { t.contains($0) }; report("move", e) }
    }
    override func touchesCancelled(_ t: Set<UITouch>, with e: UIEvent?) { touchesEnded(t, with: e) }

    /// Two fingers on a trackpad, or a wheel: a drag from where the pointer is.
    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began: wheel = g.location(in: self); model.touch("down", place(wheel!))
        case .changed, .ended, .cancelled:
            guard let w = wheel else { return }
            let d = g.translation(in: self), p = place(CGPoint(x: w.x + d.x, y: w.y + d.y))
            if g.state == .changed { model.touch("move", p) } else { model.touch("up", p); wheel = nil }
        default: break
        }
    }

    // Typing: a real keyboard's keys go as they are; the on-screen one's text as the keys that make it.
    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    func insertText(_ text: String) { model.type(text) }
    func deleteBackward() { model.key(42) }

    override func pressesBegan(_ presses: Set<UIPress>, with e: UIPressesEvent?) {
        var mine = false
        for p in presses {
            guard let k = p.key, !k.modifierFlags.contains(.command) else { continue }
            let code = Int(k.keyCode.rawValue)
            guard code > 0, code < 0xE0 else { continue }
            var m: [Int] = []
            if k.modifierFlags.contains(.shift) || k.modifierFlags.contains(.alphaShift) && (4...29).contains(code) { m.append(SimKeys.shift) }
            if k.modifierFlags.contains(.control) { m.append(0xE0) }
            if k.modifierFlags.contains(.alternate) { m.append(0xE2) }
            model.key(code, m)
            mine = true
        }
        if !mine { super.pressesBegan(presses, with: e) }
    }
}
