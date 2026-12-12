import SwiftUI
import WidgetKit

@main
struct ClaudeRemoteApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var app = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .modifier(TerminalErrorAlert())
                .environment(app)
                .tint(Color.accentColor)
                #if targetEnvironment(macCatalyst)
                .onAppear { for t in [0.3, 1.5] { DispatchQueue.main.asyncAfter(deadline: .now() + t) { MacWindow.setup() } } }
                #endif
                .onOpenURL { url in
                    // From the widget: clauderemote://open?id=<chat> opens a chat, clauderemote://list the list.
                    if url.scheme == "clauderemote", url.host == "open",
                       let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value {
                        if app.path != [id] { app.path = [id] }
                    } else if url.scheme == "clauderemote", url.host == "assistant",
                              let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value {
                        app.mainTab = "assistants"
                        app.path = ["assistant:" + id]
                    } else if url.scheme == "clauderemote", url.host == "list" {
                        app.path = []
                    } else if app.pair(with: url.absoluteString) {
                        app.path = []
                    }
                }
        }
        .onChange(of: phase) { _, p in
            if p != .active { app.saveDrafts() }
            switch p {
            case .active: if app.isPaired { app.restart() }
            case .background: app.stop(); WidgetCenter.shared.reloadAllTimelines()
            default: break
            }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var app

    @ViewBuilder private func destination(_ id: String) -> some View {
        if id.hasPrefix("assistant:") {
            let aid = String(id.dropFirst("assistant:".count))
            if let a = app.assistant(aid), a.opensInside { WebAssistantView(a: a).id(id) }
            else { AssistantChatView(id: aid).id(id) }
        } else if id.hasPrefix("terminal:") {
            TerminalScreen(id: String(id.dropFirst("terminal:".count))).id(id)
        } else {
            ChatView(id: id).id(id)
        }
    }

    var body: some View {
        @Bindable var app = app
        if ProcessInfo.processInfo.arguments.contains("-widgetPreview") {
            WidgetPreviewScreen()
        } else if app.isPaired {
            #if targetEnvironment(macCatalyst)
            // Mac: the list on the left, the open chat or assistant on the right.
            NavigationSplitView {
                NavigationStack { SessionListView() }
                    .navigationSplitViewColumnWidth(min: 380, ideal: 420, max: 600)
            } detail: {
                NavigationStack(path: $app.path) {
                    // With no chat open, the right side is a new chat, ready to type into.
                    NewChatView(embedded: true)
                        // Only one chat is ever open on the right, so there's nothing to go back to.
                        .navigationDestination(for: String.self) { id in destination(id).navigationBarBackButtonHidden(true) }
                }
            }
            #else
            NavigationStack(path: $app.path) {
                SessionListView()
                    .navigationDestination(for: String.self) { id in destination(id) }
            }
            #endif
        } else {
            PairView()
        }
    }
}

/// Why a terminal couldn't be opened (Terminal turned off on the Mac, a folder that's gone…).
struct TerminalErrorAlert: ViewModifier {
    @Environment(AppModel.self) private var app
    func body(content: Content) -> some View {
        content.alert("Couldn't open a terminal", isPresented: Binding(get: { app.terminalError != nil }, set: { if !$0 { app.terminalError = nil } })) {
            Button("OK") { app.terminalError = nil }
        } message: { Text(app.terminalError ?? "") }
    }
}


/// Testing: `-widgetPreview` shows the home-screen widget's face at its real sizes, with live data.
private struct WidgetPreviewScreen: View {
    @Environment(AppModel.self) private var app
    @State private var snap: WidgetSnapshot?
    @State private var shared = "checking shared keychain…"

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                Text(shared).font(.footnote.monospaced()).foregroundStyle(.white)
                // Large and medium, at the iPhone Pro Max and regular sizes.
                let large = [CGSize(width: 364, height: 382), CGSize(width: 338, height: 354)]
                let medium = [CGSize(width: 364, height: 170), CGSize(width: 338, height: 158)]
                let small = [CGSize(width: 170, height: 170), CGSize(width: 158, height: 158)]
                let args = ProcessInfo.processInfo.arguments
                if args.contains("-lock"), let snap {
                    HStack(spacing: 16) {
                        LockScreenView(snap: snap, forced: .accessoryCircular).frame(width: 72, height: 72)
                        LockScreenView(snap: snap, forced: .accessoryRectangular).frame(width: 170, height: 72)
                    }
                    .foregroundStyle(.white)
                    .padding(20)
                    .background(Color.black, in: RoundedRectangle(cornerRadius: 22))
                }
                let sizes = args.contains("-small") ? small + medium : args.contains("-medium") ? medium + large : large + medium + small
                ForEach(sizes.indices, id: \.self) { i in
                    let size = sizes[i]
                    let isSmall = size.width < 200
                    let compact = size.height < 200 && !isSmall
                    Group {
                        if let snap { ChatsWidgetView(snap: snap, compact: compact, small: isSmall).padding(.horizontal, isSmall ? 14 : 16).padding(.vertical, compact || isSmall ? 12 : 15) }
                        else { ProgressView() }
                    }
                    .frame(width: size.width, height: size.height)
                    .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                }
            }
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .background(Color(white: 0.25))
        .task {
            snap = await WidgetLoader.load(base: app.baseURL, token: app.token)
            // What the widget itself would see: credentials from the shared Keychain group.
            let viaShared = await WidgetLoader.load()
            shared = "shared keychain: " + (SharedKeychain.get("token") == nil ? "MISSING" : "ok") + ", widget load: \(viaShared.error ?? "ok (\(viaShared.chats.count) chats)")"
        }
    }
}

