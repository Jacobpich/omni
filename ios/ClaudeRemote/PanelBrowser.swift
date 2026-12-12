import SwiftUI
import WebKit
import Network

// The Browser tab: a web page beside the chat. `localhost` means the Mac Omni is connected to, wherever you are: on
// the laptop or phone the app listens on the same port here and passes each connection on to the Mac (LocalBridge).

/// A web server running on the Mac.
struct LocalServer: Codable, Hashable, Identifiable {
    var port: Int
    var command: String?
    var title: String?
    var html: Bool?
    var folder: String?
    var id: Int { port }
    var name: String { title?.isEmpty == false ? title! : folder.map { ($0 as NSString).lastPathComponent } ?? command ?? "Port \(port)" }
}
private struct LocalServers: Codable { var ports: [LocalServer] }

@Observable @MainActor
final class BrowserPage: NSObject {
    let web: WKWebView
    /// The address as you'd type it ("localhost:3000/login"), even when a bridge uses another port here.
    private(set) var url: URL?
    private(set) var title = ""
    private(set) var loading = false
    private(set) var progress = 0.0
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var error: String?
    private(set) var servers: [LocalServer]?
    /// Bumped to put the cursor in the address field.
    var editAddress = 0
    @ObservationIgnored var onClose: (() -> Void)?
    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private var watches: [NSKeyValueObservation] = []
    /// Port on the Mac → port here, when they couldn't be the same.
    @ObservationIgnored private var bridged: [Int: Int] = [:]
    @ObservationIgnored private var startAddress: String?

