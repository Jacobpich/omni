import SwiftUI

/// The chats / apps / assistants switch at the top, as icons; the assistants one turns into your default
/// assistant's icon once you've picked one. Press and hold one to make them wiggle, then drag to change the order.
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

    static let names = ["chats": "Chats", "apps": "Apps", "assistants": "Assistants"]
    static let icons = ["chats": "bubble.left.and.bubble.right", "apps": "square.grid.2x2", "assistants": "sparkles"]
    private let segW: CGFloat = 64
    private let segH: CGFloat = 32

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(app.tabOrder.enumerated()), id: \.element) { i, t in
                segment(t, i)
            }
        }
        .padding(2)
        .background(Capsule().fill(Color(.tertiarySystemFill)))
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
            .contentShape(Capsule())
            .scaleEffect(lifted ? 1.08 : 1)
            .offset(x: lifted ? dragX : 0)
            .zIndex(lifted ? 1 : 0)
            .animation(.snappy(duration: 0.2), value: lifted)
            .gesture(touch(t))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.names[t] ?? t)
            .accessibilityValue(t == "assistants" ? app.defaultAssistant.map { "Opens \($0.name)" } ?? "" : "")
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier("tab-\(t)")
            .accessibilityAction { select(t) }
            .accessibilityAction(named: "Move left") { move(t, by: -1) }
            .accessibilityAction(named: "Move right") { move(t, by: 1) }
    }

    private func label(_ t: String, _ selected: Bool) -> some View {
        Group {
            if t == "assistants", let a = app.defaultAssistant {
                AssistantIcon(a: a, size: 24)
            } else {
                Image(systemName: Self.icons[t] ?? "circle")
                    .symbolVariant(selected ? .fill : .none)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
            }
        }
            .frame(width: segW, height: segH)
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
        app.tapTab(t)
    }

    private func follow(_ t: String, _ x: CGFloat) {
        guard let i = app.tabOrder.firstIndex(of: t) else { return }
        let off = x - shift
        if off > segW / 2, i + 1 < app.tabOrder.count {
            withAnimation(.snappy(duration: 0.2)) { app.tabOrder.swapAt(i, i + 1) }
            shift += segW
        } else if off < -segW / 2, i > 0 {
            withAnimation(.snappy(duration: 0.2)) { app.tabOrder.swapAt(i, i - 1) }
            shift -= segW
        }
        // Keep the lifted tab inside the bar.
        let idx = CGFloat(app.tabOrder.firstIndex(of: t) ?? i)
        let lo = -idx * segW - 6, hi = CGFloat(app.tabOrder.count - 1) * segW - idx * segW + 6
        dragX = min(max(x - shift, lo), hi)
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
