import SwiftUI
import UIKit
import SwiftTerm

/// A shell on the Mac, full screen: SwiftTerm draws it, the Mac runs it. Leaving the screen leaves the shell
/// running there; coming back picks it up again with its scrollback.
struct TerminalScreen: View {
    let id: String
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var controller = TerminalController()
    @State private var session: TerminalSession?
    @State private var confirmClose = false

    var body: some View {
        Group {
            if let session {
                TerminalSurface(session: session, controller: controller)
                    .padding(.leading, 4)
                    .background(SwiftUI.Color(uiColor: TerminalTheme.background(scheme)).ignoresSafeArea())
                    .overlay(alignment: .bottom) { endedBar(session) }
                    .overlay { if session.phase == .connecting { ProgressView() } }
            } else {
                ContentUnavailableView("Not connected", systemImage: "apple.terminal", description: Text("Connect to your Mac first."))
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        #if targetEnvironment(macCatalyst)
        .toolbarBackground(SwiftUI.Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.09, alpha: 1) : UIColor(white: 0.95, alpha: 1) }), for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        #endif
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(title).font(.subheadline.bold()).lineLimit(1)
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
            }
            ToolbarItem(placement: .topBarTrailing) { menu }
        }
        .confirmationDialog("Close this terminal?", isPresented: $confirmClose, titleVisibility: .visible) {
            Button("Close Terminal", role: .destructive) { close() }
        } message: {
            Text("This ends the shell on the Mac and everything running in it.")
        }
        .task {
            if session == nil { session = app.terminalSession(id) }
            session?.connect()
        }
        .onDisappear { session?.disconnect() }
        .onChange(of: scenePhase) { _, p in
            if p == .active { session?.connect() } else if p == .background { session?.disconnect() }
        }
    }

    private var title: String { session?.command ?? app.terminals.first { $0.id == id }?.command ?? "Terminal" }

    private var subtitle: String {
        switch session?.phase {
        case .reconnecting?: return "Reconnecting…"
        case .connecting?: return "Connecting…"
        default: return TerminalInfo.short(session?.folder ?? app.terminals.first { $0.id == id }?.cwd)
        }
    }

    private var menu: some View {
        Menu {
            Button("Paste", systemImage: "doc.on.clipboard") { controller.paste() }
                .disabled(session?.phase != .live)
            Section("Text Size") {
                Button("Bigger", systemImage: "textformat.size.larger") { controller.changeFont(by: 1) }
                    .keyboardShortcut("+", modifiers: .command)
                Button("Smaller", systemImage: "textformat.size.smaller") { controller.changeFont(by: -1) }
                    .keyboardShortcut("-", modifiers: .command)
            }
            Section {
                Button("New Terminal Here", systemImage: "plus") {
                    Task { await app.openTerminal(in: session?.folder) }
                }
                let others = app.terminals.filter { $0.id != id }
                if !others.isEmpty {
                    Menu("Open Terminals", systemImage: "apple.terminal") {
                        ForEach(others) { t in
                            Button { app.showTerminal(t.id) } label: {
                                Text(t.title)
                                Text(t.shortFolder)
                            }
                        }
                    }
                }
            }
            Section {
                Button("Close Terminal", systemImage: "xmark.circle", role: .destructive) { confirmClose = true }
            }
        } label: { Image(systemName: "ellipsis.circle") }
        .accessibilityLabel("Terminal options")
    }

    /// Shown once the shell is gone: why, and what to do next.
    @ViewBuilder private func endedBar(_ session: TerminalSession) -> some View {
        if case .ended(let why) = session.phase {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 16) {
                    Text(why).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    Spacer(minLength: 8)
                    Button("New Terminal") { Task { await app.openTerminal(in: session.folder) } }
                    Button("Done") { leave() }.bold()
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            .background(.bar)
        }
    }

    private func close() {
        Task {
            await app.closeTerminal(id)
            leave()
        }
    }

    private func leave() {
        app.terminalSessions[id] = nil
        if let i = app.path.lastIndex(of: "terminal:" + id) { app.path.remove(at: i) } else { dismiss() }
    }
}

