import SwiftUI
import CoreImage
import Combine

#if targetEnvironment(macCatalyst)
/// The top of the Mac sidebar, laid out like Claude's: New chat, Search, Assistants (or Chats) and Settings as
/// rows, then which app's chats to show, then each app's plan usage. Chats or assistants fill the rest below.
struct MacSidebarHeader: View {
    @Environment(AppModel.self) private var app
    @Binding var search: String
    var searching: FocusState<Bool>.Binding
    @Binding var showNew: Bool
    @Binding var showSettings: Bool
    @Binding var addingAssistant: Bool
    let badge: (String) -> (Int, Color)

    private var onAssistants: Bool { app.mainTab == "assistants" }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if onAssistants {
                MacSidebarRow(icon: "plus", title: "Add an assistant") { addingAssistant = true }
            } else {
                MacSidebarRow(icon: "square.and.pencil", title: "New chat", shortcut: "⌘N") { showNew = true }
                    .keyboardShortcut("n", modifiers: .command)
                searchRow
            }
            MacSidebarRow(icon: onAssistants ? "bubble.left.and.bubble.right" : "sparkles",
                          title: onAssistants ? "Chats" : "Assistants",
                          assistant: onAssistants ? nil : app.defaultAssistant,
                          shortcut: onAssistants ? "⌘1" : "⌘2") {
                withAnimation(.snappy(duration: 0.2)) { app.tapTab(onAssistants ? "chats" : "assistants") }
            }
            MacSidebarRow(icon: app.connected ? "gearshape" : "exclamationmark.icloud", title: "Settings", shortcut: "⌘,") {
                showSettings = true
            }
            .keyboardShortcut(",", modifiers: .command)

            if !onAssistants {
                appRows.padding(.top, 14)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .overlay(alignment: .bottom) { Divider().opacity(0.6) }
        .background {
            // ⌘1 / ⌘2 jump between chats and assistants; ⌘F goes to search.
            Group {
                Button("") { app.mainTab = "chats" }.keyboardShortcut("1", modifiers: .command)
                Button("") { app.tapTab("assistants") }.keyboardShortcut("2", modifiers: .command)
                Button("") { app.mainTab = "chats"; searching.wrappedValue = true }.keyboardShortcut("f", modifiers: .command)
            }
            .opacity(0).accessibilityHidden(true)
        }
        .task { await app.loadUsage() }
    }