    init(app: AppModel, start: String? = nil, configuration: WKWebViewConfiguration? = nil) {
        self.app = app
        let c = configuration ?? {
            let c = WKWebViewConfiguration()
            c.allowsInlineMediaPlayback = true
            c.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
            return c
        }()
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 560, height: 700), configuration: c)
        super.init()
        startAddress = start
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
        web.isInspectable = true
        web.isOpaque = false
        web.backgroundColor = .systemBackground
        web.pageZoom = Self.savedZoom
        watches = [
            web.observe(\.url) { [weak self] _, _ in Task { @MainActor in self?.sync() } },
            web.observe(\.title) { [weak self] _, _ in Task { @MainActor in self?.sync() } },
            web.observe(\.isLoading) { [weak self] _, _ in Task { @MainActor in self?.sync() } },
            web.observe(\.estimatedProgress) { [weak self] _, _ in Task { @MainActor in self?.sync() } },
            web.observe(\.canGoBack) { [weak self] _, _ in Task { @MainActor in self?.sync() } },
            web.observe(\.canGoForward) { [weak self] _, _ in Task { @MainActor in self?.sync() } },
        ]
    }

    private static var savedZoom: CGFloat { let z = UserDefaults.standard.double(forKey: "panelZoom"); return z > 0 ? z : 1 }
    func zoom(by step: CGFloat?) {
        web.pageZoom = step.map { min(3, max(0.4, web.pageZoom + $0)) } ?? 1
        UserDefaults.standard.set(Double(web.pageZoom), forKey: "panelZoom")
    }

    private func sync() {
        func set<T: Equatable>(_ k: ReferenceWritableKeyPath<BrowserPage, T>, _ v: T) { if self[keyPath: k] != v { self[keyPath: k] = v } }
        if let u = web.url, u.absoluteString != "about:blank" {
            let shown = onMac(u)
            if url != shown { url = shown; app?.panel.save() }
        }
        set(\.title, web.title ?? "")
        set(\.loading, web.isLoading)
        set(\.progress, web.estimatedProgress)
        set(\.canGoBack, web.canGoBack)
        set(\.canGoForward, web.canGoForward)
    }

    var address: String? { url?.absoluteString }
    var tabTitle: String {
        if !title.isEmpty { return title }
        guard let u = url else { return "Browser" }
        return u.port.map { "\(u.host ?? ""):\($0)" } ?? u.host ?? "Browser"
    }
    /// Shown through a bridge, so the address means nothing to another browser on this device.
    var isBridged: Bool { url.map(Self.isLocal) == true && app?.panel.info?.sameMac != true }

    // MARK: Going places

    /// What was typed: an address, a port, or something to search for.
    static func parse(_ typed: String) -> URL? {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if let p = Int(t), (1...65535).contains(p) { return URL(string: "http://localhost:\(p)") }
        if t.range(of: #"^https?://"#, options: [.regularExpression, .caseInsensitive]) != nil { return URL(string: t) }
        if !t.contains(" ") {
            let host = t.split(whereSeparator: { "/:?#".contains($0) }).first.map(String.init) ?? t
            if host == "localhost" || host.range(of: #"^[\d.]+$"#, options: .regularExpression) != nil { return URL(string: "http://" + t) }
            if host.contains("."), host.last != "." { return URL(string: "https://" + t) }
            if t.range(of: #"^[\w-]+:\d+"#, options: .regularExpression) != nil { return URL(string: "http://" + t) }
        }
        return URL(string: "https://www.google.com/search?q=" + API.escape(t))
    }

    func go(_ typed: String) {
        guard let u = Self.parse(typed) else { return }
        open(u)
    }

    func open(_ u: URL) {
        url = u
        error = nil
        app?.panel.save()
        Task {
            guard let to = await reachable(u) else { return }
            web.load(URLRequest(url: to))
        }
    }

    func reload() {
        if error != nil || web.url == nil || web.url?.absoluteString == "about:blank", let u = url { open(u) } else { web.reload() }
    }

    /// First time on screen: the address it had when Omni was last open.
    func appear() {
        if let s = startAddress { startAddress = nil; if let u = URL(string: s) { open(u) } }
        else if url == nil { Task { await loadServers() } }
    }

    func loadServers() async {
        guard let api = app?.api else { return }
        if let r: LocalServers = try? await api.get("/api/local"), r.ports != servers { servers = r.ports }
    }

    static func isLocal(_ u: URL) -> Bool { ["localhost", "127.0.0.1", "0.0.0.0", "::1", "[::1]"].contains(u.host?.lowercased() ?? "") }

    /// The address to load here for one on the Mac.
    private func reachable(_ u: URL) async -> URL? {
        guard Self.isLocal(u), let app, let api = app.api else { return u }
        if app.panel.info == nil { await app.panel.check() }
        if app.panel.info?.sameMac == true { return u }
        let port = u.port ?? (u.scheme == "https" ? 443 : 80)
        let held = LocalBridge.shared
        guard let here = await held.open(port, api: api, user: self) else { error = "Omni couldn't open port \(port) on this device."; return nil }
        if here != port { bridged[port] = here }
        // A page often talks to a server on another port: those answer here too.
        Task {
            await loadServers()
            for s in servers ?? [] where s.port != port { _ = await held.open(s.port, api: api, user: self, exact: true) }
        }
        var c = URLComponents(url: u, resolvingAgainstBaseURL: false)
        c?.host = "localhost"
        c?.port = here
        return c?.url
    }

    private func onMac(_ u: URL) -> URL {
        guard Self.isLocal(u), let p = u.port, let mac = bridged.first(where: { $0.value == p })?.key else { return u }
        var c = URLComponents(url: u, resolvingAgainstBaseURL: false)
        c?.port = mac
        return c?.url ?? u
    }

    /// iOS closes the bridge's ports while Omni is in the background.
    func resume() { if isBridged, let api = app?.api { LocalBridge.shared.reopen(api) } }

    func end() {
        LocalBridge.shared.release(self)
        web.stopLoading()
        web.navigationDelegate = nil
        web.uiDelegate = nil
        watches = []
        web.loadHTMLString("", baseURL: nil)     // stops sound and video
    }
}

extension BrowserPage: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { error = nil; sync() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError e: Error) { failed(e) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError e: Error) { failed(e) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

    private func failed(_ e: Error) {
        let n = e as NSError
        // Going somewhere else before this one finished, or a link that became a download.
        if n.domain == NSURLErrorDomain, n.code == NSURLErrorCancelled { return }
        if n.domain == "WebKitErrorDomain", n.code == 102 || n.code == 204 { return }
        if let u = url, Self.isLocal(u), [NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost].contains(n.code) {
            error = "Nothing on your Mac answers at port \(u.port ?? 80)."
        } else { error = n.localizedDescription }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let u = action.request.url, let scheme = u.scheme?.lowercased() else { return WebPage.stayInside }
        guard ["http", "https", "about", "blob", "data"].contains(scheme) else {
            if action.navigationType == .linkActivated { await UIApplication.shared.open(u) }
            return .cancel
        }
        // A link from one of the Mac's pages to another: make sure that port answers here first.
        if action.targetFrame?.isMainFrame == true, Self.isLocal(u), app?.panel.info?.sameMac != true, let p = u.port, !LocalBridge.shared.leads(p) {
            open(u)
            return .cancel
        }
        return WebPage.stayInside
    }

    /// A link or script that opens a window gets a tab of its own, tied to this page as a sign-in pop-up needs.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let app else { return nil }
        let p = BrowserPage(app: app, configuration: configuration)
        app.panel.addBrowser(p)
        return p.web
    }
    func webViewDidClose(_ webView: WKWebView) { onClose?() }

    // Messages from the page.
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async { _ = await ask(message, cancel: false) }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool { await ask(message, cancel: true) != nil }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        await ask(prompt, cancel: true, text: defaultText ?? "")
    }
    private func ask(_ message: String, cancel: Bool, text: String? = nil) async -> String? {
        guard var top = web.window?.rootViewController else { return nil }
        while let p = top.presentedViewController { top = p }
        return await withCheckedContinuation { done in
            let a = UIAlertController(title: url?.host, message: message, preferredStyle: .alert)
            if let text { a.addTextField { $0.text = text } }
            if cancel { a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done.resume(returning: nil) }) }
            a.addAction(UIAlertAction(title: "OK", style: .default) { _ in done.resume(returning: a.textFields?.first?.text ?? "") })
            top.present(a, animated: true)
        }
    }
}

