import SwiftUI

// The Changes tab: what's different in the chat's folder since its last commit, file by file, and the latest commits.
// For a folder that only holds projects, each project with changes is a section of its own.

struct ChangedFile: Codable, Hashable, Identifiable {
    var path: String; var from: String?; var status: String; var added: Int; var removed: Int; var changed: Double?
    var id: String { path }
}
struct ChangeCommit: Codable, Hashable, Identifiable {
    var id: String; var at: Double?; var by: String?; var title: String?; var added: Int; var removed: Int; var files: Int
}
struct ChangedRepo: Codable, Hashable, Identifiable {
    var root: String; var name: String; var branch: String?; var files: [ChangedFile]; var added: Int; var removed: Int; var commits: [ChangeCommit]
    var id: String { root }
}
struct ChangesResponse: Codable { var repos: [ChangedRepo] }
private struct DiffResponse: Codable { var diff: String; var cut: Bool? }

/// One line of a diff, ready to draw.
struct DiffLine: Identifiable, Equatable {
    enum Kind { case same, added, removed, gap, file }
    let id: Int
    let kind: Kind
    let text: String
    var old: Int?
    var new: Int?
    /// "main.swift +3 −1": the counts of a commit's file.
    var counts: (Int, Int)? = nil
    static func == (a: DiffLine, b: DiffLine) -> Bool { a.id == b.id && a.kind == b.kind && a.text == b.text }

    /// Git's text → lines with their numbers. `files`: say where each file starts (a commit has several).
    static func parse(_ diff: String, files: Bool) -> [DiffLine] {
        var out: [DiffLine] = [], old = 0, new = 0, inHunk = false, fileAt: Int?
        var plus = 0, minus = 0
        func closeFile() { if let i = fileAt { out[i].counts = (plus, minus) }; plus = 0; minus = 0 }
        for l in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if l.hasPrefix("diff --git ") {
                inHunk = false
                if files {
                    closeFile()
                    fileAt = out.count
                    let s = String(l), name = s.range(of: " b/", options: .backwards).map { String(s[$0.upperBound...]) } ?? s
                    out.append(DiffLine(id: out.count, kind: .file, text: name))
                }
            } else if l.hasPrefix("@@") {
                // "@@ -12,7 +12,9 @@ func start()"
                let parts = l.split(separator: " ")
                old = parts.count > 1 ? Int(parts[1].dropFirst().split(separator: ",")[0]) ?? 0 : 0
                new = parts.count > 2 ? Int(parts[2].dropFirst().split(separator: ",")[0]) ?? 0 : 0
                if inHunk || old > 1 { out.append(DiffLine(id: out.count, kind: .gap, text: "")) }
                inHunk = true
            } else if !inHunk {
                if l.hasPrefix("Binary files") { out.append(DiffLine(id: out.count, kind: .gap, text: "A picture or other binary file")) }
            } else if l.hasPrefix("+") {
                out.append(DiffLine(id: out.count, kind: .added, text: String(l.dropFirst()), new: new)); new += 1; plus += 1
            } else if l.hasPrefix("-") {
                out.append(DiffLine(id: out.count, kind: .removed, text: String(l.dropFirst()), old: old)); old += 1; minus += 1
            } else if l.hasPrefix(" ") {
                out.append(DiffLine(id: out.count, kind: .same, text: String(l.dropFirst()), old: old, new: new)); old += 1; new += 1
            }
        }
        closeFile()
        return out
    }
}

@Observable @MainActor
final class ChangesModel {
    struct Diff { var lines: [DiffLine]; var cut: Bool; var stamp: Double }
    @ObservationIgnored private weak var app: AppModel?
    let folder: String
    private(set) var repos: [ChangedRepo]?
    private(set) var error: String?
    /// Diffs by what they're of: "<root>|<file>" or "<root>@<commit>".
    private(set) var diffs: [String: Diff] = [:]
    private(set) var open: Set<String> = []
    /// How much of a long diff is laid out.
    private(set) var shown: [String: Int] = [:]
    static let page = 600

    init(app: AppModel, folder: String) { self.app = app; self.folder = folder }

