import Foundation

/// Browser clients get a capability for one existing general conversation, not a model API proxy.
@MainActor final class SharedWebChat {
    private struct Grant {
        weak var session: ChatSession?
        var activeUntil: ContinuousClock.Instant
    }
    private var grants: [UUID: Grant] = [:]
    private let now: () -> ContinuousClock.Instant
    var suspendedForUpdate = false

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) { self.now = now }

    // Hidden tabs poll less often and browsers can throttle their timers to once a minute.
    private var activityDeadline: ContinuousClock.Instant { now() + .seconds(120) }

    var blocksUpdateRestart: Bool {
        let instant = now()
        return grants.contains { id, grant in grant.activeUntil > instant && grant.session?.conversationID == id }
    }

    private lazy var http = WebChatHTTP { [weak self] method, target, token, body in
        self?.respond(method, target, token, body) ?? (410, Data())
    }

    func url(for session: ChatSession) async throws -> URL {
        guard !suspendedForUpdate else { throw URLError(.resourceUnavailable) }
        guard session.mode == .general, !session.invalidated else { throw URLError(.noPermissionsToReadFile) }
        let id = session.conversationID
        let port = try await http.start()
        guard !suspendedForUpdate else { throw URLError(.resourceUnavailable) }
        guard !session.invalidated, session.conversationID == id else { throw URLError(.cancelled) }
        grants = grants.filter { $0.value.session?.conversationID == $0.key }
        grants[id] = Grant(session: session, activeUntil: activityDeadline)
        return URL(string: "http://127.0.0.1:\(port)/#\(id.uuidString.lowercased())")!
    }

    private struct Message: Encodable { let id: UUID, kind: String, text: String, blocks: [ChatMarkdown.Block]? }
    private struct State: Encodable { let revision: String, model: String, busy: Bool, status: String?, entries: [Message] }
    private struct Send: Decodable { let text: String }

    private func respond(_ method: String, _ target: String, _ token: String, _ body: Data) -> (Int, Data) {
        guard let id = UUID(uuidString: token), let session = grants[id]?.session,
              !session.invalidated, session.conversationID == id, session.mode == .general else { return (410, Data()) }
        guard !suspendedForUpdate else { return (503, Data()) }
        grants[id]?.activeUntil = activityDeadline // A 204 poll is just as live as a changed transcript.
        let busy = session.status != nil
        switch (method, target.split(separator: "?", maxSplits: 1).first) {
        case ("GET", "/state"):
            let last = session.entries.last
            let revision = "\(session.entries.count)-\(last?.id.uuidString ?? "empty")-\(last?.revision ?? 0)-\(session.statusRevision)"
            if target == "/state?since=" + revision { return (204, Data()) }
            let entries = session.entries.map { Message(id: $0.id, kind: $0.kind.rawValue, text: $0.text, blocks: $0.blocks) }
            do { return (200, try JSONEncoder().encode(State(revision: revision, model: session.modelName, busy: busy, status: session.status, entries: entries))) }
            catch { return (500, Data()) }
        case ("POST", "/send"):
            guard !busy else { return (409, Data()) }
            guard let payload = try? JSONDecoder().decode(Send.self, from: body), payload.text.utf8.count <= 8192,
                  session.sendMessage(payload.text) else { return (400, Data()) }
            return (204, Data())
        case ("POST", "/stop"):
            session.cancel(); return (204, Data())
        default: return (404, Data())
        }
    }
}
