import SwiftUI

extension Color {
    /// Your own messages: a slate-navy bubble (like the Claude app's) that stands apart from the replies,
    /// which sit as plain text on the black background.
    static let userBubble = Color(UIColor { t in
        t.userInterfaceStyle == .dark ? UIColor(red: 0.125, green: 0.153, blue: 0.212, alpha: 1)
                                      : UIColor(red: 0.886, green: 0.918, blue: 0.965, alpha: 1)
    })

    /// One color per app, for small status touches.
    static func app(_ id: String) -> Color {
        switch id {
        case "codex": Color(red: 0.42, green: 0.48, blue: 1.0)
        case "forge": Color(red: 0.96, green: 0.65, blue: 0.14)
        case let a where a.hasPrefix("claude-"): Color(red: 0.30, green: 0.62, blue: 0.58)   // a second Claude account
        default: Color(red: 0.85, green: 0.47, blue: 0.34)
        }
    }
}

/// The app's own icon (Claude, Codex, Forge), or a grid for "all". With more than one Claude account on the
/// Mac, each Claude icon carries its account's first letter ("P", "W") so the tabs tell them apart.
struct AppIcon: View {
    let app: String
    var size: CGFloat = 24
    /// Off for things that only borrow an app's look (an assistant shown with Claude's icon).
    var showsAccount = true

    var body: some View {
        Group {
            if appIds.contains(app) || isClaudeApp(app) {
                Image(isClaudeApp(app) ? "App-claude" : "App-\(app)")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        if showsAccount && isClaudeApp(app) && AppCatalog.severalClaudes, let letter = appShortName(app).first {
                            Text(String(letter).uppercased())
                                .font(.system(size: max(7, size * 0.36), weight: .heavy))
                                .foregroundStyle(.white)
                                .frame(width: max(10, size * 0.5), height: max(10, size * 0.5))
                                .background(Color.app(app), in: Circle())
                                .overlay(Circle().stroke(Color(.systemBackground), lineWidth: max(1, size * 0.05)))
                                .offset(x: size * 0.14, y: size * 0.14)
                        }
                    }
            } else {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: size * 0.72, weight: .semibold))
                    .frame(width: size, height: size)
            }
        }
        .accessibilityLabel(appIds.contains(app) || isClaudeApp(app) ? appName(app) : "All apps")
    }
}

/// Small colored name tag ("Codex", "Forge").
struct AppTag: View {
    let app: String
    var body: some View {
        HStack(spacing: 4) {
            AppIcon(app: app, size: 14)
            Text(appName(app)).font(.caption2.weight(.semibold))
        }
        .foregroundStyle(.secondary)
    }
}

/// Picks which app's chats the list shows, like an iOS 26 tab bar in a glass capsule: one column per app, all the same
/// width, each with the app's icon and, under it, how much of this week's plan is used. The chosen one sits on a soft
/// highlight. A ring around the icon fills with the week's usage; a small count at its corner shows chats that need
/// you (orange) or are running (blue). Everything stays inside its own column, so nothing runs into a neighbor.
struct AppTabBar: View {
    @Binding var selection: String
    let badge: (String) -> (Int, Color)
    var usage: [String: AppUsage] = [:]
    var ids: [String] = appIds
    @Namespace private var ns

    /// The icon, and the ring around it. Apps without a ring keep the same room so every icon lines up.
    static let iconSide: CGFloat = 26
    static let ringSide: CGFloat = 36

    var body: some View {
        HStack(spacing: 0) {
            ForEach(["all"] + ids, id: \.self) { id in tab(id) }
        }
        // Like the system's bars, this stops growing at the largest standard text size; at the accessibility sizes,
        // holding a tab shows its name and usage large.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private func percent(_ id: String) -> String? {
        usage[id]?.week?.used.map { "\(Int($0.rounded()))%" }
    }

