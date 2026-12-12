import SwiftUI
import UIKit
import SwiftTerm

/// A Terminal tab: one shell on the Mac, and its screen here. SwiftTerm draws it, the Mac runs it. The screen is kept
/// while the tab is, so going to another tab or chat and back changes nothing in it.
@Observable @MainActor
final class PanelTerminal {
    /// The shell's id on the Mac, once it has one.
    private(set) var id: String?
    private(set) var session: TerminalSession?
    private(set) var error: String?
    @ObservationIgnored let controller = TerminalController()
    @ObservationIgnored private weak var app: AppModel?
    private let folder: String
    private static let shells: Set<String> = ["zsh", "bash", "sh", "fish", "login", "-zsh", "-bash"]

    init(app: AppModel, folder: String, id: String? = nil) {
        self.app = app
        self.folder = folder
        self.id = id
    }

    /// The program in front, or just "Terminal" while it's the shell itself.
    var title: String {
        guard let c = session?.command, !c.isEmpty, !Self.shells.contains(c) else { return "Terminal" }
        return c
    }
    /// Closing it would end something that's running.
    var busy: Bool {
        guard let s = session, !s.isEnded, let c = s.command, !c.isEmpty else { return false }
        return !Self.shells.contains(c)
    }

    /// Starts a new shell on the Mac in the tab's folder.
    func create() {
        error = nil
        id = nil
        session = nil
        Task {
            do {
                guard let app else { return }
                id = try await app.newTerminal(in: folder)
                attach()
                app.panel.save()
            } catch { self.error = error.localizedDescription }
        }
    }

    /// Joins the shell, or picks it up again with its scrollback.
    func attach() {
        guard let id, let app else { return }
        if session == nil, let s = app.terminalSession(id) {
            controller.join(s)
            session = s
        }
        session?.connect()
    }

    func resume() { if session != nil { attach() } }
    func pause() { session?.disconnect() }

    func close() async {
        controller.end()
        if let id { await app?.closeTerminal(id) }
    }
}

struct PanelTerminalView: View {
    let terminal: PanelTerminal
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            if let e = terminal.error {
                PanelMessage(icon: "terminal", title: "Couldn't open a terminal", text: e, button: "Try Again") { terminal.create() }
            } else if let s = terminal.session {
                TerminalSurface(controller: terminal.controller, ended: s.isEnded)
                    .padding(.leading, 12)
                    .padding(.trailing, 4)
                    .padding(.top, 2)
                    .opacity(s.phase == .connecting ? 0 : 1)
                    .safeAreaInset(edge: .bottom, spacing: 0) { status(s) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SwiftUI.Color(uiColor: TerminalTheme.background(scheme)))
        .onAppear { terminal.attach(); terminal.controller.focus() }
    }

    /// Only when there's something to say: the connection dropped, or the shell is gone.
    @ViewBuilder private func status(_ s: TerminalSession) -> some View {
        switch s.phase {
        case .reconnecting:
            HStack(spacing: 8) { Spinner(size: 12); Text("Reconnecting…"); Spacer() }
                .font(.footnote).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.vertical, 8)
        case .ended(let why):
            HStack(spacing: 12) {
                Text(why).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 8)
                Button("New Terminal") { terminal.create() }.buttonStyle(.bordered).controlSize(.small)
            }
            .font(.footnote)
            .padding(.horizontal, 14).padding(.vertical, 8)
        default: EmptyView()
        }
    }
}

struct TerminalMenuItems: View {
    let terminal: PanelTerminal
    var body: some View {
        let live = terminal.session?.phase == .live
        Button("Paste", systemImage: "doc.on.clipboard") { terminal.controller.paste() }.disabled(!live)
        Button("Clear", systemImage: "eraser") { terminal.session?.send(Data([0x0c])) }
            .keyboardShortcut("k", modifiers: .command).disabled(!live)
        if let f = terminal.session?.folder {
            Button("Copy Folder Path", systemImage: "folder") { UIPasteboard.general.string = f }
        }
        Section("Text Size") {
            Button("Bigger", systemImage: "textformat.size.larger") { terminal.controller.changeFont(by: 1) }
                .keyboardShortcut("+", modifiers: .command)
            Button("Smaller", systemImage: "textformat.size.smaller") { terminal.controller.changeFont(by: -1) }
                .keyboardShortcut("-", modifiers: .command)
        }
    }
}

// MARK: - The terminal itself

