import SwiftUI

/// Keep each prompt mounted while others arrive, so a typed answer stays with its request.
/// A queue of several prompts scrolls above the composer as a single unit.
struct ApprovalStack: View {
    let approvals: [Approval]

    var body: some View {
        FitOrScroll(maxHeight: 440) {
            VStack(spacing: 8) {
                ForEach(approvals) { approval in
                    ApprovalCard(approval: approval).id(approval.id + "-" + String(approval.at ?? 0))
                }
            }
            .padding(1)
        }
    }
}

/// A decision box: the chat is waiting on you to allow something, answer a question, OK a plan or fill in
/// what one of its tools asks for (an MCP server's form, or a page to open).
struct ApprovalCard: View {
    let approval: Approval
    @Environment(AppModel.self) private var app
    @Environment(\.openURL) private var openURL
    @State private var picked: [Int: Set<String>] = [:]
    @State private var other: [Int: String] = [:]
    @State private var denying = false
    @State private var replanning = false
    @State private var denyReason = ""
    private var busy: Bool { app.approvalInbox.sending.contains(approval.id) }
    // A tool's form: typed values, switches and multi-picks, by field.
    @State private var typed: [String: String] = [:]
    @State private var flags: [String: Bool] = [:]
    @State private var multi: [String: Set<String>] = [:]
    @State private var filledDefaults = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch approval.boxKind {
            case "question": questions
            case "plan": plan
            case "form": form
            default: permission
            }
            if busy {
                HStack { ProgressView().controlSize(.small); Text("Sending answer…") }
                    .font(.footnote)
            } else if let message = app.approvalInbox.errors[approval.id] {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(.red)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.orange.opacity(0.6)))
        .disabled(busy)
        .alert("Deny", isPresented: $denying) {
            // The question goes in the message: as a placeholder it's cut off.
            TextField("Optional", text: $denyReason)
            Button("Cancel", role: .cancel) {}
            Button("Deny", role: .destructive) { answer("deny", message: denyReason) }
        } message: {
            Text("What should \(appName(approval.app)) do instead?")
        }
        .alert("Keep planning", isPresented: $replanning) {
            TextField("What should change? (optional)", text: $denyReason)
            Button("Cancel", role: .cancel) {}
            Button("Keep planning") {
                let note = denyReason.trimmingCharacters(in: .whitespacesAndNewlines)
                answer("deny", message: note.isEmpty ? "Keep planning." : note)
            }
        }
    }

    // Tool permission
    private var permission: some View {
        Group {
            Label(approval.title ?? "\(appName(approval.app)) wants to use \(approval.tool)", systemImage: "hand.raised.fill")
                .font(.subheadline.bold())
            FitOrScroll(maxHeight: 160) {
                Text(approval.summary ?? "")
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .padding(8)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
            // "Allow for this chat" is long: the buttons stack when they don't fit on one line.
            ViewThatFits(in: .horizontal) {
                HStack { permissionButtons }
                VStack(alignment: .trailing, spacing: 8) { permissionButtons }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            // Codex and Forge can also remember a rule: commands like this one, or a website, from now on.
            ForEach(approval.choices ?? [], id: \.id) { c in
                Button { answer(c.id) } label: { Label(c.label, systemImage: c.deny == true ? "nosign" : "checkmark.seal") }
                    .font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            // Tired of tapping Allow: approve this one and let the chat run in Auto from now on.
            if isClaudeApp(approval.app) {
                Button { answer("auto") } label: { Label("Allow, then switch this chat to Auto", systemImage: "bolt.fill") }
                    .font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    @ViewBuilder private var permissionButtons: some View {
        Button("Deny") { denyReason = ""; denying = true }.buttonStyle(.bordered)
        if approval.canAlways == true {
            Button(approval.alwaysLabel ?? "Always") { answer("always") }.buttonStyle(.bordered)
        }
        Button("Allow") { answer("allow") }.buttonStyle(.filled)
    }

    // ExitPlanMode
    private var plan: some View {
        Group {
            Label("Claude's plan is ready", systemImage: "list.bullet.clipboard").font(.subheadline.bold())
            FitOrScroll(maxHeight: 260) { MarkdownView(text: approval.input?["plan"]?.string ?? "") }
            HStack {
                Button("Keep planning") { denyReason = ""; replanning = true }.buttonStyle(.bordered)
                Button("Approve plan") { answer("allow") }.buttonStyle(.filled)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            // Like Claude's own "Yes, and auto-accept edits": it goes ahead without asking before each edit.
            if isClaudeApp(approval.app) {
                Button { answer("acceptEdits") } label: { Label("Approve, then auto-accept edits", systemImage: "pencil.line") }
                    .font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    // AskUserQuestion, and Codex's and Forge's questions
    private var qs: [JSONValue] { approval.input?["questions"]?.array ?? [] }

    private var questions: some View {
        Group {
            Label(!isClaudeApp(approval.app) && approval.title != nil ? approval.title! : "\(appName(approval.app)) has a question", systemImage: "questionmark.bubble.fill").font(.subheadline.bold())
            FitOrScroll(maxHeight: 340) {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(qs.enumerated()), id: \.offset) { qi, q in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(q["question"]?.string ?? "").font(.subheadline.weight(.semibold))
                            if q["multiSelect"]?.bool == true {
                                Text("Pick any").font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(Array((q["options"]?.array ?? []).enumerated()), id: \.offset) { _, o in
                                let label = o["label"]?.string ?? ""
                                optionRow(label, detail: o["description"]?.string, on: picked[qi, default: []].contains(label),
                                          multi: q["multiSelect"]?.bool == true) {
                                    var s = picked[qi, default: []]
                                    if q["multiSelect"]?.bool == true { if s.contains(label) { s.remove(label) } else { s.insert(label) } }
                                    else { s = s.contains(label) ? [] : [label] }
                                    picked[qi] = s
                                }
                            }
                            let hasOptions = !(q["options"]?.array ?? []).isEmpty
                            let field = Binding(get: { other[qi] ?? "" }, set: { other[qi] = $0 })
                            // A secret (a token, a password) is typed hidden.
                            if q["secret"]?.bool == true {
                                SecureField(hasOptions ? "Or type your own answer" : "Your answer", text: field)
                                    .textFieldStyle(.roundedBorder).font(.subheadline)
                            } else {
                                TextField(hasOptions ? "Or type your own answer" : "Your answer", text: field)
                                    .textFieldStyle(.roundedBorder).font(.subheadline)
                            }
                        }
                    }
                }
            }
            HStack {
                Button("Skip") { answer("deny", message: "The user skipped the question.") }.buttonStyle(.bordered)
                Button("Send answer") { sendAnswers() }.buttonStyle(.filled)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func sendAnswers() {
        var answers: [String: String] = [:]
        var lists: [String: [String]] = [:]
        for (qi, q) in qs.enumerated() {
            let key = q["question"]?.string ?? "\(qi)"
            let own = (other[qi] ?? "").trimmingCharacters(in: .whitespaces)
            let chosen = (q["options"]?.array ?? []).compactMap { $0["label"]?.string }.filter { picked[qi, default: []].contains($0) }
            // Several picks go back together; your own words replace a single pick.
            let list = q["multiSelect"]?.bool == true ? chosen + (own.isEmpty ? [] : [own]) : (own.isEmpty ? chosen : [own])
            answers[key] = list.isEmpty ? "[No preference]" : list.joined(separator: ", ")
            lists[key] = list
        }
        answer("allow", answers: answers, answerLists: lists)
    }

    private func optionRow(_ label: String, detail: String?, on: Bool, multi: Bool, tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            HStack(alignment: .top) {
                Image(systemName: multi ? (on ? "checkmark.square.fill" : "square") : (on ? "checkmark.circle.fill" : "circle"))
                    .foregroundStyle(on ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(.subheadline)
                    if let d = detail, !d.isEmpty {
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

    // A tool's form (an MCP server asking for details), or a page it wants you to open (to sign in, say)
    private var formInput: JSONValue? { approval.input }
    private var isPage: Bool { formInput?["mode"]?.string == "url" }
    /// Only a web page (http or https). Anything else, like a clauderemote:// link that would re-pair this phone, isn't opened.
    private var pageURL: URL? {
        guard let u = formInput?["url"]?.string.flatMap({ URL(string: $0) }),
              let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http", u.host() != nil else { return nil }
        return u
    }

    private var form: some View {
        Group {
            Label(approval.title ?? "\(formInput?["server"]?.string ?? "A tool") is asking", systemImage: isPage ? "safari" : "list.bullet.rectangle")
                .font(.subheadline.bold())
            if let m = formInput?["message"]?.string, !m.isEmpty {
                Text(m).font(.subheadline).textSelection(.enabled)
            }
            if isPage {
                if let u = pageURL {
                    Text(u.host() ?? u.absoluteString).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("The tool's link isn't a web page, so it can't be opened from here.").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Cancel") { answer("cancel") }.buttonStyle(.bordered)
                    if let u = pageURL {
                        Button("Open page") {
                            openURL(u)
                            answer("allow")
                        }
                        .buttonStyle(.filled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                if !fields.isEmpty {
                    FitOrScroll(maxHeight: 340) {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(fields, id: \.key) { f in formField(f.key, f.schema) }
                        }
                    }
                }
                HStack {
                    Button("Decline") { answer("deny") }.buttonStyle(.bordered)
                    Button("Send") { answer("allow", content: formContent) }.buttonStyle(.filled).disabled(!formReady)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .onAppear(perform: fillDefaults)
    }

    private var requiredKeys: Set<String> { Set((formInput?["schema"]?["required"]?.array ?? []).compactMap(\.string)) }

    /// The form's fields: required ones first, then by name.
    private var fields: [(key: String, schema: JSONValue)] {
        let props = formInput?["schema"]?["properties"]?.object ?? [:]
        let required = requiredKeys
        return props.map { (key: $0.key, schema: $0.value) }
            .sorted { (required.contains($0.key) ? 0 : 1, $0.key) < (required.contains($1.key) ? 0 : 1, $1.key) }
    }

    /// A field's choices as (value, label): `enum` (with `enumNames`), or `oneOf` / `anyOf` of { const, title }.
    private func options(_ s: JSONValue?) -> [(String, String)] {
        if let e = s?["enum"]?.array?.compactMap(\.string) {
            let names = s?["enumNames"]?.array?.compactMap(\.string) ?? []
            return e.enumerated().map { ($1, $0 < names.count ? names[$0] : $1) }
        }
        let list = s?["oneOf"]?.array ?? s?["anyOf"]?.array ?? []
        return list.compactMap { o in o["const"]?.string.map { ($0, o["title"]?.string ?? $0) } }
    }

    @ViewBuilder private func formField(_ key: String, _ s: JSONValue) -> some View {
        let title = s["title"]?.string ?? key
        let type = s["type"]?.string ?? "string"
        let format = s["format"]?.string
        let name = title + (requiredKeys.contains(key) ? " *" : "")
        VStack(alignment: .leading, spacing: 4) {
            if type == "boolean" {
                Toggle(title, isOn: Binding(get: { flags[key] ?? false }, set: { flags[key] = $0 }))
                    .font(.subheadline).tint(.green)
            } else if type == "array" {
                Text(name).font(.subheadline.weight(.semibold))
                ForEach(options(s["items"]), id: \.0) { value, label in
                    let on = multi[key, default: []].contains(value)
                    optionRow(label, detail: nil, on: on, multi: true) {
                        var set = multi[key, default: []]
                        if on { set.remove(value) } else { set.insert(value) }
                        multi[key] = set
                    }
                }
            } else if !options(s).isEmpty {
                HStack {
                    Text(name).font(.subheadline.weight(.semibold))
                    Spacer()
                    Picker(title, selection: Binding(get: { typed[key] ?? "" }, set: { typed[key] = $0 })) {
                        Text("Choose…").tag("")
                        ForEach(options(s), id: \.0) { value, label in Text(label).tag(value) }
                    }
                    .pickerStyle(.menu)
                }
            } else {
                Text(name).font(.subheadline.weight(.semibold))
                TextField(format == "email" ? "name@example.com" : type == "string" ? "" : "0",
                          text: Binding(get: { typed[key] ?? "" }, set: { typed[key] = $0 }), axis: .vertical)
                    .textFieldStyle(.roundedBorder).font(.subheadline)
                    .keyboardType(type == "integer" ? .numberPad : type == "number" ? .decimalPad
                                  : format == "email" ? .emailAddress : format == "uri" ? .URL : .default)
                    .textInputAutocapitalization(format == nil && type == "string" ? .sentences : .never)
                    .lineLimit(1...4)
            }
            if let d = s["description"]?.string, !d.isEmpty {
                Text(d).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// The form starts with the tool's own defaults.
    private func fillDefaults() {
        guard !filledDefaults else { return }
        filledDefaults = true
        for (key, s) in fields {
            switch s["default"] {
            case .bool(let b): flags[key] = b
            case .string(let v): typed[key] = v
            case .number(let n): typed[key] = s["type"]?.string == "integer" ? String(Int(n)) : String(n)
            case .array(let a): multi[key] = Set(a.compactMap(\.string))
            default: break
            }
        }
    }

    private func number(_ key: String, integer: Bool) -> JSONValue? {
        let t = (typed[key] ?? "").trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let n = Double(t), n.isFinite else { return nil }
        return .number(integer ? n.rounded() : n)
    }

    /// What goes back to the tool: switches always, everything else once it's filled in.
    private var formContent: [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for (key, s) in fields {
            switch s["type"]?.string ?? "string" {
            case "boolean": out[key] = .bool(flags[key] ?? false)
            case "array":
                if let set = multi[key], !set.isEmpty { out[key] = .array(options(s["items"]).map(\.0).filter(set.contains).map { .string($0) }) }
            case "number", "integer":
                if let n = number(key, integer: s["type"]?.string == "integer") { out[key] = n }
            default:
                if let t = typed[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { out[key] = .string(t) }
            }
        }
        return out
    }

    private var formReady: Bool {
        let content = formContent
        return requiredKeys.allSatisfy { content[$0] != nil }
    }

    private func answer(_ decision: String, message: String? = nil, answers: [String: String]? = nil,
                        answerLists: [String: [String]]? = nil, content: [String: JSONValue]? = nil) {
        Task { await app.answer(approval, decision: decision, message: message, answers: answers, answerLists: answerLists, content: content) }
    }
}

/// Its content at its own height, scrolling only once it's taller than `maxHeight`
/// (a bare ScrollView always takes the whole `maxHeight`).
private struct FitOrScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: Content
    @State private var height: CGFloat = 0

    var body: some View {
        ScrollView {
            content.exactWidth().onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .frame(maxHeight: min(max(height, 1), maxHeight))
        .scrollBounceBehavior(.basedOnSize)
    }
}