#if targetEnvironment(macCatalyst)
/// The Mac window: a sensible first size (a list beside a chat), and not smaller than that layout needs.
enum MacWindow {
    static func setup() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.sizeRestrictions?.minimumSize = CGSize(width: 720, height: 520)
            // No "Omni" in the title bar: it's a plain strip in the chat's grey.
            scene.titlebar?.titleVisibility = .hidden
            // Omni's own top bar fills the title bar's strip, so macOS never sees a double-click there:
            // catch it and do what the title bar would.
            for w in scene.windows where !(w.gestureRecognizers ?? []).contains(where: { $0 is TitleBarDoubleClick }) {
                w.addGestureRecognizer(TitleBarDoubleClick())
            }
            // First launch, or a window that came back filling the whole screen: give it a normal size.
            let screen = scene.screen.bounds
            let now = scene.coordinateSpace.bounds.size
            guard !UserDefaults.standard.bool(forKey: "macWindowSized3") || now.width >= screen.width - 40 else { continue }
            UserDefaults.standard.set(true, forKey: "macWindowSized3")
            let size = CGSize(width: min(1440, screen.width - 80), height: min(920, screen.height - 100))
            scene.requestGeometryUpdate(.Mac(systemFrame: CGRect(x: (screen.width - size.width) / 2, y: (screen.height - size.height) / 2,
                                                                 width: size.width, height: size.height)))
        }
    }
}

extension View {
    /// The strip across the top of the chat side: plain, in the chat's own grey, standing in for the Mac title bar
    /// (double-click it to zoom the window).
    func macTitleBar(_ color: Color = Color(.systemBackground)) -> some View {
        self.navigationTitle("")
            // Something in it, or there's no bar at all and the new-chat side has nothing to double-click.
            .toolbar { ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) } }
            .toolbarBackground(color, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
    }
}

/// A double-click on the empty top bar (where the title bar is on other Mac apps) zooms the window,
/// or minimizes it, as System Settings › Desktop & Dock › "Double-click a window's title bar to" says.
final class TitleBarDoubleClick: UITapGestureRecognizer, UIGestureRecognizerDelegate {
    /// The top strip of the window: the traffic lights' row and the bar under it (sheets' bars sit lower).
    static let height: CGFloat = 110
    /// The traffic lights' row.
    static let lights: CGFloat = 40

    init() {
        super.init(target: nil, action: nil)
        addTarget(self, action: #selector(fire))
        numberOfTapsRequired = 2
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let y = touch.location(in: view).y
        guard y <= Self.height else { return false }
        // The traffic lights' row anywhere, and the plain bar under it on the chat side; never a button,
        // and not the sidebar's rows.
        var v = touch.view
        var inBar = false
        while let cur = v {
            if cur is UIControl { return false }
            if cur is UINavigationBar { inBar = true }
            v = cur.superview
        }
        return inBar || y <= Self.lights
    }

    @objc private func fire() { Self.act() }

    private static var lastAct = Date.distantPast

    /// What a double-click on the title bar does.
    static func act() {
        // Two places can notice the same double-click; acting twice would zoom and straight back.
        guard Date().timeIntervalSince(lastAct) > 0.5 else { return }
        lastAct = Date()
        let pref = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleActionOnDoubleClick"] as? String
        if pref == "None" { return }
        // Catalyst has no API for this; the window's AppKit side has, through the shared NSApplication.
        guard let appClass = NSClassFromString("NSApplication") as? NSObject.Type,
              let nsApp = appClass.value(forKey: "sharedApplication") as? NSObject else { return }
        // The window in front; a click can arrive before it has become the key one.
        let visible = (nsApp.value(forKey: "windows") as? [NSObject])?.first { $0.value(forKey: "visible") as? Bool == true }
        guard let window = nsApp.value(forKey: "keyWindow") as? NSObject
                ?? nsApp.value(forKey: "mainWindow") as? NSObject ?? visible else { return }
        let action = pref == "Minimize" ? Selector(("performMiniaturize:")) : Selector(("performZoom:"))
        if window.responds(to: action) { _ = window.perform(action, with: nil) }
    }
}
#endif