    func load() async {
        guard let api = app?.api else { return }
        do {
            let r: ChangesResponse = try await api.get("/api/changes?cwd=" + API.escape(folder))
            error = nil
            guard r.repos != repos else { return }
            repos = r.repos
            // An open file that changed again shows its new lines.
            for repo in r.repos { for f in repo.files {
                let k = Self.key(repo, f)
                if open.contains(k), let d = diffs[k], d.stamp != f.changed ?? 0 { await fetch(k, repo, file: f) }
            } }
        } catch { if repos == nil { self.error = error.localizedDescription } }
    }

    static func key(_ r: ChangedRepo, _ f: ChangedFile) -> String { r.root + "|" + f.path }
    static func key(_ r: ChangedRepo, _ c: ChangeCommit) -> String { r.root + "@" + c.id }

    func toggle(_ r: ChangedRepo, _ f: ChangedFile) {
        let k = Self.key(r, f)
        if open.remove(k) == nil { open.insert(k); Task { await fetch(k, r, file: f) } }
    }
    func toggle(_ r: ChangedRepo, _ c: ChangeCommit) {
        let k = Self.key(r, c)
        if open.remove(k) == nil { open.insert(k); if diffs[k] == nil { Task { await fetch(k, r, commit: c) } } }
    }
    func more(_ k: String) { shown[k] = (shown[k] ?? Self.page) + Self.page * 2 }

    private func fetch(_ k: String, _ r: ChangedRepo, file: ChangedFile? = nil, commit: ChangeCommit? = nil) async {
        guard let api = app?.api else { return }
        let what = file.map { "&path=" + API.escape($0.path) } ?? "&commit=" + (commit?.id ?? "")
        let d: DiffResponse? = try? await api.get("/api/changes/diff?root=" + API.escape(r.root) + what)
        let text = d?.diff ?? "", isCommit = commit != nil
        let lines = await Task.detached { DiffLine.parse(text, files: isCommit) }.value
        diffs[k] = Diff(lines: lines, cut: d?.cut == true, stamp: file?.changed ?? 0)
    }
}

struct ChangesView: View {
    let model: ChangesModel
    @Environment(AppModel.self) private var app

    var body: some View {
        Group {
            if let e = model.error {
                PanelMessage(icon: PanelKind.changes.icon, title: "Can't look for changes", text: e, button: "Try Again") { Task { await model.load() } }
            } else if let repos = model.repos {
                if repos.isEmpty {
                    PanelMessage(icon: PanelKind.changes.icon, title: "No git projects here", text: "Changes shows what's different in a folder kept in git. \(model.folder.isEmpty ? "Your home folder" : shortPath(model.folder)) isn't one.")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(repos) { r in section(r, alone: repos.count == 1) }
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 20)
                    }
                }
            } else { ProgressView() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Follows along while the chat works.
        .task { while !Task.isCancelled { await model.load(); try? await Task.sleep(for: .seconds(5)) } }
    }

    @ViewBuilder private func section(_ r: ChangedRepo, alone: Bool) -> some View {
        HStack(spacing: 8) {
            Text(r.name).fontWeight(.semibold).lineLimit(1)
            if let b = r.branch { Label(b, systemImage: "arrow.triangle.branch").labelStyle(.titleAndIcon).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
            Spacer(minLength: 8)
            if r.files.isEmpty { Text("No changes").font(.footnote).foregroundStyle(.secondary) }
            else { DiffCount(added: r.added, removed: r.removed).font(.footnote.weight(.medium)) }
        }
        .font(.system(size: PanelLook.text + 1))
        .padding(.horizontal, 8).padding(.top, 10).padding(.bottom, 6)
        ForEach(r.files) { f in file(r, f) }
        if alone, !r.commits.isEmpty {
            Text("Recent commits").font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.top, 18).padding(.bottom, 4)
            ForEach(r.commits) { c in commit(r, c) }
        }
    }

    @ViewBuilder private func file(_ r: ChangedRepo, _ f: ChangedFile) -> some View {
        let k = ChangesModel.key(r, f), open = model.open.contains(k)
        Button { model.toggle(r, f) } label: {
            HStack(spacing: 7) {
                chevron(open)
                Text((f.path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                    .strikethrough(f.status == "deleted", color: .secondary)
                Text((f.path as NSString).deletingLastPathComponent).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 6)
                if f.status != "changed" { Text(label(f.status)).font(.caption).foregroundStyle(f.status == "conflict" ? .orange : .secondary).fixedSize() }
                DiffCount(added: f.added, removed: f.removed).font(.footnote).fixedSize()
            }
            .font(.system(size: PanelLook.text))
        }
        .buttonStyle(PanelRowStyle())
        .contextMenu {
            if f.status != "deleted" { Button("Open File", systemImage: "doc") { app.panel.showFile(r.root + "/" + f.path) } }
            Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = r.root + "/" + f.path }
        }
        if open { diff(k) }
    }

