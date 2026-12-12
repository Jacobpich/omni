import SwiftUI

/// A popular assistant you can add with one tap. Most run as websites inside Omni: add it, sign in once, done.
struct CatalogAssistant: Identifiable {
    let id: String
    let name: String
    let by: String
    let blurb: String
    let url: String
    var icon: String? = nil      // built-in app icon ("codex", "claude"); otherwise the site's own icon
    var desktop = false          // tell the site it's a Mac browser (Dots and Duet only show up that way)
    var agent = false

    static let all: [CatalogAssistant] = [
        .init(id: "dots", name: "Dots", by: "OpenAI · ChatGPT", blurb: "Your proactive dot that works in the background", url: "https://chatgpt.com/dots", icon: "codex", desktop: true, agent: true),
        .init(id: "duet", name: "Claude Duet", by: "Anthropic", blurb: "Claude's proactive agent for your day", url: "https://claude.ai/duet", icon: "claude", desktop: true, agent: true),
        .init(id: "muse", name: "Muse", by: "Meta", blurb: "Personal agent for email, plans and shopping", url: "https://muse.ai", agent: true),
        .init(id: "grokbot", name: "Grok Bot", by: "xAI", blurb: "Agent on its own cloud computer (signs in with Cursor)", url: "https://x.ai/bot", desktop: true, agent: true),
        .init(id: "gemini", name: "Gemini", by: "Google", blurb: "Gemini and its always-on Spark agent", url: "https://gemini.google.com/app", agent: true),
        .init(id: "copilot", name: "Copilot", by: "Microsoft", blurb: "Microsoft's assistant and actions", url: "https://copilot.microsoft.com", agent: true),
        .init(id: "chatgpt", name: "ChatGPT", by: "OpenAI", blurb: "Chat, search, images and voice", url: "https://chatgpt.com"),
        .init(id: "claude", name: "Claude", by: "Anthropic", blurb: "Chat, writing and coding with Claude", url: "https://claude.ai"),
        .init(id: "grok", name: "Grok", by: "xAI", blurb: "Chat with real-time answers from X", url: "https://grok.com"),
        .init(id: "metaai", name: "Meta AI", by: "Meta", blurb: "Meta's chat assistant", url: "https://www.meta.ai"),
        .init(id: "perplexity", name: "Perplexity", by: "Perplexity", blurb: "Answers with sources", url: "https://www.perplexity.ai"),
        .init(id: "lechat", name: "Le Chat", by: "Mistral", blurb: "Mistral's fast assistant", url: "https://chat.mistral.ai/chat"),
        .init(id: "deepseek", name: "DeepSeek", by: "DeepSeek", blurb: "DeepSeek's reasoning chat", url: "https://chat.deepseek.com"),
    ]

    /// Same place, ignoring "www." and a trailing slash.
    static func key(_ url: String?) -> String {
        guard let s = url, let u = URL(string: s), let h = u.host?.lowercased() else { return url ?? "" }
        let host = h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
        var p = u.path.lowercased()
        while p.hasSuffix("/") { p.removeLast() }
        return host + p
    }
}

