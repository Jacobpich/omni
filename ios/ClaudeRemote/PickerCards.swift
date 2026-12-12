import SwiftUI

// The cards that open from the message box's own row: the model and its effort, and the permission shield. They look
// and work like the model menu in the Claude app, the same on iPhone and Mac.

// MARK: - Opening a card over the page

/// A card open over the page, and the button it opened from.
struct FloatingCard {
    let button: Anchor<CGRect>
    let width: CGFloat
    let close: () -> Void
    /// Opens under the button instead of above it.
    var below = false
    /// The card, given the width left beside it and the height above (or under) the button.
    let card: (_ beside: CGFloat, _ height: CGFloat) -> AnyView
}

struct FloatingCardKey: PreferenceKey {
    static var defaultValue: FloatingCard? { nil }
    static func reduce(value: inout FloatingCard?, nextValue: () -> FloatingCard?) { value = value ?? nextValue() }
}

extension View {
    /// Opens `card` just above this button (or `below` it) while `isOpen`. The page needs `floatingCards()`.
    func floatingCard<C: View>(isOpen: Binding<Bool>, width: CGFloat, below: Bool = false, @ViewBuilder card: @escaping (_ beside: CGFloat, _ height: CGFloat) -> C) -> some View {
        anchorPreference(key: FloatingCardKey.self, value: .bounds) { a in
            isOpen.wrappedValue ? FloatingCard(button: a, width: width, close: { isOpen.wrappedValue = false }, below: below,
                                               card: { AnyView(card($0, $1)) }) : nil
        }
    }

    /// Where the cards of this page's message box are drawn: over everything on it. A click anywhere else, or Esc,
    /// closes them.
    func floatingCards() -> some View {
        overlayPreferenceValue(FloatingCardKey.self) { open in
            GeometryReader { g in
                if let open {
                    let b = g[open.button], edge: CGFloat = 10
                    let x = max(edge, min(b.minX, g.size.width - open.width - edge))
                    let corner: Alignment = open.below ? .topLeading : .bottomLeading
                    ZStack(alignment: corner) {
                        Color.black.opacity(0.001)
                            .ignoresSafeArea()
                            .onTapGesture { open.close() }
                            .accessibilityLabel("Close menu")
                            .accessibilityAddTraits(.isButton)
                        Button("", action: open.close)
                            .keyboardShortcut(.cancelAction)
                            .opacity(0)
                            .accessibilityHidden(true)
                        open.card(g.size.width - x - open.width - edge, max(140, open.below ? g.size.height - b.maxY - 6 - edge : b.minY - 6 - edge))
                            .padding(.leading, x)
                            .padding(.top, open.below ? b.maxY + 6 : 0)
                            .padding(.bottom, open.below ? 0 : max(0, g.size.height - b.minY + 6))
                    }
                    .frame(width: g.size.width, height: g.size.height, alignment: corner)
                }
            }
        }
    }
}

// MARK: - Their look

private let cardGray = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.185, alpha: 1) : .white })
private let checkBlue = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.25, green: 0.56, blue: 0.95, alpha: 1) : UIColor(red: 0.12, green: 0.42, blue: 0.85, alpha: 1) })

/// A card's body: gray, rounded, with a thin edge and a soft shadow.
struct PickerCard<Content: View>: View {
    let width: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(6)
            .frame(width: width, alignment: .leading)
            .background(cardGray, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color(.separator).opacity(0.6), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.22), radius: 18, y: 6)
    }
}

struct PickerCardDivider: View {
    var body: some View { Divider().padding(.horizontal, 10).padding(.vertical, 5) }
}

/// A list that's only as tall as it needs to be, and scrolls when there isn't room for all of it.
struct CardList<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder var content: Content
    var body: some View {
        ViewThatFits(in: .vertical) {
            VStack(alignment: .leading, spacing: 0) { content }
            ScrollView { VStack(alignment: .leading, spacing: 0) { content } }
        }
        .frame(maxHeight: maxHeight)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// One line of a card: lit under the pointer or finger.
struct CardRowStyle: ButtonStyle {
    var lit = false
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
            .background(Color.primary.opacity(lit || hover || configuration.isPressed ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
    }
    private var rowHeight: CGFloat {
        #if targetEnvironment(macCatalyst)
        32
        #else
        40
        #endif
    }
}

/// A choice: its name, a small tag after it, a line under it, and a blue check when it's the one in use.
private struct CardChoice: View {
    let label: String
    var icon: String? = nil
    var iconColor: Color = .secondary
    var detail: String? = nil
    var tag: String? = nil
    var warning: String? = nil
    let picked: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 8) {
                if let icon { Image(systemName: icon).foregroundStyle(iconColor).frame(width: 24) }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(label).foregroundStyle(.primary)
                        if let tag { badge { Text(tag) }.foregroundStyle(.secondary).background(Color.primary.opacity(0.07), in: Capsule()) }
                        if let warning {
                            badge { Label(warning, systemImage: "exclamationmark.triangle").labelStyle(TightLabel()) }
                                .foregroundStyle(.orange).background(Color.orange.opacity(0.13), in: Capsule())
                        }
                    }
                    if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.leading) }
                }
                Spacer(minLength: 6)
                if picked { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(checkBlue) }
            }
        }
        .buttonStyle(CardRowStyle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }

    private func badge<T: View>(@ViewBuilder _ t: () -> T) -> some View {
        t().font(.footnote).lineLimit(1).padding(.horizontal, 8).padding(.vertical, 2)
    }
    private struct TightLabel: LabelStyle {
        func makeBody(configuration: Configuration) -> some View { HStack(spacing: 4) { configuration.icon.font(.caption2); configuration.title } }
    }
}

