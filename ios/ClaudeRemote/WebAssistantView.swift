import SwiftUI
import WebKit

/// Codex Dots, Claude Duet and other web assistants, inside Omni. Each one keeps its own page alive while the app
/// runs (so a conversation is still there when you come back), and sign-ins persist across launches.
struct WebAssistantView: View {
    let a: AssistantInfo
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var page: WebPage?
    @State private var whoName: String?
    @State private var whoIcon: UIImage?
    @State private var pageColor: Color = Color(.systemBackground)
    @State private var confirmSignOut = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        // Full screen like the assistant's own app, under a slim bar: back on the left, the assistant's logo
        // (settings and options) on the right. The bar and the strip behind the clock take the page's own color.
        ZStack {
            pageColor.ignoresSafeArea()
            if let page {
                WebViewBox(page: page).ignoresSafeArea(.container, edges: .bottom)
            } else {
                ProgressView()
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            AssistantTopBar(title: whoName ?? a.name, titleIcon: whoIcon, background: pageColor, back: { dismiss() }) {
                if let whoIcon {
                    Image(uiImage: whoIcon).resizable().scaledToFill()
                } else {
                    AssistantIcon(a: a, size: 30)
                }
            } menu: {
                SelectAssistantMenu()
                Divider()
                if page?.web.canGoBack == true { Button("Previous page", systemImage: "arrow.uturn.backward") { page?.web.goBack() } }
                Button("Reload", systemImage: "arrow.clockwise") { page?.web.reload() }
                Button("Go to start", systemImage: "house") { page?.home() }
                if let page {
                    Button(page.desktop ? "Use phone site" : "Use desktop site", systemImage: page.desktop ? "iphone" : "desktopcomputer") {
                        page.setDesktop(!page.desktop)
                    }
                }
                if let u = a.url.flatMap(URL.init(string:)) {
                    Button("Open in its app", systemImage: "arrow.up.right.square") { openURL(u) }
                }
                Divider()
                Button("Sign out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { confirmSignOut = true }
            }
        }
        .confirmationDialog("Sign out of \(a.name)?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) {
                Task {
                    await page?.signOut()
                    whoName = nil; whoIcon = nil
                }
            }
        } message: {
            Text("Omni forgets this site's sign-in on this phone. Other assistants on the same site are signed out too.")
        }
        .edgeSwipeBack { dismiss() }
        // For Select assistant, when this one was opened before the list had loaded.
        .task { if app.assistants.isEmpty { await app.loadAssistants() } }
        .navigationTitle(whoName ?? a.name)
        .toolbar(.hidden, for: .navigationBar)
        .task {
            page = WebPage.shared(for: a)
            (whoName, whoIcon) = (page?.whoName, page?.whoIcon)
            if let c = page?.pageColor { pageColor = Color(uiColor: c) }
            page?.onWho = { n, i in withAnimation(.easeOut(duration: 0.2)) { whoName = n; whoIcon = i } }
            page?.onColor = { c in withAnimation(.easeOut(duration: 0.25)) { pageColor = Color(uiColor: c) } }
            // What the page is doing goes to the Mac (assistants/weblog.txt in its data folder), for fixing problems.
            let api = app.api, id = a.id
            page?.report = { line in Task { let _: [String: Bool]? = try? await api?.post("/api/assistants/\(id)/weblog", ["line": line]) } }
        }
    }
}

/// The slim bar at the top of every assistant: back on the left, its name in the middle, and its logo on the
/// right, which opens that assistant's settings and options.
struct AssistantTopBar<Logo: View, Items: View>: View {
    let title: String
    var titleIcon: UIImage? = nil
    var background: Color? = nil
    /// A phone button beside the logo (Aster: call her).
    var call: (() -> Void)? = nil
    let back: () -> Void
    @ViewBuilder var logo: () -> Logo
    @ViewBuilder var menu: () -> Items

