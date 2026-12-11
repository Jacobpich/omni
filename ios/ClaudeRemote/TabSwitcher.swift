import SwiftUI

/// The Chats / Apps / Assistants switch at the top. Press and hold one to make them wiggle, then drag to change the order.
/// Each name gets the same room on both sides, so the gaps match however long the names are; on a narrow phone or
/// with large text the room shrinks before the names do.
struct TabSwitcher: View {
    @Environment(AppModel.self) private var app
    @State private var editing = false
    @State private var dragging: String?
    @State private var dragX: CGFloat = 0
    @State private var shift: CGFloat = 0
    @State private var idle: Task<Void, Never>?
    @State private var hold: Task<Void, Never>?
    @State private var touching = false
    @State private var startedHere = false
    /// Each tab's width as laid out, for dragging.
    @State private var widths: [String: CGFloat] = [:]

    static let names = ["chats": "Chats", "apps": "Apps", "assistants": "Assistants"]
    private let segH: CGFloat = 32

    var body: some View {
        EvenlyPaddedRow(pad: 14, minPad: 8) {
            ForEach(Array(app.tabOrder.enumerated()), id: \.element) { i, t in
                segment(t, i)
            }
        }
        .padding(2)
        .background(Capsule().fill(Color(.tertiarySystemFill)))
        // The bar is only so tall: past the largest standard size the names stop growing, like the system's bars.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .sensoryFeedback(.impact(weight: .medium), trigger: editing) { _, on in on }
        .sensoryFeedback(.selection, trigger: app.tabOrder)
    }