/// The add / edit screen: popular assistants to switch on or off, plus your own (a local model or a harness).
struct AssistantCatalog: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var busy: String?
    @State private var custom = false
    @State private var error: String?

    private func added(_ c: CatalogAssistant) -> AssistantInfo? {
        let k = CatalogAssistant.key(c.url)
        return app.assistants.first { $0.kind == "link" && CatalogAssistant.key($0.url) == k }
    }
    private var others: [AssistantInfo] {
        let keys = Set(CatalogAssistant.all.map { CatalogAssistant.key($0.url) })
        return app.assistants.filter { !($0.kind == "link" && keys.contains(CatalogAssistant.key($0.url))) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(CatalogAssistant.all.filter(\.agent)) { row($0) }
                } header: { Text("Personal agents") } footer: { Text("Tap one to add it and sign in. It stays signed in inside Omni.") }
                Section("Chat assistants") {
                    ForEach(CatalogAssistant.all.filter { !$0.agent }) { row($0) }
                }
                Section {
                    ForEach(others) { a in
                        HStack(spacing: 12) {
                            AssistantIcon(a: a, size: 38)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(a.name).font(.body.weight(.semibold))
                                Text(a.isAster ? "Forge on your Mac" : a.isChat ? (a.base ?? "Chat endpoint") : (a.url ?? "")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            toggle(on: true, label: "Remove \(a.name)") { Task { await app.deleteAssistant(a) } }
                        }
                    }
                    Button { custom = true } label: { Label("Add your own…", systemImage: "plus.circle") }
                } header: { Text("Your own") } footer: {
                    Text("A local model, a friend's harness, or any other chat endpoint or website.")
                }
            }
            .navigationTitle("Assistants")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $custom) { AssistantEditor(existing: nil).environment(app) }
            .alert("Couldn't add it", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
        }
    }

    private func row(_ c: CatalogAssistant) -> some View {
        let have = added(c)
        return Button {
            // Tap: add it (if needed) and go straight to its page to sign in.
            Task {
                guard let a = await ensure(c) else { return }
                dismiss()
                try? await Task.sleep(for: .milliseconds(350))
                app.path.append("assistant:" + a.id)
            }
        } label: {
            HStack(spacing: 12) {
                CatalogIcon(c: c, size: 38)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(c.name).font(.body.weight(.semibold)).foregroundStyle(.primary)
                        Text(c.by).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(c.blurb).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 6)
                if busy == c.id { ProgressView() }
                else {
                    toggle(on: have != nil, label: have != nil ? "Remove \(c.name)" : "Add \(c.name)") {
                        Task {
                            if let have { await app.deleteAssistant(have) } else { _ = await ensure(c) }
                        }
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("catalog-\(c.id)")
    }

    private func toggle(on: Bool, label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: on ? "checkmark.circle.fill" : "plus.circle")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(on ? Color.active : Color.accentColor)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
        .sensoryFeedback(.selection, trigger: on)
    }

    /// Adds a catalog assistant unless it's already there; returns it.
    private func ensure(_ c: CatalogAssistant) async -> AssistantInfo? {
        if let a = added(c) { return a }
        busy = c.id
        defer { busy = nil }
        var f: [String: Any] = ["name": c.name, "by": c.by, "kind": "link", "url": c.url]
        if let i = c.icon { f["icon"] = i }
        if let e = await app.saveAssistant(f) { error = e; return nil }
        guard let a = added(c) else { return nil }
        // Each site's own preference: Dots and Duet need the Mac browser; others get their phone site.
        if UserDefaults.standard.object(forKey: "webDesktop." + a.id) == nil {
            UserDefaults.standard.set(c.desktop, forKey: "webDesktop." + a.id)
        }
        return a
    }
}

/// A catalog entry's icon: Omni's own Codex/Claude icons, or the website's icon.
struct CatalogIcon: View {
    let c: CatalogAssistant
    var size: CGFloat = 38
    var body: some View {
        if let i = c.icon { AppIcon(app: i, size: size) }
        else { SiteIcon(domain: URL(string: c.url)?.host ?? "", name: c.name, size: size) }
    }
}

/// A website's icon on a rounded tile. Transparent favicons sit on white so they're easy to see on dark backgrounds.
struct SiteIcon: View {
    let domain: String
    let name: String
    var size: CGFloat = 46
    @State private var img: UIImage?

    init(domain: String, name: String, size: CGFloat = 46) {
        self.domain = domain; self.name = name; self.size = size
        _img = State(initialValue: IconCache.shared.memory("site-" + domain))   // no flash of its first letter
    }

    var body: some View {
        let r = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        Group {
            if let img {
                if img.hasClearCorner {
                    Image(uiImage: img).resizable().interpolation(.high).scaledToFit()
                        .padding(size * 0.16)
                        .frame(width: size, height: size)
                        .background(Color.white, in: r)
                } else {
                    Image(uiImage: img).resizable().interpolation(.high).scaledToFill()
                        .frame(width: size, height: size)
                        .clipShape(r)
                }
            } else {
                Text(name.prefix(1))
                    .font(.system(size: size * 0.45, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Color.gray.gradient, in: r)
            }
        }
        .overlay(r.stroke(Color.primary.opacity(0.1), lineWidth: 0.5))
        .task(id: domain) {
            img = IconCache.shared.memory("site-" + domain)
            if img == nil { img = await IconCache.shared.site(domain) }
        }
    }
}

extension UIImage {
    /// True when the top-left pixel is see-through (a favicon rather than a full home-screen icon).
    var hasClearCorner: Bool {
        guard let cg = cgImage else { return false }
        var px: [UInt8] = [0, 0, 0, 0]
        guard let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: -CGFloat(cg.height - 1), width: CGFloat(cg.width), height: CGFloat(cg.height)))
        return px[3] < 200
    }
}
