import SwiftUI

/// The home-screen widget's face: chats that need you, then running ones, then the latest chats, newest first.
/// Large: each group sits in its own card under a small label. Medium (`compact`): one short list, the state shown
/// by a dot on each app icon. Every size is laid out from fixed row heights so nothing gets cut off at the bottom.
/// Shared with the app so it can be previewed there (launch argument `-widgetPreview`).
struct ChatsWidgetView: View {
    let snap: WidgetSnapshot
    var compact = false
    var small = false

    static let blue = Color(red: 0.04, green: 0.52, blue: 1.0)
    static let green = Color(red: 0.20, green: 0.78, blue: 0.35)
    static let orange = Color(red: 1.0, green: 0.58, blue: 0.0)

    static func color(_ k: WidgetChat.Kind) -> Color {
        switch k { case .needsYou: orange; case .running: blue; case .active: Color.secondary }
    }

    static func label(_ k: WidgetChat.Kind) -> String {
        switch k { case .needsYou: "Needs you"; case .running: "Running"; case .active: "Chats" }
    }

    // Fixed sizes, so the layout can count exactly how many rows fit.
    private var rowH: CGFloat { compact ? 32 : 36 }
    private var rowGap: CGFloat { compact ? 4 : 2 }
    private let headerH: CGFloat = 22
    private var headerGap: CGFloat { compact ? 6 : 10 }
    private let labelH: CGFloat = 14
    private let cardPad: CGFloat = 8
    private let sectionGap: CGFloat = 8
    private let footerH: CGFloat = 14

    var body: some View {
        GeometryReader { geo in
            if small { smallBody(geo.size.height) }
            else if compact { compactBody(geo.size.height) } else { largeBody(geo.size.height) }
        }
    }

    // MARK: Large

    /// The groups that fit in this height, and how many chats were left out.
    private func layout(_ height: CGFloat) -> (sections: [(WidgetChat.Kind, [WidgetChat])], hidden: Int) {
        var room = height - headerH - headerGap - footerH - 6
        var out: [(WidgetChat.Kind, [WidgetChat])] = [], shown = 0
        for k in [WidgetChat.Kind.needsYou, .running, .active] {
            let all = snap.chats.filter { $0.kind == k }
            guard !all.isEmpty else { continue }
            let overhead = labelH + 4 + cardPad * 2 + (out.isEmpty ? 0 : sectionGap)
            let n = min(all.count, Int((room - overhead + rowGap) / (rowH + rowGap)))
            guard n > 0 else { break }
            out.append((k, Array(all.prefix(n))))
            room -= overhead + CGFloat(n) * rowH + CGFloat(n - 1) * rowGap
            shown += n
        }
        return (out, snap.chats.count - shown)
    }

    private func largeBody(_ height: CGFloat) -> some View {
        let l = layout(height)
        return VStack(alignment: .leading, spacing: 0) {
            header.frame(height: headerH)
            Spacer().frame(height: headerGap)
            if snap.chats.isEmpty {
                empty
            } else {
                VStack(alignment: .leading, spacing: sectionGap) {
                    ForEach(l.sections, id: \.0) { kind, chats in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Circle().fill(Self.color(kind)).frame(width: 6, height: 6)
                                Text(Self.label(kind).uppercased())
                                    .font(.system(size: 10, weight: .bold)).tracking(0.5)
                                    .foregroundStyle(Self.color(kind))
                            }
                            .frame(height: labelH)
                            .padding(.leading, 2)
                            VStack(spacing: rowGap) {
                                ForEach(chats) { c in row(c, badge: false) }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, cardPad)
                            .background(card(kind), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }
                }
                Spacer(minLength: 0)
                footer(hidden: l.hidden).frame(height: footerH)
            }
        }
    }

    private func card(_ k: WidgetChat.Kind) -> Color {
        k == .active ? Color(.secondarySystemBackground) : Self.color(k).opacity(0.14)
    }

    // MARK: Medium