// MARK: - The terminal itself

/// SwiftTerm's terminal view, fed by the session.
struct TerminalSurface: UIViewRepresentable {
    let session: TerminalSession
    let controller: TerminalController
    @Environment(\.colorScheme) private var scheme

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), font: TerminalSize.font())
        controller.attach(view, session: session)
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {
        controller.applyTheme(scheme)
        if case .ended = session.phase, view.isFirstResponder { _ = view.resignFirstResponder() }
    }

    static func dismantleUIView(_ view: TerminalView, coordinator: ()) {
        view.updateUiClosed()
    }
}

/// Connects SwiftTerm's view to the session: output in, keys and size out, colours, text size and the key row.
@MainActor
final class TerminalController: NSObject {
    weak var view: TerminalView?
    weak var session: TerminalSession?
    private var keyRow: TerminalKeyRow?
    private var scheme: ColorScheme?
    private var pinchStart: CGFloat = TerminalSize.current

    func attach(_ view: TerminalView, session: TerminalSession) {
        self.view = view
        self.session = session
        view.terminalDelegate = self
        view.optionAsMetaKey = true
        view.allowMouseReporting = false     // a drag scrolls back through output instead
        view.getTerminal().changeHistorySize(10_000)
        #if !targetEnvironment(macCatalyst)
        let row = TerminalKeyRow(terminal: view)
        keyRow = row
        view.inputAccessoryView = row
        #endif
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        session.onOutput = { [weak view] data in
            view?.feed(byteArray: ArraySlice([UInt8](data)))
        }
        session.onReset = { [weak self, weak view] in
            guard let view else { return }
            view.getTerminal().resetToInitialState()
            if let s = self?.scheme { self?.scheme = nil; self?.applyTheme(s) }
            // The Mac's idea of the size may be another device's: send this screen's.
            let t = view.getTerminal()
            self?.session?.resize(cols: t.cols, rows: t.rows)
        }
        // The size goes to the Mac once SwiftUI has laid the view out (sizeChanged), not this placeholder frame's.
        // The keyboard comes up straight away, like Terminal.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak view] in _ = view?.becomeFirstResponder() }
    }

    func applyTheme(_ scheme: ColorScheme) {
        guard let view, scheme != self.scheme else { return }
        self.scheme = scheme
        let bg = TerminalTheme.background(scheme), fg = TerminalTheme.foreground(scheme)
        view.nativeBackgroundColor = bg
        view.nativeForegroundColor = fg
        view.backgroundColor = bg
        view.layer.backgroundColor = bg.cgColor
        view.caretColor = UIColor.tintColor
        view.selectedTextBackgroundColor = UIColor.tintColor.withAlphaComponent(scheme == .dark ? 0.45 : 0.28)
        view.indicatorStyle = scheme == .dark ? .white : .black
        view.installColors(TerminalTheme.palette(scheme))
        view.keyboardAppearance = scheme == .dark ? .dark : .light
        // A keyboard that's already up keeps its old look until it's reloaded (the key row goes with it).
        if view.isFirstResponder { view.reloadInputViews() }
    }

    func paste() {
        view?.paste(nil)
    }

    func changeFont(by step: CGFloat) {
        setFont(TerminalSize.current + step)
    }

    private func setFont(_ size: CGFloat) {
        let s = min(max(size.rounded(), TerminalSize.range.lowerBound), TerminalSize.range.upperBound)
        guard let view, s != view.font.pointSize else { return }
        UserDefaults.standard.set(Double(s), forKey: TerminalSize.key)
        view.font = TerminalSize.font(s)
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began: pinchStart = view?.font.pointSize ?? TerminalSize.current
        case .changed: setFont(pinchStart * g.scale)
        default: break
        }
    }
}

