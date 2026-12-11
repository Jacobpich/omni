import SwiftUI
import WidgetKit

/// The woven "O": three arcs, like the app icon, in the Lock Screen's single tint.
struct OmniMark: View {
    var line: CGFloat = 4.5
    var body: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { i in
                Circle()
                    .trim(from: 0.0, to: 0.30)
                    .stroke(style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(Double(i) * 120 - 90))
                    .opacity([1, 0.75, 0.5][i])
            }
        }
    }
}

struct LockScreenView: View {
    let snap: WidgetSnapshot
    @Environment(\.widgetFamily) private var envFamily
    var forced: WidgetFamily? = nil
    private var family: WidgetFamily { forced ?? envFamily }

    private var status: String {
        if snap.needs > 0 { return "\(snap.needs) need\(snap.needs == 1 ? "s" : "") you" }
        if snap.running > 0 { return "\(snap.running) running" }
        return "All quiet"
    }

    var body: some View {
        switch family {
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                OmniMark(line: 6.5).padding(13)
            }
            .widgetAccentable()
            .accessibilityLabel("Omni, \(status)")
        case .accessoryInline:
            Label("Omni · \(status)", systemImage: "circle.circle")
        default:
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    OmniMark(line: 3).frame(width: 15, height: 15)
                    Text("Omni").font(.headline)
                    Spacer(minLength: 0)
                    Text(status).font(.caption.weight(.semibold))
                }
                .widgetAccentable()
                ForEach(snap.chats.prefix(2)) { c in
                    Text((c.kind == .active ? "" : "• ") + c.title)
                        .font(.caption)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