// MARK: - Model and effort

/// What the effort card offers for the model in use.
struct EffortOptions {
    var levels: [Choice] = []
    /// The level in use, if it's known.
    var current: String? = nil
    /// The model's own default, and what to call it ("Recommended" for Claude, as in its app).
    var standard: String? = nil
    var standardTag = "Default"
    /// Claude Code's Ultracode switch; nil where there's none.
    var ultracode: Bool? = nil
    var choose: (String) -> Void = { _ in }
    var setUltracode: (Bool) -> Void = { _ in }

    var currentLabel: String? { levels.first { $0.id == current }?.label }
}

/// The effort levels `model` has in this app. Codex lists them for each model; Claude's are the same for all.
func effortLevels(_ p: ProviderInfo?, model: Choice?, started: Bool) -> [Choice] {
    if let e = model?.efforts { return e }
    // A Mac running an older Omni only takes an effort when a chat starts.
    return started && p?.defaultEffort == nil ? [] : p?.efforts ?? []
}

/// The level a pick really runs at, as the Mac works it out: one the model lacks becomes the closest below it.
func fitEffort(_ effort: String?, in levels: [Choice]) -> String? {
    guard let effort, !levels.isEmpty, !levels.contains(where: { $0.id == effort }) else { return effort }
    let order = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra", "persistent"]
    guard let want = order.firstIndex(of: effort) else { return nil }
    return order[..<want].last { l in levels.contains { $0.id == l } } ?? levels.first?.id
}

/// The model under the message box as plain text: the model's name, then the effort in gray. Tap it for the card:
/// the models, then Effort, which opens its own card beside it (or in its place where there's no room).
struct ModelPicker: View {
    let models: [Choice]
    /// The picked id, matched against `models`.
    let selection: String
    let name: String
    let choose: (String) -> Void
    var effort = EffortOptions()
    @State private var open = false
    @State private var effortOpen = false

    private static let width: CGFloat = 250
    private static let effortWidth: CGFloat = 340

    var body: some View {
        if !models.isEmpty {
            let extra = [effort.currentLabel, effort.ultracode == true ? "Ultracode" : nil].compactMap { $0 }.joined(separator: " · ")
            Button {
                effortOpen = false
                open.toggle()
            } label: {
                HStack(spacing: 5) {
                    Text(name).fontWeight(.semibold).foregroundStyle(.primary)
                    if !extra.isEmpty { Text(extra).foregroundStyle(.secondary) }
                }
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 4)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .layoutPriority(-1)
            .accessibilityLabel("Model")
            .accessibilityValue([name, extra].filter { !$0.isEmpty }.joined(separator: ", "))
            .floatingCard(isOpen: $open, width: Self.width) { beside, height in
                let sideBySide = beside >= Self.effortWidth + 6
                HStack(alignment: .bottom, spacing: 6) {
                    if sideBySide || !effortOpen { modelCard(height, sideBySide) }
                    if effortOpen { effortCard(height, width: sideBySide ? Self.effortWidth : min(Self.effortWidth, Self.width + beside), back: !sideBySide) }
                }
            }
        }
    }