    var body: some View {
        ZStack {
            HStack(spacing: 8) {
                if let titleIcon {
                    Image(uiImage: titleIcon).resizable().scaledToFill()
                        .frame(width: 24, height: 24).clipShape(Circle())
                        .accessibilityHidden(true)
                }
                Text(title).font(.headline).lineLimit(1)
            }
            .padding(.horizontal, 64)
            HStack {
                Button(action: back) {
                    Image(systemName: "chevron.backward").font(.system(size: 18, weight: .semibold))
                        .frame(width: 40, height: 40).contentShape(Rectangle())
                }
                .accessibilityLabel("Back")
                .accessibilityIdentifier("assistant-back")
                Spacer()
                if let call {
                    Button(action: call) {
                        Image(systemName: "phone").font(.system(size: 18, weight: .medium))
                            .frame(width: 40, height: 40).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Call")
                    .accessibilityIdentifier("assistant-call")
                }
                Menu { menu() } label: {
                    logo()
                        .frame(width: 30, height: 30)
                        .clipShape(Circle())
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "ellipsis.circle.fill").font(.system(size: 13))
                                .symbolRenderingMode(.palette).foregroundStyle(.primary, .background)
                                .offset(x: 3, y: 3)
                        }
                        .frame(width: 40, height: 40).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain)
                .accessibilityLabel("Options")
                .accessibilityIdentifier("assistant-options")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .foregroundStyle(.primary)
        .background {
            if let background { background.ignoresSafeArea(edges: .top) } else { Rectangle().fill(.bar).ignoresSafeArea(edges: .top) }
        }
        #if targetEnvironment(macCatalyst)
        // This bar is the window's title bar here: double-click it to zoom.
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { TitleBarDoubleClick.act() }
        #endif
        .environment(\.colorScheme, background.map { $0.isDark ? .dark : .light } ?? colorScheme)
    }

    @Environment(\.colorScheme) private var colorScheme
}

extension Color {
    /// Dark enough that white text reads better on it.
    var isDark: Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a) else { return false }
        return 0.299 * r + 0.587 * g + 0.114 * b < 0.55
    }
}

extension View {
    /// A swipe in from the left edge goes back (the system one is off when the navigation bar is hidden).
    func edgeSwipeBack(_ back: @escaping () -> Void) -> some View {
        overlay(alignment: .leading) {
            Color.clear.frame(width: 14).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 10, coordinateSpace: .global).onEnded { v in
                    if v.translation.width > 60, abs(v.translation.width) > abs(v.translation.height) { back() }
                })
                .accessibilityHidden(true)
        }
    }
}