// MARK: - The Mac's localhost, here

/// Listens on this device only, and joins every connection to the same port on the Mac through Omni's server there
/// (which checks the key and refuses its own ports).
@MainActor
final class LocalBridge {
    static let shared = LocalBridge()
    private final class Port { var listener: NWListener; let here: Int; init(_ l: NWListener, _ h: Int) { listener = l; here = h } }
    private var ports: [Int: Port] = [:]
    private var users: [ObjectIdentifier: Set<Int>] = [:]
    private let queue = DispatchQueue(label: "omni.bridge")

    /// A port on this device that leads to the Mac.
    func leads(_ here: Int) -> Bool { ports.values.contains { $0.here == here } }

    /// The port here that leads to `port` on the Mac: the same one when it's free, else (unless `exact`) any other.
    func open(_ port: Int, api: API, user: AnyObject, exact: Bool = false) async -> Int? {
        if ports[port] == nil {
            // This device may have a server of its own there: never take its place.
            var made = await Self.answers(port) ? nil : await listen(port, to: port, api: api)
            if made == nil, !exact { made = await listen(0, to: port, api: api) }
            guard let made else { return nil }
            if ports[port] == nil { ports[port] = made } else { made.listener.cancel() }
        }
        users[ObjectIdentifier(user), default: []].insert(port)
        return ports[port]?.here
    }

    /// A browser tab closed: the ports nobody else uses go too.
    func release(_ user: AnyObject) {
        users[ObjectIdentifier(user)] = nil
        let used = users.values.reduce(into: Set<Int>()) { $0.formUnion($1) }
        for (p, l) in ports where !used.contains(p) { l.listener.cancel(); ports[p] = nil }
    }

    func reopen(_ api: API) {
        for (p, old) in ports {
            if case .ready = old.listener.state { continue }
            Task { if let n = await listen(old.here, to: p, api: api) { old.listener.cancel(); ports[p] = n } }
        }
    }

