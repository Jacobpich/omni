import SwiftUI

struct ApprovalCard: View {
    let approval: Approval
    @Environment(AppModel.self) private var app
    @State private var picked: [Int: Set<String>] = [:]
    @State private var other: [Int: String] = [:]
    @State private var denying = false
    @State private var denyReason = ""
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch approval.tool {
            case "AskUserQuestion": questions
            case "ExitPlanMode": plan
            default: permission
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.orange.opacity(0.6)))
        .disabled(busy)
        .alert("Deny", isPresented: $denying) {
            TextField("What should \(appName(approval.app)) do instead? (optional)", text: $denyReason)
            Button("Cancel", role: .cancel) {}
            Button("Deny", role: .destructive) { answer("deny", message: denyReason) }
        }
    }

    // Tool permission
    private var permission: some View {
        Group {
            Label(approval.title ?? "\(appName(approval.app)) wants to use \(approval.tool)", systemImage: "hand.raised.fill")
                .font(.subheadline.bold())
            ScrollView {
                Text(approval.summary ?? "")
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 160)
            .padding(8)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button("Deny") { denyReason = ""; denying = true }.buttonStyle(.bordered)
                if approval.canAlways == true {
                    Button("Always") { answer("always") }.buttonStyle(.bordered)
                }
                Button("Allow") { answer("allow") }.buttonStyle(.filled)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            // Tired of tapping Allow: approve this one and let the chat run in Auto from now on.
            if isClaudeApp(approval.app) {
                Button { answer("auto") } label: { Label("Allow, then switch this chat to Auto", systemImage: "bolt.fill") }
                    .font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    // ExitPlanMode
    private var plan: some View {
        Group {
            Label("Claude's plan is ready", systemImage: "list.bullet.clipboard").font(.subheadline.bold())
            ScrollView { MarkdownView(text: approval.input?["plan"]?.string ?? "") }
                .frame(maxHeight: 260)
            HStack {
                Button("Keep planning") { answer("deny", message: "Keep planning.") }.buttonStyle(.bordered)
                Button("Approve plan") { answer("allow") }.buttonStyle(.filled)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    // AskUserQuestion
    private var qs: [JSONValue] { approval.input?["questions"]?.array ?? [] }

    private var questions: some View {
        Group {
            Label(!isClaudeApp(approval.app) && approval.title != nil ? approval.title! : "\(appName(approval.app)) has a question", systemImage: "questionmark.bubble.fill").font(.subheadline.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(qs.enumerated()), id: \.offset) { qi, q in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(q["question"]?.string ?? "").font(.subheadline.weight(.semibold))
                            ForEach(Array((q["options"]?.array ?? []).enumerated()), id: \.offset) { _, o in
                                let label = o["label"]?.string ?? ""
                                let on = picked[qi, default: []].contains(label)
                                Button {
                                    var s = picked[qi, default: []]
                                    if q["multiSelect"]?.bool == true { if on { s.remove(label) } else { s.insert(label) } }
                                    else { s = on ? [] : [label] }
                                    picked[qi] = s
                                } label: {
                                    HStack(alignment: .top) {
                                        Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(on ? Color.accentColor : .secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(label).font(.subheadline)
                                            if let d = o["description"]?.string, !d.isEmpty {
                                                Text(d).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(8)
                                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                            }
                            TextField("Or type your own answer", text: Binding(get: { other[qi] ?? "" }, set: { other[qi] = $0 }))
                                .textFieldStyle(.roundedBorder).font(.subheadline)
                        }
                    }
                }
            }
            .frame(maxHeight: 340)
            HStack {
                Button("Skip") { answer("deny", message: "The user skipped the question.") }.buttonStyle(.bordered)
                Button("Send answer") {
                    var answers: [String: String] = [:]
                    for (qi, q) in qs.enumerated() {
                        let typed = (other[qi] ?? "").trimmingCharacters(in: .whitespaces)
                        let chosen = (q["options"]?.array ?? []).compactMap { $0["label"]?.string }.filter { picked[qi, default: []].contains($0) }
                        answers[q["question"]?.string ?? "\(qi)"] = !typed.isEmpty ? typed : chosen.isEmpty ? "[No preference]" : chosen.joined(separator: ", ")
                    }
                    answer("allow", answers: answers)
                }
                .buttonStyle(.filled)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func answer(_ decision: String, message: String? = nil, answers: [String: String]? = nil) {
        busy = true
        Task { await app.answer(approval, decision: decision, message: message, answers: answers) }
    }
}
