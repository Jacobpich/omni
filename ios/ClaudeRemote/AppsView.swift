import SwiftUI

/// The app hub: every iPhone app your chats have built on the Mac, newest build of each, one tap to install.
struct AppsView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var phase
    @State private var copied: String?
    @State private var installing: String?
    @State private var selfUpdate = false        // Omni's own update was just requested
    @State private var closeIn: Int?             // seconds until Omni closes so its update can finish
    @State private var showArchived = false

    private var updates: Int { app.hubApps.filter { $0.status == "update" }.count }

    var body: some View {
        List {
            if !app.hubApps.isEmpty {
                summary
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            ForEach(app.hubApps) { a in
                // Tapping anywhere on the app installs its newest build.
                Button { install(a) } label: { AppRow(a: a, iconURL: app.iconURL(a)).contentShape(Rectangle()) }
                    .buttonStyle(RowPressStyle())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                    .swipeActions(edge: .trailing) {
                        Button { Task { await app.archiveApp(a) } } label: { Label("Archive", systemImage: "archivebox") }.tint(.indigo)
                    }
                    .contextMenu { menu(a) }
            }
            if !app.hubArchived.isEmpty { archivedSection }
            if !app.hubApps.isEmpty {
                Text(app.hubPhone != nil
                     ? "Checked against what's installed on \(app.hubPhone!)."
                     : "“Up to date” is based on builds this iPhone downloaded through Omni. Plug the iPhone into the Mac once (and tap Trust) so the Mac can read exactly what's installed.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 12)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color(.systemBackground))
        .overlay {
            if app.hubApps.isEmpty {
                if let e = app.hubError {
                    ContentUnavailableView("Apps aren't available", systemImage: "square.stack.3d.up.slash", description: Text(e))
                } else if app.hubLoaded {
                    ContentUnavailableView("No apps yet", systemImage: "square.stack.3d.up",
                                           description: Text("When a chat builds an iPhone app on your Mac, it shows up here."))
                } else {
                    ProgressView()
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let copied {
                Text(copied)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .glassCapsule()
                    .padding(.bottom, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .refreshable { await app.loadApps(fresh: true) }
        .task { await app.loadApps() }
        // Back from the install prompt: see whether the download went through.
        .overlay {
            if let n = closeIn {
                ZStack {
                    Color.black.opacity(0.35).ignoresSafeArea()
                    VStack(spacing: 14) {
                        Image(systemName: "arrow.down.app.fill").font(.system(size: 38)).foregroundStyle(Color.accentColor)
                        Text("Updating Omni").font(.headline)
                        Text("Omni will close in \(n) so the new version starts fresh. Open it again once the update finishes.")
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            .contentTransition(.numericText())
                        Button("Stay open") { withAnimation(.snappy) { closeIn = nil } }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("stay-open")
                    }
                    .padding(24)
                    .frame(maxWidth: 320)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                }
                .transition(.opacity)
            }
        }
        .onChange(of: phase) { _, p in
            if p != .active { installing = nil }   // the install prompt took over the screen
            // Back from iOS's "Install?" prompt for Omni itself: close Omni so the new version starts fresh.
            if p == .active, selfUpdate { selfUpdate = false; startClosing() }
        }
    }

    private var summary: some View {
        HStack(spacing: 10) {
            Image(systemName: updates > 0 ? "arrow.down.circle.fill" : "checkmark.circle.fill")
                .font(.title2)
                .foregroundStyle(updates > 0 ? Color.needsYou : Color.active)
            VStack(alignment: .leading, spacing: 1) {
                Text(updates > 0 ? "\(updates) update\(updates == 1 ? "" : "s") ready" : "\(app.hubApps.count) apps")
                    .font(.headline)
                Text("Newest install link first")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 16).padding(.top, 4)
        .listRowInsets(EdgeInsets())
    }

    @ViewBuilder private func menu(_ a: HubApp) -> some View {
        if let page = a.page {
            Button("Copy install link", systemImage: "link") {
                UIPasteboard.general.string = page
                flash("Link copied")
            }
        }
        if a.status == "current" || a.installed?.source == "marked" {
            Button("I don't have this installed", systemImage: "xmark.circle") { Task { await app.markInstalled(a, false) } }
        } else {
            Button("I already have this build", systemImage: "checkmark.circle") { Task { await app.markInstalled(a, true) } }
        }
        Divider()
        Button("Archive", systemImage: "archivebox") { Task { await app.archiveApp(a) } }
        if !a.chats.isEmpty {
            Section("Chats about \(a.name)") {
                ForEach(a.chats, id: \.id) { c in
                    Button(c.title ?? "Chat", systemImage: "bubble.left") {
                        app.mainTab = "chats"
                        app.path = [c.id]
                    }
                }
            }
        }
    }

    /// Apps you archived (or whose chat you deleted), kept so old apps can always be found.
    /// A newer install link from a chat brings one back by itself.
    private var archivedSection: some View {
        Section {
            Button {
                withAnimation(.snappy) { showArchived.toggle() }
            } label: {
                HStack {
                    Text("Archived apps (\(app.hubArchived.count))")
                    Spacer()
                    Image(systemName: "chevron.right").rotationEffect(.degrees(showArchived ? 90 : 0))
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6).padding(.top, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            if showArchived {
                ForEach(app.hubArchived) { a in
                    HStack(spacing: 12) {
                        AppTile(a: a, iconURL: app.iconURL(a), size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(a.name).font(.subheadline.weight(.semibold))
                            Text(a.archived == "chat deleted" ? "Archived because its chat was deleted" : a.versionText)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Unarchive") { Task { await app.archiveApp(a, restore: true) } }
                            .font(.subheadline.weight(.semibold))
                            .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 6)
                    .contentShape(Rectangle())
                    .onTapGesture { install(a) }   // archived apps can still be installed
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                }
            }
        }
    }

    private func install(_ a: HubApp) {
        guard a.installable else { flash(a.note ?? "This build can't go on a phone"); return }
        guard let s = a.install, let url = URL(string: s) else { openPage(a); return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        installing = a.id
        selfUpdate = a.id == Bundle.main.bundleIdentifier
        UIApplication.shared.open(url) { ok in if !ok { selfUpdate = false; openPage(a) } }
        // If iOS's "Install?" prompt doesn't show up, open the app's install page in the browser instead.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if installing == a.id, phase == .active { installing = nil; openPage(a) }
        }
    }

    private func startClosing() {
        withAnimation(.snappy) { closeIn = 3 }
        Task {
            while let n = closeIn, n > 0 {
                try? await Task.sleep(for: .seconds(1))
                guard closeIn != nil else { return }
                withAnimation(.snappy) { closeIn = n - 1 }
            }
            guard closeIn == 0 else { return }
            // Go to the Home Screen (where the update's progress shows), then quit, so the next launch is the new build.
            UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
            try? await Task.sleep(for: .milliseconds(700))
            exit(0)
        }
    }

    private func openPage(_ a: HubApp) {
        guard let page = a.page, let u = URL(string: page) else { flash("The Mac didn't send an install link. Pull down to refresh."); return }
        flash("Opening the install page…")
        UIApplication.shared.open(u)
    }

    private func flash(_ s: String) {
        withAnimation(.snappy) { copied = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { withAnimation(.snappy) { copied = nil } }
    }
}

private struct AppRow: View {
    let a: HubApp
    let iconURL: URL?

    private var status: (String, String, Color) {
        if !a.installable { return ("exclamationmark.triangle.fill", a.note ?? "Can't install on a phone", .red) }
        switch a.status {
        case "current": return ("checkmark.circle.fill", "Up to date", .active)
        case "update":
            let have = a.installed.map { $0.version?.isEmpty == false && $0.version != a.version ? $0.version! : $0.build } ?? "older"
            return ("arrow.down.circle.fill", "Update ready (you have \(have))", .needsYou)
        case "missing": return ("circle.dashed", "Not on this iPhone", .secondary)
        case "newer": return ("checkmark.circle.fill", "Up to date (newer than the Mac's)", .active)
        default: return ("questionmark.circle", "Not installed via Omni", .secondary)
        }
    }

    /// Version, then when a chat last sent its install link (or, if none did, when it was built).
    private var subtitle: String {
        let v = a.version.isEmpty ? "Build \(a.build)" : a.version
        if let d = a.linkDate { return "\(v) · link sent \(ago(d))" }
        return "\(v) · built \(ago(a.builtDate))"
    }

    /// "just now", "10m ago", "3h ago", "2d ago".
    private func ago(_ d: Date) -> String {
        let s = max(0, Date().timeIntervalSince(d))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(Int(s / 60))m ago" }
        if s < 86400 { return "\(Int(s / 3600))h ago" }
        return "\(Int(s / 86400))d ago"
    }

    private var buttonTitle: String {
        switch a.status {
        case "current", "newer": "Reinstall"
        case "update": "Update"
        default: "Install"
        }
    }

    var body: some View {
        HStack(spacing: 14) {
            AppTile(a: a, iconURL: iconURL, size: 58)

            VStack(alignment: .leading, spacing: 3) {
                Text(a.name).font(.body.weight(.semibold)).lineLimit(1)
                Text(subtitle)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                let (icon, text, color) = status
                Label(text, systemImage: icon)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(color)
                    .labelStyle(TightLabel())
                    .lineLimit(1)
                if a.installable, a.expiresSoon, let e = a.expires {
                    Label("Signing ends \(Date(timeIntervalSince1970: e / 1000).formatted(date: .abbreviated, time: .omitted))", systemImage: "clock")
                        .font(.caption2).foregroundStyle(.orange).labelStyle(TightLabel())
                }
            }
            Spacer(minLength: 6)
            if a.installable {
                Text(buttonTitle)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(a.status == "current" || a.status == "newer" ? Color.primary : .white)
                    .padding(.horizontal, 16).padding(.vertical, 7)
                    .background(a.status == "current" || a.status == "newer" ? Color(.tertiarySystemFill) : Color.blue, in: Capsule())
                    .accessibilityLabel("\(buttonTitle) \(a.name)")
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 6)
    }
}

private struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon; configuration.title }
    }
}

/// An app's icon, or its first letter on a gradient when the build has none.
private struct AppTile: View {
    let a: HubApp
    let iconURL: URL?
    var size: CGFloat = 58
    @Environment(AppModel.self) private var app
    @State private var image: UIImage?
    /// Icons are saved per build, so a new build's icon replaces the old one.
    private var key: String { a.id + "-" + a.build }

    /// Same color every launch (Swift string hashes change per launch).
    private var hue: Double { Double(a.id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff } % 360) / 360 }

    var body: some View {
        let r = size * 0.233
        Group {
            if let img = image ?? IconCache.shared.memory(key) {
                Image(uiImage: img).resizable().interpolation(.high).scaledToFill()
            } else {
                Text(a.name.prefix(1))
                    .font(.system(size: size * 0.45, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(LinearGradient(colors: [Color(hue: hue, saturation: 0.55, brightness: 0.75), Color(hue: hue, saturation: 0.7, brightness: 0.45)],
                                               startPoint: .top, endPoint: .bottom))
            }
        }
        .task(id: key) {
            guard let iconURL, image == nil else { return }
            image = await IconCache.shared.image(key, iconURL, token: app.api?.token)
        }
        .frame(width: size, height: size)
        .background(Color(.tertiarySystemFill))
        .clipShape(RoundedRectangle(cornerRadius: r, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: r, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
    }
}