extension TerminalController: @preconcurrency TerminalViewDelegate {
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        session?.send(Data(data))
        keyRow?.syncControl()
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        session?.resize(cols: newCols, rows: newRows)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        UIApplication.shared.open(url)
    }

    func bell(source: TerminalView) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        if let s = String(data: content, encoding: .utf8) { UIPasteboard.general.string = s }
    }
}

// MARK: - Key row

/// The row above the keyboard: Esc, Tab, Ctrl (stays down for the next key), the characters a shell needs
/// most, the arrows (they repeat while held) and a key to put the keyboard away. Drawn like the keyboard's own keys.
final class TerminalKeyRow: UIInputView, UIInputViewAudioFeedback {
    private weak var terminal: TerminalView?
    private var ctrl: UIButton?
    private var repeatTimer: Timer?

    var enableInputClicksWhenVisible: Bool { true }

    init(terminal: TerminalView) {
        self.terminal = terminal
        super.init(frame: CGRect(x: 0, y: 0, width: 390, height: 48), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        autoresizingMask = [.flexibleWidth]
        build()
        NotificationCenter.default.addObserver(self, selector: #selector(controlWasReset), name: .terminalViewControlModifierReset, object: terminal)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 48) }

    private enum Key { case esc, tab, ctrl, text(String), left, down, up, right, hide }

    private func build() {
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 5
        stack.distribution = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
        ])
        let keys: [(Key, String, Bool)] = [
            (.esc, "esc", true), (.tab, "tab", true), (.ctrl, "ctrl", true),
            (.text("|"), "|", false), (.text("~"), "~", false), (.text("/"), "/", false), (.text("-"), "-", false),
            (.left, "arrow.left", false), (.down, "arrow.down", false), (.up, "arrow.up", false), (.right, "arrow.right", false),
            (.hide, "keyboard.chevron.compact.down", true),
        ]
        var first: UIButton?
        for (key, label, wide) in keys {
            let b = makeKey(key, label: label, function: wide)
            stack.addArrangedSubview(b)
            if let first {
                b.widthAnchor.constraint(equalTo: first.widthAnchor, multiplier: wide ? 1 : 0.78).isActive = true
            } else {
                first = b
            }
            if case .ctrl = key { ctrl = b }
        }
    }

    private func makeKey(_ key: Key, label: String, function: Bool) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.contentInsets = .zero
        let isSymbol = label.contains(".")
        if isSymbol {
            config.image = UIImage(systemName: label, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium))
        } else {
            var t = AttributedString(label)
            t.font = function ? .systemFont(ofSize: 14, weight: .regular) : .monospacedSystemFont(ofSize: 18, weight: .regular)
            config.attributedTitle = t
        }
        config.baseForegroundColor = .label
        let b = UIButton(configuration: config)
        b.layer.cornerRadius = 7
        b.layer.cornerCurve = .continuous
        b.layer.shadowColor = UIColor.black.cgColor
        b.layer.shadowOpacity = 0.3
        b.layer.shadowRadius = 0
        b.layer.shadowOffset = CGSize(width: 0, height: 1)
        b.backgroundColor = Self.keyColor(function: function)
        b.accessibilityLabel = switch key {
        case .esc: "Escape"
        case .tab: "Tab"
        case .ctrl: "Control"
        case .left: "Left arrow"
        case .down: "Down arrow"
        case .up: "Up arrow"
        case .right: "Right arrow"
        case .hide: "Hide keyboard"
        case .text(let s): s
        }
        switch key {
        case .left, .down, .up, .right:
            b.addAction(UIAction { [weak self] _ in self?.startRepeat(key) }, for: .touchDown)
            for e: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel] {
                b.addAction(UIAction { [weak self] _ in self?.stopRepeat() }, for: e)
            }
        default:
            b.addAction(UIAction { [weak self] _ in self?.press(key) }, for: .touchUpInside)
        }
        return b
    }

    /// The keyboard's own key colours: white (light) or grey (dark), and the darker shade for function keys.
    private static func keyColor(function: Bool) -> UIColor {
        UIColor { t in
            let dark = t.userInterfaceStyle == .dark
            if function { return dark ? UIColor(white: 0.27, alpha: 1) : UIColor(red: 0.67, green: 0.69, blue: 0.73, alpha: 1) }
            return dark ? UIColor(white: 0.42, alpha: 1) : .white
        }
    }

    private func press(_ key: Key) {
        guard let terminal else { return }
        UIDevice.current.playInputClick()
        switch key {
        case .esc: terminal.send([0x1b])
        case .tab: terminal.send([0x09])
        case .ctrl:
            terminal.controlModifier.toggle()
            syncControl()
        case .text(let s): terminal.insertText(s)
        case .hide: _ = terminal.resignFirstResponder()
        case .left, .down, .up, .right: arrow(key)
        }
    }

    private func arrow(_ key: Key) {
        guard let terminal else { return }
        let app = terminal.getTerminal().applicationCursor
        switch key {
        case .left: terminal.send(app ? EscapeSequences.moveLeftApp : EscapeSequences.moveLeftNormal)
        case .right: terminal.send(app ? EscapeSequences.moveRightApp : EscapeSequences.moveRightNormal)
        case .up: terminal.send(app ? EscapeSequences.moveUpApp : EscapeSequences.moveUpNormal)
        case .down: terminal.send(app ? EscapeSequences.moveDownApp : EscapeSequences.moveDownNormal)
        default: break
        }
    }

    private func startRepeat(_ key: Key) {
        UIDevice.current.playInputClick()
        arrow(key)
        stopRepeat()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in self?.arrow(key) }
        }
    }

    private func stopRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    /// Ctrl shows as held while the next key is still to come.
    func syncControl() {
        guard let ctrl, let terminal else { return }
        let on = terminal.controlModifier
        ctrl.backgroundColor = on ? UIColor.label : Self.keyColor(function: true)
        ctrl.configuration?.baseForegroundColor = on ? UIColor.systemBackground : UIColor.label
        ctrl.accessibilityValue = on ? "On" : nil
    }

    @objc private func controlWasReset() { syncControl() }
}

