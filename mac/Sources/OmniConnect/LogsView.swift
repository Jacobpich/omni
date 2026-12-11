import SwiftUI
import AppKit

/// The last ~2000 lines of server output, newest at the bottom.
struct LogsView: View {
    @ObservedObject var server: ServerManager

    var body: some View {
        VStack(spacing: 0) {
            LogText(lines: server.logLines, version: server.logVersion)
            Divider()
            HStack {
                Text("\(server.logLines.count) lines · also saved to server.log").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Copy all") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(server.logLines.joined(separator: "\n"), forType: .string)
                }
                Button("Show log file") { NSWorkspace.shared.activateFileViewerSelecting([Paths.logFile]) }
            }
            .padding(8)
        }
        .frame(minWidth: 560, minHeight: 320)
    }
}

struct LogText: NSViewRepresentable {
    let lines: [String]
    let version: Int

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let tv = scroll.documentView as! NSTextView
        tv.isEditable = false
        tv.isSelectable = true
        tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        tv.textContainerInset = NSSize(width: 6, height: 6)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard context.coordinator.version != version, let tv = scroll.documentView as? NSTextView else { return }
        context.coordinator.version = version
        let atBottom = scroll.verticalScroller.map { $0.floatValue > 0.98 || $0.knobProportion >= 1 } ?? true
        tv.string = lines.joined(separator: "\n")
        if atBottom { tv.scrollToEndOfDocument(nil) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var version = -1 }
}