/// Holds a view that outlives its place on screen (a terminal, a web page) and keeps it the box's size. It isn't
/// resized until the box has a size, so a terminal never hears of one that isn't real.
final class FillBox: UIView {
    private let inner: UIView
    init(_ inner: UIView) {
        self.inner = inner
        super.init(frame: .zero)
        inner.removeFromSuperview()
        inner.autoresizingMask = []
        addSubview(inner)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func layoutSubviews() {
        super.layoutSubviews()
        if inner.superview === self, bounds.width > 40, bounds.height > 20, inner.frame != bounds { inner.frame = bounds }
    }
}

/// Puts the tab's own SwiftTerm view on screen.
private struct TerminalSurface: UIViewRepresentable {
    let controller: TerminalController
    let ended: Bool
    @Environment(\.colorScheme) private var scheme

    func makeUIView(context: Context) -> UIView {
        FillBox(controller.view)
    }

    func updateUIView(_ box: UIView, context: Context) {
        controller.applyTheme(scheme)
        if ended, controller.view.isFirstResponder { _ = controller.view.resignFirstResponder() }
    }
}

/// Connects SwiftTerm's view to the session: output in, keys and size out, colours, text size and the key row.
@MainActor
final class TerminalController: NSObject {
    /// Made the size it's expected to get, so what arrives before it's shown wraps right; its real one goes to the Mac
    /// once it's laid out (sizeChanged).
    private(set) lazy var view: TerminalView = make()
    weak var session: TerminalSession?
    private var keyRow: TerminalKeyRow?
    private var scheme: ColorScheme?
    private var pinchStart: CGFloat = TerminalSize.current

    private func make() -> TerminalView {
        let view = TerminalView(frame: CGRect(origin: .zero, size: TerminalSize.room()), font: TerminalSize.font())
        view.terminalDelegate = self
        view.focusEffect = nil               // no Mac focus border around it; the cursor shows where typing goes
        view.optionAsMetaKey = true
        view.allowMouseReporting = false     // a drag scrolls back through output instead
        view.getTerminal().changeHistorySize(10_000)
        #if !targetEnvironment(macCatalyst)
        let row = TerminalKeyRow(terminal: view)
        keyRow = row
        view.inputAccessoryView = row
        #endif
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        return view
    }

    func join(_ session: TerminalSession) {
        self.session = session
        view.getTerminal().resetToInitialState()
        if let s = scheme { scheme = nil; applyTheme(s) }
        session.onOutput = { [weak self] data in
            self?.view.feed(byteArray: ArraySlice([UInt8](data)))
        }
        session.onReset = { [weak self] in
            guard let view = self?.view else { return }
            view.getTerminal().resetToInitialState()
            if let s = self?.scheme { self?.scheme = nil; self?.applyTheme(s) }
            // The Mac's idea of the size may be another device's: send this screen's.
            // (One that hasn't been on screen yet has no size of its own to send.)
            let t = view.getTerminal()
            if view.window != nil { self?.session?.resize(cols: t.cols, rows: t.rows) }
        }
    }

    /// Ready to type into straight away, like Terminal.
    func focus() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, view.window != nil else { return }
            _ = view.becomeFirstResponder()
        }
    }

    /// The tab is closing.
    func end() { view.updateUiClosed() }

    func applyTheme(_ scheme: ColorScheme) {
        guard scheme != self.scheme else { return }
        self.scheme = scheme
        let bg = TerminalTheme.background(scheme), fg = TerminalTheme.foreground(scheme)
        view.nativeBackgroundColor = bg
        view.nativeForegroundColor = fg
        view.backgroundColor = bg
        view.layer.backgroundColor = bg.cgColor
        view.caretColor = fg.withAlphaComponent(0.75)
        view.caretTextColor = bg
        view.selectedTextBackgroundColor = UIColor.tintColor.withAlphaComponent(scheme == .dark ? 0.45 : 0.28)
        view.indicatorStyle = scheme == .dark ? .white : .black
        view.installColors(TerminalTheme.palette(scheme))
        view.keyboardAppearance = scheme == .dark ? .dark : .light
        // A keyboard that's already up keeps its old look until it's reloaded (the key row goes with it).
        if view.isFirstResponder { view.reloadInputViews() }
    }

    func paste() {
        view.paste(nil)
    }

    func changeFont(by step: CGFloat) {
        setFont(TerminalSize.current + step)
    }

    private func setFont(_ size: CGFloat) {
        let s = min(max(size.rounded(), TerminalSize.range.lowerBound), TerminalSize.range.upperBound)
        guard s != view.font.pointSize else { return }
        UserDefaults.standard.set(Double(s), forKey: TerminalSize.key)
        view.font = TerminalSize.font(s)
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began: pinchStart = view.font.pointSize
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
        if source.superview != nil { session?.resize(cols: newCols, rows: newRows) }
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
    /// The chat's own grey, so the terminal is part of the page rather than a box on it.
    static func background(_ s: ColorScheme) -> UIColor {
        UIColor.systemBackground.resolvedColor(with: UITraitCollection(userInterfaceStyle: s == .dark ? .dark : .light))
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