// MARK: - Colours

/// The terminal's colours, following the app's light and dark appearance. The 16 ANSI colours are tuned so
/// `ls -G`, git and compiler output stay readable on either background.
enum TerminalTheme {
    static func background(_ s: ColorScheme) -> UIColor {
        #if targetEnvironment(macCatalyst)
        s == .dark ? UIColor(white: 0.11, alpha: 1) : .white
        #else
        s == .dark ? .black : .white
        #endif
    }

    static func foreground(_ s: ColorScheme) -> UIColor {
        s == .dark ? UIColor(white: 0.9, alpha: 1) : UIColor(white: 0.11, alpha: 1)
    }

    static func palette(_ s: ColorScheme) -> [SwiftTerm.Color] {
        let hex: [UInt32] = s == .dark
            ? [0x48484A, 0xFF6B60, 0x5DD36F, 0xE8C26A, 0x5E9EFF, 0xD08CFF, 0x5AC8E0, 0xD1D1D6,
               0x8E8E93, 0xFF8F87, 0x8DE89A, 0xFFDE8A, 0x95BFFF, 0xE2B2FF, 0x8FE2F4, 0xFFFFFF]
            : [0x1C1C1E, 0xC9261E, 0x1E8B3A, 0x8C6A00, 0x0B57D0, 0xA02DA8, 0x0C7C87, 0x8E8E93,
               0x636366, 0xE0453C, 0x2EA44F, 0xAE8600, 0x3478F6, 0xBD4BC4, 0x1596A4, 0xAEAEB2]
        return hex.map { v in
            let c = { (shift: UInt32) -> UInt16 in UInt16((v >> shift) & 0xFF) * 257 }
            return SwiftTerm.Color(red: c(16), green: c(8), blue: c(0))
        }
    }
}