/// One live web view per assistant, kept for the life of the app.
@MainActor final class WebPage: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private static var pages: [String: WebPage] = [:]
    let web: WKWebView
    let start: URL
    let id: String
    var report: ((String) -> Void)?
    /// Holds the page, with sign-in pop-ups laid over it.
    let container = UIView()
    private var popups: [(web: WKWebView, wrap: UIView)] = []
    /// The page's own name and picture (a dot's name and avatar), remembered between launches.
    private(set) var whoName: String?
    private(set) var whoIcon: UIImage?
    var onWho: ((String?, UIImage?) -> Void)?
    /// The page's own background color, so Omni's edges blend into it.
    private(set) var pageColor: UIColor?
    var onColor: ((UIColor) -> Void)?
    private var whoIconFor: String?

    // Dots and Duet are offered on desktop browsers (the Mac apps load these same pages as a desktop browser);
    // as an iPhone browser they fall back to plain ChatGPT / a blank page. So by default these pages are told
    // this is Safari on a Mac, while still laid out at phone width.
    static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    static let phoneUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
    var desktop: Bool { UserDefaults.standard.object(forKey: "webDesktop." + id) as? Bool ?? true }

    /// Load web assistants in the background so the list can say whether they're signed in, and they open instantly.
    static func warm(_ list: [AssistantInfo], api: API?) {
        for a in list where a.opensInside {
            guard let p = shared(for: a), p.report == nil else { continue }
            let id = a.id
            p.report = { line in Task { let _: [String: Bool]? = try? await api?.post("/api/assistants/\(id)/weblog", ["line": line]) } }
        }
    }

    static func shared(for a: AssistantInfo) -> WebPage? {
        guard let s = a.url, let u = URL(string: s) else { return nil }
        if let p = pages[a.id], p.start == u { return p }
        let p = WebPage(id: a.id, start: u)
        pages[a.id] = p
        return p
    }

    init(id: String, start: URL) {
        self.id = id
        self.start = start
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .default()          // sign-ins persist
        c.allowsInlineMediaPlayback = true
        c.mediaTypesRequiringUserActionForPlayback = []
        c.defaultWebpagePreferences.preferredContentMode = .mobile
        // Errors and what's on screen, sent back so a blank page can be explained.
        let probe = """
        (function(){
          function send(k, m){ try { window.webkit.messageHandlers.omni.postMessage(k + ': ' + String(m).slice(0, 300)); } catch(e){} }
          window.addEventListener('error', function(e){ send('error', (e.message || '') + ' @ ' + (e.filename || '') + ':' + (e.lineno || '')); });
          window.addEventListener('unhandledrejection', function(e){ send('rejection', e.reason && (e.reason.message || e.reason)); });
          var ce = console.error; console.error = function(){ send('console', Array.prototype.join.call(arguments, ' ')); ce.apply(console, arguments); };
          function snap(tag){ var b = document.body; send(tag, location.href + ' | title=' + document.title + ' | text(' + (b ? b.innerText.length : 0) + ')=' + (b ? b.innerText.replace(/\\s+/g, ' ').slice(0, 160) : '')); who(); }
          // Once per page: what surrounds the first place the name is shown (tags, sizes, pictures), so the picture
          // finder can be tuned for a site from the Mac's log without seeing the page.
          var dumped = null;
          function dump(l){
            try {
              var lines = [], p = l;
              for (var up = 0; up < 6 && p; up++, p = p.parentElement) {
                var r = p.getBoundingClientRect();
                lines.push(up + ':' + p.tagName + '.' + String(p.className && p.className.baseVal !== undefined ? p.className.baseVal : p.className).slice(0, 40) + ' ' + Math.round(r.width) + 'x' + Math.round(r.height) + '@' + Math.round(r.left) + ',' + Math.round(r.top));
              }
              var top = l; for (var k = 0; k < 4 && top.parentElement; k++) top = top.parentElement;
              var q = top.querySelectorAll('*'), n = 0;
              for (var j = 0; j < q.length && n < 25; j++) {
                var c = q[j], cs = getComputedStyle(c), r2 = c.getBoundingClientRect();
                var isPic = /^(IMG|svg|CANVAS|VIDEO|PICTURE)$/i.test(c.tagName) || cs.backgroundImage !== 'none';
                if (!isPic || r2.width === 0) continue;
                n++;
                lines.push('pic ' + c.tagName + ' ' + Math.round(r2.width) + 'x' + Math.round(r2.height) + '@' + Math.round(r2.left) + ',' + Math.round(r2.top) + ' bg=' + (cs.backgroundImage || '').slice(0, 60) + ' src=' + String(c.currentSrc || c.src || '').slice(0, 80) + ' text=' + (c.textContent || '').trim().slice(0, 10));
              }
              send('whodump', lines.join(' || '));
            } catch (e) { send('dump-error', e.message); }
          }
          // The page's own name (a dot's name is the page title) and the picture next to where that name is shown.
          function who(){
            try {
              var name = (document.title || '').replace(/\\s*[|\\u00b7\\u2013\\u2014-]\\s*(ChatGPT|Claude|OpenAI|Anthropic).*$/i, '').trim();
              var generic = name.length > 32 || /[,!?]/.test(name) || /^(chatgpt|claude|new chat|openai|sign in.*|log in.*|loading.*)?$/i.test(name);
              var out = { name: generic ? '' : name, rect: null, src: null, tag: null, labels: 0, signedOut: false };
              // A visible "Log in" / "Sign up" button means it isn't signed in.
              var btns = document.querySelectorAll('button,a');
              for (var k = 0; k < btns.length; k++) {
                var bt = (btns[k].textContent || '').trim();
                // Counted even when tucked into a closed menu: signed-in pages don't offer to log in.
                if (/^(log ?in|sign ?in|sign up|sign up for free|continue with google|continue with email|get started)$/i.test(bt)) { out.signedOut = true; break; }
              }
              // A sign-in form on screen (email, phone number or password box).
              if (!out.signedOut) {
                var ins = document.querySelectorAll('input');
                for (var m = 0; m < ins.length; m++) {
                  var inp = ins[m], hint = (inp.type + ' ' + (inp.placeholder || '') + ' ' + (inp.getAttribute('aria-label') || '') + ' ' + (inp.name || '') + ' ' + (inp.autocomplete || '')).toLowerCase();
                  if (inp.getBoundingClientRect().width > 0 && /password|email|\\btel\\b|phone|mobile number|username/.test(hint)) { out.signedOut = true; break; }
                }
              }
              if (!generic && document.body) {
                var labels = [], all = document.body.getElementsByTagName('*');
                for (var i = 0; i < all.length && labels.length < 8; i++) {
                  var e = all[i];
                  if (e.children.length === 0 && (e.textContent || '').trim() === name && e.getBoundingClientRect().width > 0) labels.push(e);
                }
                out.labels = labels.length;
                var best = null, bestD = 1e9;
                labels.forEach(function(l){
                  var lr = l.getBoundingClientRect(), p = l;
                  if (lr.top < 0 || lr.left < 0 || lr.bottom > innerHeight || lr.right > innerWidth) return;
                  for (var up = 0; up < 7 && p; up++, p = p.parentElement) {
                    var q = p.querySelectorAll('img,svg,canvas,video,div,span,picture,button');
                    for (var j = 0; j < q.length && j < 80; j++) {
                      var c = q[j]; if (c.contains(l)) continue;
                      var r = c.getBoundingClientRect();
                      if (r.width < 16 || r.width > 160 || Math.abs(r.width - r.height) > Math.max(3, r.width * 0.15)) continue;
                      if (r.top < 0 || r.left < 0 || r.bottom > innerHeight || r.right > innerWidth) continue;
                      var cs = getComputedStyle(c);
                      var pic = /^(IMG|svg|CANVAS|PICTURE|VIDEO)$/i.test(c.tagName) || cs.backgroundImage !== 'none' || c.querySelector('img,svg,canvas,video')
                        || (parseFloat(cs.borderRadius) >= r.width * 0.4 && cs.backgroundColor !== 'rgba(0, 0, 0, 0)');
                      if (!pic) continue;
                      var d = Math.abs((r.top + r.height / 2) - (lr.top + lr.height / 2)) + Math.abs(r.right - lr.left) * 0.5 + up * 20;
                      if (d < bestD) { bestD = d; best = c; }
                    }
                    if (best) break;
                  }
                });
                if (labels.length && dumped !== location.href) { dumped = location.href; dump(labels[0]); }
                if (best) {
                  var br = best.getBoundingClientRect();
                  out.rect = [br.left, br.top, br.width, br.height]; out.tag = best.tagName;
                  var im = best.tagName === 'IMG' ? best : best.querySelector('img');
                  if (im) out.src = im.currentSrc || im.src;
                }
              }
              window.webkit.messageHandlers.omni.postMessage({ who: out });
              // The page's color: its theme color, else the background of <body> or <html>.
              var col = null, metas = document.querySelectorAll('meta[name="theme-color"]');
              for (var t = 0; t < metas.length; t++) { var md = metas[t].getAttribute('media'); if (!md || matchMedia(md).matches) { col = metas[t].getAttribute('content'); break; } }
              var bg = function(e){ var c = e && getComputedStyle(e).backgroundColor; return c && c !== 'rgba(0, 0, 0, 0)' && c !== 'transparent' ? c : null; };
              var body = bg(document.body) || bg(document.documentElement) || bg(document.querySelector('main'));
              window.webkit.messageHandlers.omni.postMessage({ color: body || col || '' });
            } catch (e) { send('who-error', e.message); }
          }
          new MutationObserver(function(){ setTimeout(who, 800); }).observe(document.documentElement, { childList: true, subtree: false });
          document.addEventListener('DOMContentLoaded', function(){ var t = document.querySelector('title'); if (t) new MutationObserver(function(){ setTimeout(who, 800); }).observe(t, { childList: true, characterData: true, subtree: true }); });
          window.addEventListener('load', function(){ setTimeout(function(){ snap('loaded+3s'); }, 3000); setTimeout(function(){ snap('loaded+10s'); }, 10000); });
          var last = location.href; setInterval(function(){ if (location.href !== last) { last = location.href; setTimeout(function(){ snap('route'); }, 2500); } }, 1000);
        })();
        """
        c.userContentController.addUserScript(WKUserScript(source: probe, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web = WKWebView(frame: .zero, configuration: c)
        super.init()
        c.userContentController.add(self, name: "omni")
        web.customUserAgent = desktop ? Self.desktopUA : Self.phoneUA
        web.allowsBackForwardNavigationGestures = true
        web.isInspectable = true
        web.isOpaque = false
        web.backgroundColor = .systemBackground
        web.scrollView.contentInsetAdjustmentBehavior = .automatic
        web.scrollView.keyboardDismissMode = .interactive
        web.navigationDelegate = self
        web.uiDelegate = self
        web.frame = container.bounds
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.backgroundColor = .systemBackground
        container.addSubview(web)
        if let h = UserDefaults.standard.string(forKey: "webColor." + id), let c = UIColor(css: h) {
            pageColor = c; web.underPageBackgroundColor = c; web.backgroundColor = c; container.backgroundColor = c
        }
        whoName = WebStatus.shared.names[id]
        whoIconFor = UserDefaults.standard.string(forKey: "webWhoIcon." + id)
        if whoIconFor == whoName, let d = try? Data(contentsOf: iconFile) { whoIcon = UIImage(data: d) }
        web.load(URLRequest(url: start))
    }

    private func setColor(_ c: UIColor) {
        if let p = pageColor, p.isClose(to: c) { return }
        pageColor = c
        web.underPageBackgroundColor = c
        web.backgroundColor = c
        container.backgroundColor = c
        UserDefaults.standard.set(c.cssHex, forKey: "webColor." + id)
        onColor?(c)
    }

    private var iconFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("webwho-\(id).png")
    }

    /// The page told us its name and where its picture is.
    private func gotWho(_ w: [String: Any]) {
        let name = (w["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let out = w["signedOut"] as? Bool ?? false
        // A sign-in step that timed out or was cut off can't be finished; start the sign-in again.
        if let u = web.url, isSignInPage(u), let n = name?.lowercased(), n.contains("session ended") || n.contains("session expired") {
            if restartAt.map({ Date().timeIntervalSince($0) > 20 }) ?? true {
                restartAt = Date()
                log("sign-in session ended; starting over")
                home()
            }
            return
        }
        judge(signedOut: out)
        log("who: out=\(out) name=\(name ?? "-") labels=\(w["labels"] ?? 0) tag=\(w["tag"] ?? "-") rect=\(w["rect"] ?? "-") src=\(String(describing: w["src"] ?? "-").prefix(120))")
        // A signed-out page's title is a welcome headline, not the dot's name.
        // Only a dot's page names its assistant; elsewhere the title is just the current conversation.
        guard let name, !out, WebStatus.shared.ready[id] != false, start.path.lowercased().contains("dots") else { return }
        if name != whoName {
            whoName = name
            WebStatus.shared.setName(id, name)
            if whoIconFor != name { whoIcon = nil }
            onWho?(whoName, whoIcon)
        }
        Task { await fetchIcon(name, w) }
    }

    private func fetchIcon(_ name: String, _ w: [String: Any]) async {
        var img: UIImage?
        // A real image: download it with the page's sign-in cookies.
        if let src = w["src"] as? String, let u = URL(string: src) {
            if src.hasPrefix("data:"), let d = try? Data(contentsOf: u) { img = UIImage(data: d) }
            else if u.scheme?.hasPrefix("http") == true {
                var r = URLRequest(url: u, timeoutInterval: 15)
                let cookies = await web.configuration.websiteDataStore.httpCookieStore.allCookies()
                HTTPCookie.requestHeaderFields(with: cookies.filter { u.host?.hasSuffix($0.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))) == true })
                    .forEach { r.setValue($1, forHTTPHeaderField: $0) }
                r.setValue(web.customUserAgent, forHTTPHeaderField: "User-Agent")
                if let (d, _) = try? await URLSession.shared.data(for: r) { img = UIImage(data: d) }
            }
        }
        // Anything else (an emoji, a drawing): take a picture of that spot on the page.
        if img == nil, let rc = w["rect"] as? [Double], rc.count == 4, rc[1] >= 0, rc[1] + rc[3] <= Double(web.bounds.height) {
            let c = WKSnapshotConfiguration()
            c.rect = CGRect(x: rc[0], y: rc[1], width: rc[2], height: rc[3])
            c.snapshotWidth = NSNumber(value: 96)
            img = try? await web.takeSnapshot(configuration: c)
        }
        guard let img, name == whoName else { return }
        whoIcon = img
        whoIconFor = name
        UserDefaults.standard.set(name, forKey: "webWhoIcon." + id)
        try? img.pngData()?.write(to: iconFile, options: .atomic)
        onWho?(whoName, whoIcon)
    }

    func home() { web.load(URLRequest(url: start)) }

    /// Forgets this site's sign-in (cookies and stored data for its domain and its sign-in domain), then
    /// reloads every assistant page on that site so each shows its sign-in.
    func signOut() async {
        let base = Self.baseDomain(start.host ?? "")
        var domains: Set<String> = [base]
        if base == "chatgpt.com" { domains.insert("openai.com") }
        if base == "claude.ai" { domains.insert("anthropic.com") }
        let store = web.configuration.websiteDataStore
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        let mine = records.filter { r in domains.contains { r.displayName == $0 || r.displayName.hasSuffix("." + $0) } }
        await store.removeData(ofTypes: types, for: mine)
        log("signed out of \(domains.sorted().joined(separator: ", ")) (\(mine.count) records)")
        for p in Self.pages.values where Self.baseDomain(p.start.host ?? "") == base {
            p.whoName = nil; p.whoIcon = nil; p.whoIconFor = nil
            try? FileManager.default.removeItem(at: p.iconFile)
            UserDefaults.standard.removeObject(forKey: "webWhoIcon." + p.id)
            WebStatus.shared.clear(p.id)
            p.onWho?(nil, nil)
            p.signingIn = false
            p.home()
        }
    }

    static func baseDomain(_ host: String) -> String {
        let parts = host.lowercased().split(separator: ".")
        return parts.suffix(2).joined(separator: ".")
    }

    func setDesktop(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "webDesktop." + id)
        web.customUserAgent = on ? Self.desktopUA : Self.phoneUA
        log("mode: " + (on ? "desktop" : "phone"))
        web.reload()
    }

    private func log(_ s: String) { report?(s) }

    func userContentController(_ uc: WKUserContentController, didReceive message: WKScriptMessage) {
        if let s = message.body as? String { log(s) }
        else if message.frameInfo.webView === web, let d = message.body as? [String: Any] {
            if let w = d["who"] as? [String: Any] { gotWho(w) }
            if let c = d["color"] as? String, let col = UIColor(css: c) { setColor(col) }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        log("finished: \(webView.url?.absoluteString ?? "?")")
        guard webView === web else { return }
        judge(signedOut: false, finalOnly: true)
        afterSignIn()
    }

    /// Went through a sign-in page since the assistant last showed.
    private var signingIn = false
    private var restartAt: Date?

    private func isSignInPage(_ u: URL) -> Bool {
        let host = u.host?.lowercased() ?? "", path = u.path.lowercased()
        return host.hasPrefix("auth.") || host.contains("accounts.google") || host.contains("appleid.apple")
            || ["/login", "/signin", "/sign-in", "/log-in", "/auth"].contains { path.hasPrefix($0) }
    }

    /// Sign-ins often finish on the site's home page (plain ChatGPT) instead of the assistant: go on to it.
    private func afterSignIn() {
        guard let u = web.url else { return }
        if isSignInPage(u) { signingIn = true; return }
        guard signingIn else { return }
        let home = start.host?.lowercased() ?? "", host = u.host?.lowercased() ?? ""
        guard host == home || host.hasSuffix("." + home) else { return }
        signingIn = false
        if start.path.count > 1, !u.path.lowercased().hasPrefix(start.path.lowercased()) {
            log("signed in; going on to \(start.absoluteString)")
            self.home()
        }
    }

    /// Signed in and on the assistant's own page → "Connected" in the Assistants list.
    private func judge(signedOut: Bool, finalOnly: Bool = false) {
        guard let u = web.url, let host = u.host?.lowercased() else { return }
        let path = u.path.lowercased()
        let signIn = signedOut || host.contains("accounts.google") || host.contains("appleid.apple") || host.hasPrefix("auth.")
            || ["/login", "/signin", "/sign-in", "/log-in", "/auth"].contains { path.hasPrefix($0) }
        if signIn { WebStatus.shared.setReady(id, false); return }
        // A page that merely finished loading may still show a "Log in" button a moment later; the page check decides.
        if finalOnly { return }
        let home = start.host?.lowercased() ?? ""
        if host == home || host.hasSuffix("." + home), start.path.count <= 1 || path.hasPrefix(start.path.lowercased()) {
            WebStatus.shared.setReady(id, true)
        }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { log("failed: \(error.localizedDescription)") }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        log("failed to load: \(error.localizedDescription) \(webView.url?.absoluteString ?? "")")
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { log("page crashed; reloading"); webView.reload() }

    // Links that aren't web pages (mail, phone, App Store, other apps) go to the system.
    /// .allow without trying to open an installed app for the link (WebKit's "allow without app link" policy).
    static let stayInside = WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2) ?? .allow

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let u = action.request.url, let scheme = u.scheme?.lowercased() else { return Self.stayInside }
        // Web addresses stay in Omni. Plain .allow lets iOS hand chatgpt.com / claude.ai links to their own apps
        // when those are installed, which cuts a sign-in off halfway ("Session ended" after the code step).
        if ["http", "https", "about", "blob", "data"].contains(scheme) { return Self.stayInside }
        log("handed to the system: \(u.absoluteString.prefix(120))")
        // Only leave Omni when you tapped something; pages that try to bounce into their own app are ignored.
        if action.navigationType == .linkActivated { await UIApplication.shared.open(u) }
        return .cancel
    }

    // Sign-in pop-ups (Google, Apple) must be real windows: they hand the sign-in back to the page that opened
    // them and then close themselves. Loading them in the same view strands them on a blank page.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let pop = WKWebView(frame: .zero, configuration: configuration)
        pop.customUserAgent = web.customUserAgent
        pop.navigationDelegate = self
        pop.uiDelegate = self
        pop.isInspectable = true
        pop.allowsBackForwardNavigationGestures = true

        let wrap = UIView(frame: container.bounds)
        wrap.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        wrap.backgroundColor = .systemBackground
        let bar = UIView()
        bar.backgroundColor = .secondarySystemBackground
        let title = UILabel()
        title.text = "Sign in"
        title.font = .preferredFont(forTextStyle: .headline)
        var cfg = UIButton.Configuration.plain()
        cfg.title = "Close"
        let close = UIButton(configuration: cfg, primaryAction: UIAction { [weak self, weak pop] _ in
            if let pop { self?.closePopup(pop) }
        })
        for v in [bar, title, close, pop] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false }
        wrap.addSubview(bar); bar.addSubview(title); bar.addSubview(close); wrap.addSubview(pop)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: wrap.safeAreaLayoutGuide.topAnchor), bar.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: wrap.trailingAnchor), bar.heightAnchor.constraint(equalToConstant: 44),
            title.centerXAnchor.constraint(equalTo: bar.centerXAnchor), title.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            close.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8), close.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            pop.topAnchor.constraint(equalTo: bar.bottomAnchor), pop.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
            pop.trailingAnchor.constraint(equalTo: wrap.trailingAnchor), pop.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
        ])
        wrap.alpha = 0
        container.addSubview(wrap)
        UIView.animate(withDuration: 0.2) { wrap.alpha = 1 }
        popups.append((pop, wrap))
        log("popup opened: \(action.request.url?.absoluteString.prefix(120) ?? "?")")
        return pop
    }

    func webViewDidClose(_ webView: WKWebView) {
        log("popup closed itself")
        closePopup(webView)
    }

    private func closePopup(_ pop: WKWebView) {
        guard let i = popups.firstIndex(where: { $0.web === pop }) else { return }
        let wrap = popups.remove(at: i).wrap
        UIView.animate(withDuration: 0.2, animations: { wrap.alpha = 0 }) { _ in wrap.removeFromSuperview() }
        // The page usually notices the sign-in by itself; if it's still on a sign-in page, reload where it was headed.
        Task {
            try? await Task.sleep(for: .seconds(2))
            if let u = web.url, u.host?.contains("accounts.google") == true || u.path.contains("login") {
                log("still on sign-in after popup; going to start")
                home()
            }
        }
    }
}

