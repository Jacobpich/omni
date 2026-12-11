import SwiftUI

/// A call to Aster, Forge's voice assistant on the Mac, started from a Forge chat's phone button.
/// Big status at the top, what was heard and said below it, and mute, speaker and hang up at the bottom.
struct VoiceCallView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var call = VoiceCall()

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.top, 36)
                .padding(.horizontal, 24)
            transcript
            controls
                .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .onAppear { call.start(api: app.api) }
        .onDisappear { call.hangUp() }
    }

    private var header: some View {
        VStack(spacing: 10) {
            AppIcon(app: "forge", size: 72)
            Text("Aster").font(.title3.weight(.semibold))
            Text(call.statusLine)
                .font(.largeTitle.weight(.bold))
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.2), value: call.statusLine)
            if let detail = call.detailLine {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let advice = call.problem?.advice {
                Text(advice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
            }
            if let since = call.connectedAt, call.phase.isActive {
                TimelineView(.periodic(from: since, by: 1)) { t in
                    Text(Self.clock(t.date.timeIntervalSince(since)))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(call.lines) { line in
                        CallLineRow(line: line).id(line.id)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
                .readingColumn()
            }
            .scrollIndicators(.hidden)
            .onChange(of: call.lines.last?.text) { _, _ in
                guard let last = call.lines.last?.id else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last, anchor: .bottom) }
            }
        }
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder private var controls: some View {
        if call.phase.isActive || call.phase == .idle {
            HStack(spacing: 36) {
                CallButton(title: call.muted ? "Unmute" : "Mute", systemImage: call.muted ? "mic.slash.fill" : "mic.fill", on: call.muted) {
                    call.setMuted(!call.muted)
                }
                #if !targetEnvironment(macCatalyst)
                CallButton(title: "Speaker", systemImage: "speaker.wave.2.fill", on: call.onSpeaker) {
                    call.toggleSpeaker()
                }
                #endif
                CallButton(title: "End", systemImage: "phone.down.fill", tint: .red) {
                    call.hangUp()
                    dismiss()
                }
            }
        } else {
            HStack(spacing: 36) {
                CallButton(title: "Close", systemImage: "xmark") { dismiss() }
                CallButton(title: "Call Again", systemImage: "phone.fill", tint: .green) { call.start(api: app.api) }
            }
        }
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// One line of the call: what you said, what Aster said, a note, or a tool it used.
private struct CallLineRow: View {
    let line: VoiceCall.Line

    var body: some View {
        switch line.speaker {
        case .you, .aster:
            VStack(alignment: .leading, spacing: 3) {
                Text(line.speaker == .you ? "You" : "Aster")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(line.text)
                    .font(.body)
                    .foregroundStyle(line.speaker == .you ? .secondary : .primary)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .note:
            Text(line.text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .multilineTextAlignment(.center)
        case .tool:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                toolMark
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(line.text).font(.footnote)
                    if let detail = line.tool?.detail, !detail.isEmpty {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var toolMark: some View {
        switch line.tool?.state {
        case .running?: ProgressView().controlSize(.mini)
        case .failed?: Image(systemName: "xmark.circle").foregroundStyle(.red)
        case .needsYes?: Image(systemName: "questionmark.circle").foregroundStyle(.orange)
        default: Image(systemName: "checkmark.circle")
        }
    }
}

/// A round call button with its name under it, as in the Phone app.
private struct CallButton: View {
    let title: String
    let systemImage: String
    var on = false
    var tint: Color?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Group {
                    if let tint {
                        Image(systemName: systemImage)
                            .foregroundStyle(.white)
                            .frame(width: 68, height: 68)
                            .background(tint, in: Circle())
                    } else if on {
                        Image(systemName: systemImage)
                            .foregroundStyle(Color(.systemBackground))
                            .frame(width: 68, height: 68)
                            .background(Color.primary, in: Circle())
                    } else {
                        Image(systemName: systemImage)
                            .foregroundStyle(.primary)
                            .frame(width: 68, height: 68)
                            .contentShape(Circle())
                    }
                }
                .font(.system(size: 26, weight: .medium))
                Text(title).font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        // Glass behind the button, not in its label: glass in the label takes the tap.
        .background(alignment: .top) {
            if tint == nil && !on { Color.clear.frame(width: 68, height: 68).glassCircle() }
        }
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