    private nonisolated static func answers(_ port: Int) async -> Bool {
        for host in [NWEndpoint.Host("127.0.0.1"), "::1"] {
            guard let p = NWEndpoint.Port(rawValue: UInt16(port)) else { return false }
            let c = NWConnection(host: host, port: p, using: .tcp), q = DispatchQueue(label: "omni.bridge.look")
            let yes = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                nonisolated(unsafe) var told = false     // only touched on `q`
                let say: @Sendable (Bool) -> Void = { v in guard !told else { return }; told = true; c.cancel(); done.resume(returning: v) }
                c.stateUpdateHandler = { s in
                    switch s {
                    case .ready: say(true)
                    case .waiting, .failed, .cancelled: say(false)
                    default: break
                    }
                }
                c.start(queue: q)
                q.asyncAfter(deadline: .now() + 1) { say(false) }
            }
            if yes { return true }
        }
        return false
    }

    private func listen(_ here: Int, to port: Int, api: API) async -> Port? {
        let params = NWParameters.tcp
        guard let want = here == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: UInt16(here)) else { return nil }
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: want)      // this device only
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { return nil }
        l.newConnectionHandler = { [queue] c in Self.join(c, to: port, api: api, queue: queue) }
        let ok = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            nonisolated(unsafe) var told = false     // only touched on `queue`
            l.stateUpdateHandler = { s in
                guard !told else { return }
                switch s {
                case .ready: told = true; done.resume(returning: true)
                case .failed, .cancelled, .waiting: told = true; l.cancel(); done.resume(returning: false)
                default: break
                }
            }
            l.start(queue: queue)
        }
        guard ok, let got = l.port else { return nil }
        return Port(l, Int(got.rawValue))
    }

    private nonisolated static func join(_ near: NWConnection, to port: Int, api: API, queue: DispatchQueue) {
        guard let host = api.base.host else { near.cancel(); return }
        let tls = api.base.scheme == "https"
        let farPort = NWEndpoint.Port(rawValue: UInt16(api.base.port ?? (tls ? 443 : 80))) ?? 80
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 15
        let far = NWConnection(host: NWEndpoint.Host(host), port: farPort, using: NWParameters(tls: tls ? .init() : nil, tcp: tcp))
        let end = { near.cancel(); far.cancel() }
        near.stateUpdateHandler = { if case .failed = $0 { end() } }
        far.stateUpdateHandler = { s in
            switch s {
            case .ready:
                let hello = "GET /api/local/\(port) HTTP/1.1\r\nHost: \(host)\r\nx-token: \(api.token)\r\nConnection: Upgrade\r\nUpgrade: omni-tcp\r\n\r\n"
                far.send(content: Data(hello.utf8), completion: .contentProcessed { if $0 != nil { end() } })
                head(far, Data()) { rest in
                    guard let rest else { end(); return }
                    if !rest.isEmpty { near.send(content: rest, completion: .contentProcessed { _ in }) }
                    pump(near, far, end); pump(far, near, end)
                }
            case .failed, .waiting: end()
            default: break
            }
        }
        near.start(queue: queue)
        far.start(queue: queue)
    }

    /// Reads up to the end of the Mac's answer; what came after it already belongs to the page. nil: it said no.
    private nonisolated static func head(_ c: NWConnection, _ got: Data, _ done: @escaping @Sendable (Data?) -> Void) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { d, _, over, err in
            var all = got
            if let d { all.append(d) }
            if let r = all.range(of: Data("\r\n\r\n".utf8)) {
                let ok = all.starts(with: Data("HTTP/1.1 101".utf8))
                done(ok ? Data(all[r.upperBound...]) : nil)
            } else if over || err != nil || all.count > 65536 { done(nil) } else { head(c, all, done) }
        }
    }

    private nonisolated static func pump(_ from: NWConnection, _ to: NWConnection, _ end: @escaping @Sendable () -> Void) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 128 << 10) { d, _, over, err in
            if let d, !d.isEmpty {
                to.send(content: d, completion: .contentProcessed { e in
                    if e != nil || err != nil { end() } else if over { to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in }) }
                    else { pump(from, to, end) }
                })
            } else if over, err == nil {
                // This side has said everything; the other may still be answering.
                to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                queueClose(from, to)
            } else { end() }
        }
    }
    private nonisolated static func queueClose(_ a: NWConnection, _ b: NWConnection) {
        a.queue?.asyncAfter(deadline: .now() + 20) { a.cancel(); b.cancel() }
    }
}

// MARK: - On screen