    @ViewBuilder private func commit(_ r: ChangedRepo, _ c: ChangeCommit) -> some View {
        let k = ChangesModel.key(r, c), open = model.open.contains(k)
        Button { model.toggle(r, c) } label: {
            HStack(spacing: 7) {
                chevron(open)
                Text(c.title ?? c.id).lineLimit(1)
                Spacer(minLength: 6)
                if let at = c.at { Text(Date(timeIntervalSince1970: at / 1000), format: .relative(presentation: .numeric, unitsStyle: .narrow)).font(.footnote).foregroundStyle(.secondary).fixedSize() }
            }
            .font(.system(size: PanelLook.text))
        }
        .buttonStyle(PanelRowStyle())
        .contextMenu { Button("Copy Commit ID", systemImage: "doc.on.doc") { UIPasteboard.general.string = c.id } }
        if open { diff(k) }
    }

    private func chevron(_ open: Bool) -> some View {
        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 12)
    }

    private func label(_ s: String) -> String { s == "new" ? "New" : s == "deleted" ? "Deleted" : s == "renamed" ? "Renamed" : s == "conflict" ? "Conflict" : "" }

    /// The lines go straight into the list, so a long diff only lays out what's on screen.
    @ViewBuilder private func diff(_ k: String) -> some View {
        if let d = model.diffs[k] {
            let most = model.shown[k] ?? ChangesModel.page
            let digits = String(d.lines.reduce(0) { max($0, $1.new ?? $1.old ?? 0) }).count
            Color.clear.frame(height: 4)
            if d.lines.isEmpty { Text("Nothing to show for this one.").font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 28).padding(.vertical, 4) }
            ForEach(d.lines.prefix(most)) { l in DiffRow(line: l, digits: max(2, digits)) }
            if d.lines.count > most { Button("Show more (\(d.lines.count - most) lines)") { model.more(k) }.font(.footnote).padding(10) }
            else if d.cut { Text("Only the first part is shown.").font(.footnote).foregroundStyle(.secondary).padding(10) }
            Color.clear.frame(height: 10)
        } else { Spinner(size: 12).padding(.horizontal, 28).padding(.vertical, 8) }
    }
}

private struct DiffRow: View {
    let line: DiffLine
    let digits: Int

    var body: some View {
        switch line.kind {
        case .file:
            HStack(spacing: 8) {
                Text(line.text).font(.system(size: PanelLook.text, weight: .medium)).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 6)
                if let c = line.counts { DiffCount(added: c.0, removed: c.1).font(.footnote) }
            }
            .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 5)
        case .gap:
            Text(line.text.isEmpty ? "⋯" : line.text).font(.caption).foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 12).padding(.vertical, 3)
        default:
            let tint: Color = line.kind == .added ? PanelLook.added : line.kind == .removed ? PanelLook.removed : .clear
            HStack(alignment: .top, spacing: 0) {
                Rectangle().fill(tint).frame(width: 2)
                Text((line.new ?? line.old).map(String.init) ?? "")
                    .foregroundStyle(.tertiary)
                    .frame(width: CGFloat(digits) * 7.5 + 10, alignment: .trailing)
                    .padding(.trailing, 10)
                Text(line.text.isEmpty ? " " : line.text.replacingOccurrences(of: "\t", with: "    "))
                    .foregroundStyle(line.kind == .same ? Color.primary.opacity(0.75) : .primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.system(size: 12, design: .monospaced))
            .padding(.vertical, 1)
            .fixedSize(horizontal: false, vertical: true)
            .background(tint.opacity(line.kind == .same ? 0 : 0.11))
            .accessibilityElement(children: .combine)
            .accessibilityValue(line.kind == .added ? "Added" : line.kind == .removed ? "Removed" : "")
        }
    }
}