    private var searchRow: some View {
        HStack(spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").frame(width: 22).foregroundStyle(.secondary)
                TextField("Search chats", text: $search)
                    .textFieldStyle(.plain)
                    .focused(searching)
                    .autocorrectionDisabled()
                    .onKeyPress(.escape) { search = ""; searching.wrappedValue = false; return .handled }
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel("Clear search")
                } else {
                    Text("⌘F").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .font(.body)
            .padding(.horizontal, 10).frame(height: 34)
            .background(Color.primary.opacity(searching.wrappedValue ? 0.08 : 0.04), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            listMenu
        }
        .padding(.vertical, 2)
    }

    /// Which chats the list shows; also in Settings.
    private var listMenu: some View {
        Menu {
            Picker("Show", selection: Binding(get: { app.listFilter }, set: { app.listFilter = $0 })) {
                Text("Recent chats").tag("all")
                Text("Running or needs you").tag("active")
                Text("Archived chats").tag("archived")
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: app.listFilter == "all" ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                .foregroundStyle(app.listFilter == "all" ? Color.secondary : Color.accentColor)
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .help("Filter chats")
        .accessibilityLabel("Filter chats")
    }

    /// Which app's chats to show, one roomy row each: icon, name, this week's plan usage, and a count of
    /// chats that need you (orange) or are running (blue). Click a row to show only that app's chats.
    private var appRows: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("APPS").font(.caption2.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 10).padding(.bottom, 2)
            ForEach(["all"] + app.appIds, id: \.self) { id in
                let on = app.appFilter == id
                let (n, color) = badge(id)
                let week = app.usage[id]?.week?.used
                Button { withAnimation(.snappy(duration: 0.2)) { app.appFilter = id } } label: {
                    HStack(spacing: 10) {
                        Group {
                            if id == "all" {
                                Image("Omni").resizable().interpolation(.high).scaledToFill()
                                    .frame(width: 18, height: 18)
                                    .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                            } else {
                                AppIcon(app: id, size: 18)
                            }
                        }
                        .frame(width: 22)
                        Text(id == "all" ? "All chats" : appName(id))
                            .fontWeight(on ? .semibold : .regular)
                            .lineLimit(1)
                            .fixedSize()
                        if n > 0 {
                            Text("\(n)").font(.caption2.weight(.bold)).monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5).frame(minHeight: 16)
                                .background(color, in: Capsule())
                        }
                        Spacer(minLength: 12)
                        if let week {
                            UsageBar(used: week, color: .app(id)).frame(width: 70)
                            Text("\(Int(week.rounded()))%")
                                .font(.subheadline.weight(.medium)).monospacedDigit()
                                .foregroundStyle(week >= 90 ? Color.red : Color.secondary)
                                .frame(width: 38, alignment: .trailing)
                        }
                    }
                    .font(.body)
                    .foregroundStyle(on ? Color.primary : Color.primary.opacity(0.8))
                    .padding(.horizontal, 10).frame(height: 34)
                    .background(Color.primary.opacity(on ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(app.usage[id].map(usageHelp) ?? "")
                .accessibilityLabel(id == "all" ? "All chats" : appName(id))
                .accessibilityValue(week.map { "\(Int($0.rounded()))% of this week's limit used" } ?? "")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            usageNote
        }
    }

    /// Under the bars, which are this week's: each app's 5-hour limit (often the one that runs out first), and any
    /// numbers the Mac hasn't been able to read for a while.
    @ViewBuilder private var usageNote: some View {
        let now = app.appIds.compactMap { id in app.usage[id]?.session?.used.map { (appName(id), $0) } }
        let old = app.appIds.compactMap { id in app.usage[id]?.staleMinutes.map { "\(appName(id))'s numbers are \($0 < 120 ? "\($0) min" : "\($0 / 60) h") old" } }
        if !now.isEmpty || !old.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                if !now.isEmpty {
                    now.enumerated().reduce(Text("5-hour limit: ")) { line, x in
                        let (name, used) = x.element
                        return line + Text(x.offset == 0 ? "" : " · ") + Text("\(name) ")
                            + Text("\(Int(used.rounded()))%").foregroundStyle(used >= 90 ? Color.red : used >= 75 ? Color.orange : Color.secondary)
                    }
                    .accessibilityLabel("5-hour limit used: " + now.map { "\($0.0) \(Int($0.1.rounded()))%" }.joined(separator: ", "))
                }
                ForEach(old, id: \.self) { Text($0) }
            }
            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            .padding(.leading, 10).padding(.top, 4)
            .help("The bars above are this week's limit.")
        }
    }

    private func usageHelp(_ u: AppUsage) -> String {
        var parts = u.week?.used.map { ["This week: \(Int($0.rounded()))%"] } ?? []
        if let s = u.session?.used { parts.append("5-hour limit: \(Int(s.rounded()))%") }
        return parts.joined(separator: ", ")
    }
}

/// A thin usage bar that turns red past 90%.
struct UsageBar: View {
    let used: Double
    let color: Color
    var body: some View {
        let f = min(max(used / 100, 0), 1)
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(used >= 90 ? Color.red : color).frame(width: max(f > 0 ? 4 : 0, g.size.width * f))
            }
        }
        .frame(height: 6)
        .animation(.easeOut(duration: 0.5), value: f)
    }
}