    private func tab(_ id: String) -> some View {
        let on = selection == id
        let used = usage[id]?.week?.used
        return Button {
            withAnimation(.snappy(duration: 0.25)) { selection = id }
        } label: {
            VStack(spacing: 2) {
                icon(id)
                    .frame(width: Self.iconSide, height: Self.iconSide)
                    .saturation(on ? 1 : 0.3)
                    .opacity(on ? 1 : 0.55)
                    .frame(width: Self.ringSide, height: Self.ringSide)
                    .background { if let used { UsageRing(used: used, color: .app(id), on: on) } }
                    .overlay(alignment: .topTrailing) { count(id) }
                // This week's share used. Apps without one keep an empty line, so the icons stay level.
                Text(percent(id) ?? "0%")
                    .font(.caption2.weight(.semibold)).monospacedDigit()
                    .foregroundStyle((used ?? 0) >= 90 ? Color.red : on ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .opacity(used == nil ? 0 : 1)
            }
            .padding(.top, 4).padding(.bottom, 3)
            .frame(maxWidth: .infinity)
            .background {
                if on {
                    Capsule().fill(Color.primary.opacity(0.12))
                        .matchedGeometryEffect(id: "sel", in: ns)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(id == "all" ? "All apps" : appName(id))
        .accessibilityValue(used.map { "\(Int($0.rounded()))% of this week's limit used" } ?? "")
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityShowsLargeContentViewer {
            icon(id)
            Text([id == "all" ? "All apps" : appName(id), percent(id)].compactMap { $0 }.joined(separator: " · "))
        }
    }

    /// Chats that need you (orange) or are running (blue), on the ring's top-right edge.
    @ViewBuilder private func count(_ id: String) -> some View {
        let (n, color) = badge(id)
        if n > 0 {
            Text("\(n)")
                .font(.system(size: 11, weight: .bold)).monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 4).frame(minWidth: 17, minHeight: 17)
                .background(color, in: Capsule())
                .fixedSize()
                .offset(x: 6, y: -3)
                .accessibilityLabel(color == .needsYou ? "\(n) need you" : "\(n) running")
        }
    }

    @ViewBuilder private func icon(_ id: String) -> some View {
        if id == "all" {
            Image("Omni").resizable().interpolation(.high).scaledToFill()
                .frame(width: Self.iconSide, height: Self.iconSide)
                .clipShape(RoundedRectangle(cornerRadius: Self.iconSide * 0.24, style: .continuous))
        } else {
            AppIcon(app: id, size: Self.iconSide)
        }
    }
}

/// A ring around an app icon that fills clockwise from the top with this week's plan usage.
/// Turns red past 90% so a nearly-used-up week stands out.
struct UsageRing: View {
    let used: Double
    let color: Color
    var on = true
    var side: CGFloat = AppTabBar.ringSide
    var lineWidth: CGFloat = 2.5

    var body: some View {
        let f = min(max(used / 100, 0), 1)
        ZStack {
            Circle().stroke(Color.primary.opacity(0.13), lineWidth: lineWidth)
            Circle().trim(from: 0, to: f)
                .stroke(used >= 90 ? Color.red : color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .opacity(on ? 1 : 0.75)
        }
        .frame(width: side, height: side)
        .animation(.easeOut(duration: 0.6), value: f)
        .accessibilityHidden(true)
    }
}

/// Omni's main action button. The accent is near-white in dark mode and near-black in light mode, so the
/// label uses the opposite color (the system's filled style drew white on white in dark mode).
struct FilledButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Color(.systemBackground))
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(Color.primary.opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.3), in: Capsule())
            .contentShape(Capsule())
    }
}

extension ButtonStyle where Self == FilledButtonStyle {
    static var filled: FilledButtonStyle { FilledButtonStyle() }
}

/// Groups glass shapes so they blend and morph together on iOS 26; a plain container before that.
struct GlassGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        if #available(iOS 26.0, *) { GlassEffectContainer(spacing: 10) { content } } else { content }
    }
}

extension View {
    /// A bar floating over the bottom of a scrolling list. On iOS 26 the list softly fades and blurs as it
    /// slides under the bar (like the system tab bar); before that, a plain inset.
    @ViewBuilder func floatingBottomBar<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
        if #available(iOS 26.0, *) {
            self.safeAreaBar(edge: .bottom, spacing: 0, content: bar)
                .scrollEdgeEffectStyle(.soft, for: .bottom)
        } else {
            self.safeAreaInset(edge: .bottom, spacing: 0, content: bar)
        }
    }

    /// Liquid Glass on iOS 26 and later, a frosted material before that.
    @ViewBuilder func glassCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            self.background(.regularMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
        }
    }

    @ViewBuilder func glassCircle() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: Circle())
        } else {
            self.background(.regularMaterial, in: Circle())
                .overlay(Circle().stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
        }
    }
}
