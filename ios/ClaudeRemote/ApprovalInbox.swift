import Foundation
import Observation

/// One Mac's pending decisions. Chat and global event streams can both deliver the
/// same prompt. The card and the chat list must share one submission state.
@MainActor @Observable
final class ApprovalInbox {
    private(set) var pending: [String: Approval] = [:]
    private(set) var sending: Set<String> = []
    private(set) var errors: [String: String] = [:]

    // Keep only identifiers, never form values. The timestamp distinguishes numeric
    // IDs reused by older Macs. A late replay must not reopen a completed decision.
    @ObservationIgnored private var completed: [String: Double] = [:]
    @ObservationIgnored private var syncRequest = 0

    func prompts(for sessionID: String) -> [Approval] {
        pending.values.filter { $0.sessionId == sessionID }
            .sorted { ($0.at ?? 0, $0.id) < ($1.at ?? 0, $1.id) }
    }

    @discardableResult
    func receive(_ approval: Approval) -> Bool {
        let id = approval.id
        if let at = completed[id], at == (approval.at ?? 0) { return false }
        if let old = pending[id] {
            guard (approval.at ?? 0) > (old.at ?? 0) else { return false }
            clear(id)
        }
        pending[id] = approval
        return true
    }

    func finish(_ done: ApprovalDone) {
        if let current = pending[done.id] {
            if let session = done.sessionId, session != current.sessionId { return }
            if let at = done.at, at != current.at { return }
        }
        let at = done.at ?? pending[done.id]?.at ?? completed[done.id] ?? 0
        completed[done.id] = at
        if completed.count > 256, let oldest = completed.min(by: { $0.value < $1.value }) {
            completed[oldest.key] = nil
        }
        clear(done.id)
    }

    private func clear(_ id: String) {
        pending[id] = nil
        sending.remove(id)
        errors[id] = nil
    }

    /// A snapshot recovers missed prompts as well as dismissing ones answered elsewhere.
    /// A live event or a newer fetch takes precedence over an older snapshot.
    func sync(using api: API) async {
        syncRequest += 1
        let request = syncRequest
        let before = pending
        guard let snapshot: ApprovalsResponse = try? await api.get("/api/approvals"),
              !Task.isCancelled, request == syncRequest else { return }
        let waiting = Set(snapshot.approvals.map(\.id))
        // A prompt first seen while the fetch was in flight can be absent from this response.
        for approval in before.values where !waiting.contains(approval.id) && pending[approval.id] == approval {
            finish(approval.done)
        }
        for approval in snapshot.approvals { receive(approval) }
    }

    func submit(_ approval: Approval, decision: String, message: String?, answers: [String: String]?,
                answerLists: [String: [String]]?, content: [String: JSONValue]?, using api: API) async {
        let id = approval.id
        guard pending[id] == approval, sending.insert(id).inserted else { return }
        errors[id] = nil
        do {
            var body: [String: Any] = ["decision": decision, "sessionId": approval.sessionId]
            if let message, !message.isEmpty { body["message"] = message }
            if let answers { body["answers"] = answers }
            if let answerLists { body["answerLists"] = answerLists }
            if let content {
                body["content"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(content))
            }
            let response: OKResponse = try await api.post("/api/approvals/\(id)", body)
            guard response.ok == true else { throw URLError(.badServerResponse) }
            finish(approval.done)
        } catch let error as APIError where error.status == 404 {
            // Another device answered, or the asking tool stopped.
            finish(approval.done)
        } catch {
            guard pending[id] == approval else { return }
            sending.remove(id)
            errors[id] = "Couldn’t confirm your answer. \(error.localizedDescription) Try again."
            // The reply could have been lost after the Mac accepted it. Check, never auto-resend.
            await sync(using: api)
        }
    }
}

private extension Approval {
    var done: ApprovalDone { ApprovalDone(id: id, sessionId: sessionId, at: at) }
}