    private func modelCard(_ height: CGFloat, _ sideBySide: Bool) -> some View {
        let plain = models.filter { $0.group != "profile" }, profiles = models.filter { $0.group == "profile" }
        return PickerCard(width: Self.width) {
            CardList(maxHeight: max(80, height - (effort.levels.isEmpty ? 12 : 70))) {
                ForEach(plain) { row($0) }
                if !profiles.isEmpty {
                    PickerCardDivider()
                    ForEach(profiles) { row($0) }
                }
            }
            if !effort.levels.isEmpty {
                PickerCardDivider()
                // Beside it, the pointer resting here has already opened the card, so a click mustn't close it.
                Button { effortOpen = true } label: {
                    HStack(spacing: 8) {
                        Text("Effort").foregroundStyle(.primary)
                        Spacer(minLength: 6)
                        Text(effort.currentLabel ?? "Default").foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(CardRowStyle(lit: effortOpen))
                .onHover { if $0, sideBySide { effortOpen = true } }
                .accessibilityLabel("Effort")
                .accessibilityValue(effort.currentLabel ?? "Default")
            }
        }
    }

    private func row(_ m: Choice) -> some View {
        CardChoice(label: m.label, picked: m.id == selection) { open = false; choose(m.id) }
    }

    private func effortCard(_ height: CGFloat, width: CGFloat, back: Bool) -> some View {
        PickerCard(width: width) {
            if back {
                Button { effortOpen = false } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.left").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                        Text("Effort").fontWeight(.semibold).foregroundStyle(.primary)
                    }
                }
                .buttonStyle(CardRowStyle())
                .accessibilityLabel("Back to models")
            }
            CardList(maxHeight: max(80, height - (back ? 52 : 12))) {
                Text("Higher effort means more thorough responses, but takes longer and uses your limits faster.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10).padding(.top, back ? 2 : 7).padding(.bottom, 5)
                ForEach(effort.levels) { l in
                    CardChoice(label: l.label,
                               // Two of Codex's levels do more than think longer, so they say what.
                               detail: ["ultra", "persistent"].contains(l.id) ? l.description : nil,
                               tag: l.id == effort.standard ? effort.standardTag : nil,
                               warning: ["max", "ultra"].contains(l.id) ? "More usage" : nil,
                               picked: l.id == effort.current) { open = false; effort.choose(l.id) }
                }
                if let on = effort.ultracode {
                    PickerCardDivider()
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Ultracode")
                            Text("Big coding tasks. Claude plans and runs the workflow.")
                                .font(.footnote).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 6)
                        Toggle("Ultracode", isOn: Binding(get: { on }, set: effort.setUltracode))
                            .labelsHidden().toggleStyle(.switch).tint(checkBlue)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                }
            }
        }
    }
}

/// Which model answers in this chat, and how hard it thinks. A pick applies from the next message and sticks for the
/// chat. On a narrow phone the name shortens before anything else does.
struct ModelMenu: View {
    let chat: ChatModel
    @Environment(AppModel.self) private var app

    var body: some View {
        let p = app.provider(chat.appId)
        let models = switchableModels(p)
        let current = chat.currentModel ?? p?.defaultModel
        let choice = current.flatMap { modelChoice($0, in: models) }
        let levels = effortLevels(p, model: choice, started: true)
        let standard = choice?.defaultEffort ?? p?.defaultEffort
        ModelPicker(models: models,
                    selection: choice?.id ?? current ?? "",
                    name: current.map { modelShortName($0, in: models) } ?? "Default",
                    choose: { chat.chooseModel($0) },
                    effort: EffortOptions(levels: levels,
                                          current: fitEffort(chat.currentEffort ?? p?.effort ?? standard, in: levels),
                                          standard: standard, standardTag: isClaudeApp(chat.appId) ? "Recommended" : "Default",
                                          ultracode: levels.isEmpty || p?.ultracode != true ? nil : chat.ultracode,
                                          choose: { chat.chooseEffort($0) }, setUltracode: { chat.setUltracode($0) }))
    }
}

// MARK: - Permissions

/// How much the chat may do without asking: a shield whose color shows the mode (see `modeLook`). Tap to change.
struct PermissionMenu: View {
    let modes: [Choice]
    let current: String
    let app: String
    let pick: (String) -> Void
    @State private var open = false
    @ScaledMetric(relativeTo: .title3) private var side: CGFloat = 34
    private static let width: CGFloat = 290

    var body: some View {
        if !modes.isEmpty {
            let look = modeLook(current, app: app)
            Button { open.toggle() } label: {
                Image(systemName: look.icon)
                    .font(.title3)
                    .foregroundStyle(look.color)
                    .frame(width: side, height: side)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Permissions")
            .accessibilityValue(modes.first { $0.id == current }?.label ?? current)
            .floatingCard(isOpen: $open, width: Self.width) { _, height in
                PickerCard(width: Self.width) {
                    CardList(maxHeight: height - 12) {
                        ForEach(modes) { m in
                            let l = modeLook(m.id, app: app)
                            CardChoice(label: m.label, icon: l.icon, iconColor: l.color, picked: m.id == current) { open = false; pick(m.id) }
                        }
                    }
                }
            }
        }
    }
}