private struct WebViewBox: UIViewRepresentable {
    let page: WebPage
    func makeUIView(context: Context) -> UIView { page.container }
    func updateUIView(_ v: UIView, context: Context) {}
}

/// Name and sign-in state of each web assistant, for the Assistants list. Saved between launches.
@Observable @MainActor final class WebStatus {
    static let shared = WebStatus()
    private(set) var names: [String: String] = [:]
    private(set) var ready: [String: Bool] = [:]
    init() {
        let d = UserDefaults.standard
        for (k, v) in d.dictionaryRepresentation() {
            if k.hasPrefix("webWho."), let s = v as? String { names[String(k.dropFirst(7))] = s }
            if k.hasPrefix("webReady."), let b = v as? Bool { ready[String(k.dropFirst(9))] = b }
        }
    }
    func setName(_ id: String, _ n: String) {
        guard names[id] != n else { return }
        names[id] = n; UserDefaults.standard.set(n, forKey: "webWho." + id)
    }
    func clear(_ id: String) {
        names[id] = nil; ready[id] = false
        UserDefaults.standard.removeObject(forKey: "webWho." + id)
        UserDefaults.standard.set(false, forKey: "webReady." + id)
    }
    func setReady(_ id: String, _ r: Bool) {
        guard ready[id] != r else { return }
        ready[id] = r; UserDefaults.standard.set(r, forKey: "webReady." + id)
    }
}

extension UIColor {
    /// "rgb(30, 31, 34)", "rgba(…)", "#1e1f22" or "#fff".
    convenience init?(css: String) {
        let s = css.trimmingCharacters(in: .whitespaces).lowercased()
        if s.hasPrefix("rgb") {
            let n = s.components(separatedBy: CharacterSet(charactersIn: "0123456789.").inverted).compactMap(Double.init)
            guard n.count >= 3 else { return nil }
            if n.count >= 4, n[3] < 0.5 { return nil }
            self.init(red: n[0] / 255, green: n[1] / 255, blue: n[2] / 255, alpha: 1); return
        }
        guard s.hasPrefix("#") else { return nil }
        var h = String(s.dropFirst())
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count >= 6, let v = UInt32(h.prefix(6), radix: 16) else { return nil }
        self.init(red: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }
    var cssHex: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02x%02x%02x", Int(r * 255), Int(g * 255), Int(b * 255))
    }
    func isClose(to o: UIColor) -> Bool { cssHex == o.cssHex }
}