/// One sidebar row, like Claude's: an icon, a title, an optional shortcut hint, and a soft highlight on hover.
struct MacSidebarRow: View {
    let icon: String
    let title: String
    /// Shows this assistant's icon instead (the default one).
    var assistant: AssistantInfo? = nil
    var shortcut: String? = nil
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Group {
                    if let assistant { AssistantIcon(a: assistant, size: 20) } else { Image(systemName: icon) }
                }
                .frame(width: 22)
                Text(title)
                Spacer()
                if let shortcut, hover { Text(shortcut).font(.caption).foregroundStyle(.tertiary) }
            }
            .font(.body)
            .padding(.horizontal, 10).frame(height: 34)
            .background(Color.primary.opacity(hover ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// Settings on the host Mac: what your phone or laptop types to sign in, each with a Copy button.
struct HostSignInSection: View {
    @Environment(AppModel.self) private var app
    @State private var info: HostSignIn?
    @State private var loaded = false
    @State private var reveal = false
    @State private var copied: String?
    @State private var newPassword = ""
    @State private var saving = false
    @State private var message: String?
    @State private var openConnections = ProcessInfo.processInfo.arguments.contains("-connections")   // testing

    var body: some View {
        Section {
            NavigationLink {
                ConnectionsView()
            } label: {
                Label("Connections", systemImage: "qrcode")
            }
            if let a = info?.address { copyRow("Mac address", a) }
            if let ip = info?.ip, ip != info?.address { copyRow("Or its Tailscale IP", ip) }
            if let pw = info?.password {
                copyRow("Password", pw, secret: true)
            } else if loaded {
                VStack(alignment: .leading, spacing: 8) {
                    Text(info?.hasPassword == true
                         ? "Omni keeps only a scrambled copy of the current password, so it can't show it yet. It appears here the next time a device signs in with it, or set it again now:"
                         : "No password yet. Choose one for your phone and laptop to sign in with:")
                        .font(.footnote).foregroundStyle(.secondary)
                    HStack {
                        SecureField("Password (6 or more characters)", text: $newPassword)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(save)
                        Button(saving ? "Saving…" : "Save", action: save)
                            .disabled(newPassword.count < 6 || saving)
                    }
                    if let m = message { Text(m).font(.footnote).foregroundStyle(.orange) }
                }
                .padding(.vertical, 4)
            } else {
                ProgressView()
            }
        } header: {
            Text("Sign in from your phone or laptop")
        } footer: {
            Text("This Mac is the host. On another device, open Omni and type this address and password. Both need Tailscale on.")
        }
        .task { await load() }
        .navigationDestination(isPresented: $openConnections) { ConnectionsView() }
    }

    private func load() async {
        info = await app.hostSignIn()
        loaded = true
    }

    private func save() {
        guard newPassword.count >= 6, !saving else { return }
        saving = true; message = nil
        Task {
            if let err = await app.setHostPassword(newPassword) { message = err } else { newPassword = ""; await load() }
            saving = false
        }
    }

    private func copyRow(_ label: String, _ value: String, secret: Bool = false) -> some View {
        HStack(spacing: 10) {
            Text(label)
            Spacer()
            Text(secret && !reveal ? String(repeating: "•", count: max(8, value.count)) : value)
                .font(.body.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(1)
            if secret {
                Button { reveal.toggle() } label: { Image(systemName: reveal ? "eye.slash" : "eye") }
                    .buttonStyle(.borderless)
                    .help(reveal ? "Hide" : "Show")
                    .accessibilityLabel(reveal ? "Hide password" : "Show password")
            }
            Button {
                UIPasteboard.general.string = value
                withAnimation { copied = label }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { withAnimation { if copied == label { copied = nil } } }
            } label: {
                Label(copied == label ? "Copied" : "Copy", systemImage: copied == label ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Copy \(label.lowercased())")
        }
    }
}

/// Adding a phone or laptop with a QR code (or its 6-digit code), and every device signed in to this Mac.
struct ConnectionsView: View {
    @Environment(AppModel.self) private var app
    @State private var pair: (code: String, link: String, expires: Date)?
    @State private var qr: UIImage?
    @State private var devices: [HostDevice] = []
    @State private var failed = false
    @State private var now = Date()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 20) {
                    Group {
                        if let qr {
                            Image(uiImage: qr).interpolation(.none).resizable().scaledToFit()
                                .padding(10).background(.white, in: RoundedRectangle(cornerRadius: 12))
                        } else {
                            RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.06))
                                .overlay { if failed { Image(systemName: "exclamationmark.triangle") } else { ProgressView() } }
                        }
                    }
                    .frame(width: 190, height: 190)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Point the iPhone's camera at this code and tap the Omni link. It signs in right away, no password.")
                        if let p = pair {
                            Text("Or on the phone, tap More ways to connect and enter:").foregroundStyle(.secondary)
                            Text(spaced(p.code)).font(.title2.monospacedDigit().weight(.semibold)).textSelection(.enabled)
                            let left = max(0, Int(p.expires.timeIntervalSince(now)))
                            Text(left > 0 ? "Works once, for \(left / 60):\(String(format: "%02d", left % 60)) more" : "Getting a new code…")
                                .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                        } else if failed {
                            Text("Couldn't get a code from Omni Connect. Is it running?").foregroundStyle(.orange)
                        }
                        Button("New code") { Task { await newCode() } }
                    }
                    .font(.callout)
                }
                .padding(.vertical, 6)
            } header: {
                Text("Add a phone or laptop")
            } footer: {
                Text("The device needs Tailscale on, signed in to the same account as this Mac.")
            }

            Section("Signed in") {
                if devices.isEmpty { Text("No devices yet").foregroundStyle(.secondary) }
                ForEach(devices) { d in
                    let me = d.name == AppModel.signedInDeviceName && d.lastSeen.map { Date().timeIntervalSince($0) < 120 } ?? false
                    HStack(spacing: 12) {
                        Image(systemName: icon(d.name)).font(.title3).frame(width: 28).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(me ? "\(d.name) · this Mac" : d.name)
                            Text(detail(d)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !me {
                            Button("Sign out", role: .destructive) {
                                Task { await app.revokeDevice(d.id); await loadDevices() }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }
        }
        .navigationTitle("Connections")
        .task { await newCode(); await loadDevices() }
        .onReceive(tick) { t in
            now = t
            if let p = pair, t >= p.expires { pair = nil; Task { await newCode() } }
            // A phone that just scanned shows up within a few seconds.
            if Int(t.timeIntervalSince1970) % 4 == 0 { Task { await loadDevices() } }
        }
    }

    private func newCode() async {
        guard let p = await app.newPairCode() else { failed = true; return }
        failed = false
        pair = p
        qr = Self.qrImage(p.link)
    }

    private func loadDevices() async { if let d = await app.hostDevices() { devices = d } }

    private func spaced(_ c: String) -> String {
        c.count == 6 ? String(c.prefix(3)) + " " + String(c.suffix(3)) : c
    }

    private func icon(_ name: String) -> String {
        let n = name.lowercased()
        return n.hasPrefix("mac") ? "laptopcomputer" : n.hasPrefix("ipad") ? "ipad" : "iphone"
    }

    private func detail(_ d: HostDevice) -> String {
        var parts: [String] = []
        if let how = d.how { parts.append(how == "password" ? "Signed in with the password" : "Signed in with a code") }
        if let seen = d.lastSeen {
            parts.append(Date().timeIntervalSince(seen) < 90 ? "active now"
                         : "last seen " + RelativeDateTimeFormatter().localizedString(for: seen, relativeTo: Date()))
        }
        return parts.joined(separator: " · ")
    }

    static func qrImage(_ text: String) -> UIImage? {
        guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        f.setValue(Data(text.utf8), forKey: "inputMessage")
        f.setValue("M", forKey: "inputCorrectionLevel")
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
#endif