    private func compactBody(_ height: CGFloat) -> some View {
        let n = max(1, Int((height - headerH - headerGap + rowGap) / (rowH + rowGap)))
        let shown = Array(snap.chats.prefix(n))
        return VStack(alignment: .leading, spacing: 0) {
            header.frame(height: headerH)
            Spacer().frame(height: headerGap)
            if snap.chats.isEmpty {
                empty
            } else {
                VStack(spacing: rowGap) {
                    ForEach(shown) { c in row(c, badge: true) }
                }
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: Small

    /// Small: the Omni icon and running count, then as many chat titles as fit. The whole widget opens the list
    /// (iOS doesn't allow separate tap targets in the small size).
    private func smallBody(_ height: CGFloat) -> some View {
        let rowH: CGFloat = 22, gap: CGFloat = 4
        let n = max(1, Int((height - 26 - 10 + gap) / (rowH + gap)))
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image("Omni").resizable().interpolation(.high)
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                Spacer(minLength: 4)
                if snap.needs > 0 { count(snap.needs, .needsYou, "need you") }
                else { count(snap.running, .running, "running") }
            }
            .frame(height: 26)
            Spacer().frame(height: 10)
            if snap.chats.isEmpty {
                Text(snap.error ?? "No chats yet").font(.system(size: 12)).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: gap) {
                    ForEach(snap.chats.prefix(n)) { c in
                        HStack(spacing: 7) {
                            Image("App-\(c.app)").resizable().scaledToFill()
                                .frame(width: 18, height: 18)
                                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .overlay(alignment: .bottomTrailing) {
                                    if c.kind != .active {
                                        Circle().fill(Self.color(c.kind)).frame(width: 7, height: 7)
                                            .padding(1.5).background(Circle().fill(Color(.systemBackground)))
                                            .offset(x: 3, y: 3)
                                    }
                                }
                            Text(c.title)
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                        }
                        .frame(height: rowH)
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: Pieces

    /// "Omni" with its icon, and the counts in words.
    private var header: some View {
        HStack(spacing: 7) {
            Image("Omni").resizable().interpolation(.high)
                .frame(width: 20, height: 20)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            Text("Omni").font(.system(size: 16, weight: .bold))
            Spacer(minLength: 6)
            HStack(spacing: 10) {
                if snap.needs > 0 { count(snap.needs, .needsYou, "need you") }
                if snap.needs == 0 || snap.running > 0 { count(snap.running, .running, "running") }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
    }

    private func count(_ n: Int, _ k: WidgetChat.Kind, _ word: String) -> some View {
        (Text("\(n) ").foregroundStyle(Self.color(k)).fontWeight(.bold) + Text(word).foregroundStyle(.secondary))
            .font(.system(size: 12, weight: .medium))
            .monospacedDigit()
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Image(systemName: snap.error == nil ? "moon.zzz" : "wifi.exclamationmark")
                .font(.title3).foregroundStyle(.secondary)
            Text(snap.error ?? "No chats yet")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ c: WidgetChat, badge: Bool) -> some View {
        Link(destination: chatLink(c.id)) {
            HStack(spacing: 10) {
                Image("App-\(c.app)").resizable().scaledToFill()
                    .frame(width: 26, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        if badge && c.kind != .active {
                            Circle().fill(Self.color(c.kind)).frame(width: 9, height: 9)
                                .padding(2)
                                .background(Circle().fill(Color(.systemBackground)))
                                .offset(x: 4, y: 4)
                        }
                    }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(c.title)
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let d = c.last {
                            Text(short(d)).font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    Text(c.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(c.kind == .needsYou ? Self.orange : Color.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: rowH, maxHeight: rowH, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    private func footer(hidden: Int) -> some View {
        HStack(spacing: 6) {
            if hidden > 0 { Text("+\(hidden) more") }
            if let e = snap.error {
                Label(e, systemImage: "wifi.exclamationmark").labelStyle(.titleAndIcon)
            }
            Spacer()
            Text(snap.fetched.formatted(date: .omitted, time: .shortened))
        }
        .font(.system(size: 11))
        .foregroundStyle(.tertiary)
        .lineLimit(1)
    }

    /// "now", "4m", "2h", "3d".
    private func short(_ d: Date) -> String {
        let s = max(0, snap.fetched.timeIntervalSince(d))
        if s < 60 { return "now" }
        if s < 3600 { return "\(Int(s / 60))m" }
        if s < 86400 { return "\(Int(s / 3600))h" }
        return "\(Int(s / 86400))d"
    }
}
