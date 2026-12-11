import SwiftUI

/// The way into Terminal from the chat list: a new shell in the last folder used on the Mac (or home), or
/// one of the shells already open there, with the program in front and its folder.
struct TerminalMenuButton<Face: View>: View {
    @Environment(AppModel.self) private var app
    @ViewBuilder let face: Face

    var body: some View {
        if app.terminals.isEmpty {
            Button { Task { await app.openTerminal() } } label: { face }
        } else {
            Menu {
                Button { Task { await app.openTerminal() } } label: {
                    Label("New Terminal", systemImage: "plus")
                    if let f = app.terminalFolder { Text(TerminalInfo.short(f)) }
                }
                Section("Open on the Mac") {
                    ForEach(app.terminals) { t in
                        Button { app.showTerminal(t.id) } label: {
                            Text(t.title)
                            Text(t.shortFolder)
                        }
                    }
                }
            } label: { face }
            .menuIndicator(.hidden)
        }
    }
}

#if targetEnvironment(macCatalyst)
/// Mac sidebar: New Terminal (⌘T), then each terminal open on the Mac, indented under it.
struct MacTerminalRows: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        MacSidebarRow(icon: "apple.terminal", title: "New Terminal", shortcut: "⌘T") {
            Task { await app.openTerminal() }
        }
        .keyboardShortcut("t", modifiers: .command)
        ForEach(app.terminals) { t in
            MacTerminalRow(t: t, on: app.path.last == "terminal:" + t.id) { app.showTerminal(t.id) }
        }
    }
}

private struct MacTerminalRow: View {
    let t: TerminalInfo
    let on: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Color.clear.frame(width: 22, height: 1)
                Text(t.title).fontWeight(on ? .semibold : .regular).lineLimit(1).fixedSize()
                Text(t.shortFolder).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 0)
            }
            .font(.callout)
            .padding(.horizontal, 10).frame(height: 28)
            .background(Color.primary.opacity(on ? 0.1 : hover ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(t.cwd ?? "")
        .accessibilityLabel("\(t.title) in \(t.shortFolder)")
    }
}
#endif
