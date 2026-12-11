import WidgetKit
import SwiftUI

struct ChatsEntry: TimelineEntry {
    let date: Date
    let snap: WidgetSnapshot
}

struct ChatsProvider: TimelineProvider {
    func placeholder(in context: Context) -> ChatsEntry { ChatsEntry(date: Date(), snap: WidgetLoader.cached() ?? .sample) }

    /// Used while the widget is being added or resized: answer at once from the last list (never wait on the
    /// network here, or iOS shows a blank, broken-looking widget at the new size). The timeline refreshes it.
    func getSnapshot(in context: Context, completion: @escaping (ChatsEntry) -> Void) {
        if let c = WidgetLoader.cached(), !context.isPreview || !c.chats.isEmpty { completion(ChatsEntry(date: Date(), snap: c)); return }
        if context.isPreview { completion(ChatsEntry(date: Date(), snap: .sample)); return }
        Task { completion(ChatsEntry(date: Date(), snap: await WidgetLoader.load())) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ChatsEntry>) -> Void) {
        Task {
            let snap = await WidgetLoader.load()
            // Check back sooner while something is running. iOS decides the real timing; the app also
            // refreshes the widget whenever a chat starts or stops while it's open.
            let wait: TimeInterval = snap.running + snap.needs > 0 ? 5 * 60 : 15 * 60
            completion(Timeline(entries: [ChatsEntry(date: Date(), snap: snap)], policy: .after(Date().addingTimeInterval(wait))))
        }
    }
}

struct ChatsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "AIRemoteChats", provider: ChatsProvider()) { entry in
            ChatsWidgetEntryView(entry: entry)
                .containerBackground(for: .widget) { Color(.systemBackground) }
                .widgetURL(URL(string: "clauderemote://list"))
        }
        .configurationDisplayName("Chats")
        .description("Chats running on your Mac, then your latest chats. Tap one to open it.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

struct ChatsWidgetEntryView: View {
    let entry: ChatsEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        ChatsWidgetView(snap: entry.snap, compact: family == .systemMedium, small: family == .systemSmall)
            .padding(.horizontal, family == .systemSmall ? 14 : 16)
            .padding(.vertical, family == .systemLarge ? 15 : 12)
    }
}

@main
struct RemoteWidgets: WidgetBundle {
    var body: some Widget {
        ChatsWidget()
        LockScreenWidget()
    }
}

// MARK: - Lock screen

/// Lock-screen widgets: the Omni mark (tap to open Omni), a rectangle with what's running, and a line of text.
struct LockScreenWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "OmniLockScreen", provider: ChatsProvider()) { entry in
            LockScreenView(snap: entry.snap)
                .containerBackground(for: .widget) { Color.clear }
                .widgetURL(URL(string: "clauderemote://list"))
        }
        .configurationDisplayName("Omni")
        .description("Open Omni from the Lock Screen and see what's running.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