struct BrowserView: View {
    let page: BrowserPage
    @State private var typed = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            bar
            ZStack(alignment: .top) {
                if page.url == nil {
                    start
                } else {
                    WebBox(web: page.web).opacity(page.error == nil ? 1 : 0)
                    if let e = page.error { PanelMessage(icon: "globe", title: "Can't open this page", text: e, button: "Try Again") { page.reload() } }
                }
                if page.loading, page.url != nil {
                    GeometryReader { g in Rectangle().fill(Color.accentColor).frame(width: g.size.width * max(0.06, page.progress), height: 2) }
                        .frame(height: 2)
                        .animation(.easeOut(duration: 0.2), value: page.progress)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            page.appear()
            typed = shown
            #if targetEnvironment(macCatalyst)
            if page.url == nil { editing = true }
            #endif
        }
        .onChange(of: page.url) { _, _ in if !editing { typed = shown } }
        .onChange(of: editing) { _, on in typed = on ? page.address ?? typed : shown }
    }

    /// Not being edited, an address reads better without its "http://".
    private var shown: String {
        guard let a = page.address else { return "" }
        let s = a.replacingOccurrences(of: #"^https?://(www\.)?"#, with: "", options: .regularExpression)
        return s.hasSuffix("/") && s.filter { $0 == "/" }.count == 1 ? String(s.dropLast()) : s
    }

    private var bar: some View {
        HStack(spacing: 2) {
            Button { page.web.goBack() } label: { PanelIcon("chevron.left") }.disabled(!page.canGoBack).opacity(page.canGoBack ? 1 : 0.35)
                .accessibilityLabel("Back")
            Button { page.web.goForward() } label: { PanelIcon("chevron.right") }.disabled(!page.canGoForward).opacity(page.canGoForward ? 1 : 0.35)
                .accessibilityLabel("Forward")
            Button { if page.loading { page.web.stopLoading() } else { page.reload() } } label: { PanelIcon(page.loading ? "xmark" : "arrow.clockwise") }
                .disabled(page.url == nil).opacity(page.url == nil ? 0.35 : 1)
                .accessibilityLabel(page.loading ? "Stop" : "Reload")
            TextField("Address, port or search", text: $typed)
                .textFieldStyle(.plain)
                .font(.system(size: PanelLook.text))
                .focused($editing)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.webSearch)
                .submitLabel(.go)
                .onSubmit { editing = false; page.go(typed) }
                .onKeyPress(.escape) { editing = false; return .handled }
                .padding(.horizontal, 11)
                .frame(height: PanelLook.control)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay { if editing { RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1) } }
                .padding(.leading, 6)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    /// A new tab: the pages this Mac is serving right now.
    private var start: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                let pages = (page.servers ?? []).filter { $0.html == true }
                Text(pages.isEmpty ? (page.servers == nil ? "" : "Nothing is running on your Mac's web ports right now. Start a dev server and it shows up here.") : "Running on your Mac")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.bottom, 6)
                ForEach(pages) { s in
                    Button { editing = false; page.go("localhost:\(s.port)") } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "globe").font(.system(size: 14)).foregroundStyle(.secondary).frame(width: 20)
                            Text(s.name).lineLimit(1).foregroundStyle(.primary).layoutPriority(1)
                            Spacer(minLength: 8)
                            Text(verbatim: "localhost:\(s.port)").font(.footnote.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .font(.callout)
                    }
                    .buttonStyle(CardRowStyle())
                }
            }
            .frame(maxWidth: 420)
            .padding(.horizontal, 16).padding(.vertical, 22)
            .frame(maxWidth: .infinity)
        }
        .task { while !Task.isCancelled { await page.loadServers(); try? await Task.sleep(for: .seconds(5)) } }
    }
}

struct BrowserMenuItems: View {
    let page: BrowserPage
    var body: some View {
        Button("Reload", systemImage: "arrow.clockwise") { page.reload() }.keyboardShortcut("r", modifiers: .command).disabled(page.url == nil)
        if let a = page.address { Button("Copy Address", systemImage: "doc.on.doc") { UIPasteboard.general.string = a } }
        Section("Zoom") {
            Button("Bigger", systemImage: "plus.magnifyingglass") { page.zoom(by: 0.1) }.keyboardShortcut("+", modifiers: .command)
            Button("Smaller", systemImage: "minus.magnifyingglass") { page.zoom(by: -0.1) }.keyboardShortcut("-", modifiers: .command)
            Button("Actual Size") { page.zoom(by: nil) }.keyboardShortcut("0", modifiers: .command)
        }
    }
}

private struct WebBox: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> UIView {
        FillBox(web)
    }
    func updateUIView(_ v: UIView, context: Context) {}
}