    private func segment(_ t: String, _ i: Int) -> some View {
        let selected = app.mainTab == t
        let lifted = dragging == t
        // A clock that only ticks while rearranging drives the wiggle, so it stops dead when done.
        // It wraps only the look, so the touch handling below isn't rebuilt every frame.
        return TimelineView(.animation(paused: !editing || lifted)) { tl in
            let tilt = sin(tl.date.timeIntervalSinceReferenceDate * 2 * .pi * 4.5 + Double(i) * 1.7) * 2.5
            label(t, selected)
                .rotationEffect(.degrees(editing && !lifted ? tilt : 0))
        }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths[t] = $0 }
            .contentShape(Capsule())
            .scaleEffect(lifted ? 1.08 : 1)
            .offset(x: lifted ? dragX : 0)
            .zIndex(lifted ? 1 : 0)
            .animation(.snappy(duration: 0.2), value: lifted)
            .gesture(touch(t))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.names[t] ?? t)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier("tab-\(t)")
            .accessibilityAction { select(t) }
            .accessibilityAction(named: "Move left") { move(t, by: -1) }
            .accessibilityAction(named: "Move right") { move(t, by: 1) }
    }

    private func label(_ t: String, _ selected: Bool) -> some View {
        let name = Self.names[t] ?? t.capitalized
        // Measured in bold whether picked or not, so the tabs don't shift when the pick moves.
        return Text(name)
            .font(.subheadline.weight(.semibold))
            .hidden()
            .overlay {
                Text(name)
                    .font(.subheadline.weight(selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity)
            .frame(height: segH)
            .background {
                if selected {
                    Capsule().fill(Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .systemGray3 : .white }))
                        .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                }
            }
    }

    /// One touch handler for everything: a tap switches tabs, a hold starts the wiggle,
    /// and dragging (in the same touch or a later one while wiggling) moves the tab.
    private func touch(_ t: String) -> some Gesture {
        // Measured on screen, not relative to the tab (which moves with the finger).
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { d in
                let moved = abs(d.translation.width) > 8 || abs(d.translation.height) > 8
                if !touching {
                    touching = true; startedHere = false
                    idle?.cancel()
                    if !editing {
                        hold?.cancel()
                        hold = Task {
                            try? await Task.sleep(for: .seconds(0.35))
                            guard !Task.isCancelled, touching else { return }
                            editing = true; startedHere = true
                            dragging = t; shift = 0
                        }
                    }
                }
                if !editing {
                    if moved { hold?.cancel() }
                    return
                }
                if dragging == nil, abs(d.translation.width) > 3 { dragging = t; shift = 0 }
                if dragging == t { follow(t, d.translation.width) }
            }
            .onEnded { d in
                hold?.cancel()
                touching = false
                let moved = abs(d.translation.width) > 8 || abs(d.translation.height) > 8
                if editing {
                    if startedHere || (dragging != nil && moved) { drop() } else { stopEditing() }
                } else if !moved {
                    select(t)
                }
            }
    }

    private func select(_ t: String) {
        if editing { stopEditing(); return }
        app.selectTab(t)
    }

    private func width(_ t: String) -> CGFloat { widths[t] ?? 80 }

    /// Moves the lifted tab past a neighbor once it's dragged over half of that neighbor (tabs differ in width).
    private func follow(_ t: String, _ x: CGFloat) {
        guard let i = app.tabOrder.firstIndex(of: t) else { return }
        let off = x - shift
        if i + 1 < app.tabOrder.count, off > width(app.tabOrder[i + 1]) / 2 {
            let w = width(app.tabOrder[i + 1])
            withAnimation(.snappy(duration: 0.2)) { app.tabOrder.swapAt(i, i + 1) }
            shift += w
        } else if i > 0, off < -width(app.tabOrder[i - 1]) / 2 {
            let w = width(app.tabOrder[i - 1])
            withAnimation(.snappy(duration: 0.2)) { app.tabOrder.swapAt(i, i - 1) }
            shift -= w
        }
        // Keep the lifted tab inside the bar.
        let order = app.tabOrder
        let idx = order.firstIndex(of: t) ?? i
        let before = order[..<idx].reduce(0) { $0 + width($1) }
        let after = order[(idx + 1)...].reduce(0) { $0 + width($1) }
        dragX = min(max(x - shift, -before - 6), after + 6)
    }

    private func drop() {
        withAnimation(.snappy(duration: 0.22)) { dragging = nil; dragX = 0 }
        shift = 0
        // Stop wiggling on its own after a few seconds untouched.
        idle?.cancel()
        idle = Task { try? await Task.sleep(for: .seconds(4)); if !Task.isCancelled { stopEditing() } }
    }

    private func stopEditing() {
        idle?.cancel()
        dragging = nil; dragX = 0
        editing = false
    }

    private func move(_ t: String, by d: Int) {
        guard let i = app.tabOrder.firstIndex(of: t), app.tabOrder.indices.contains(i + d) else { return }
        withAnimation(.snappy(duration: 0.2)) { app.tabOrder.swapAt(i, i + d) }
    }
}

/// Lays tabs side by side with the same padding on both sides of every label, so the space between names is even
/// whatever their lengths. Given less room than that, the padding shrinks to `minPad` first, then the labels.
struct EvenlyPaddedRow: Layout {
    var pad: CGFloat
    var minPad: CGFloat

    /// Each tab's width for a row `total` wide.
    private func widths(_ subviews: Subviews, total: CGFloat) -> [CGFloat] {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified).width }
        let content = ideal.reduce(0, +)
        let edges = CGFloat(ideal.count * 2)
        if total >= content + edges * pad { return ideal.map { $0 + 2 * pad } }
        if total >= content + edges * minPad {
            let p = (total - content) / edges
            return ideal.map { $0 + 2 * p }
        }
        let scale = content > 0 ? max(total - edges * minPad, 0) / content : 0
        return ideal.map { $0 * scale + 2 * minPad }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let wanted = widths(subviews, total: .infinity).reduce(0, +)
        let total = min(proposal.width ?? wanted, wanted)
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: widths(subviews, total: total).reduce(0, +), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (v, w) in zip(subviews, widths(subviews, total: bounds.width)) {
            v.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: w, height: bounds.height))
            x += w
        }
    }
}
