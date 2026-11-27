import Foundation

/// Browser clients get a capability for one existing general conversation, not a model API proxy.
@MainActor final class SharedWebChat {
    private final class Grant {
        weak var session: ChatSession?
        init(_ session: ChatSession) { self.session = session }
    }
    private var grants: [UUID: Grant] = [:]
    private lazy var http = WebChatHTTP { [weak self] method, target, token, body in
        self?.respond(method, target, token, body) ?? (410, Data())
    }

    func url(for session: ChatSession) async throws -> URL {
        guard session.mode == .general, !session.invalidated else { throw URLError(.noPermissionsToReadFile) }
        let id = session.conversationID
        let port = try await http.start()
        guard !session.invalidated, session.conversationID == id else { throw URLError(.cancelled) }
        grants = grants.filter { $0.value.session?.conversationID == $0.key }
        if grants[id] == nil { grants[id] = Grant(session) }
        return URL(string: "http://127.0.0.1:\(port)/#\(id.uuidString.lowercased())")!
    }

    private struct Message: Encodable { let id: UUID, kind: String, text: String, blocks: [ChatMarkdown.Block]? }
    private struct State: Encodable { let revision: String, model: String, busy: Bool, status: String?, entries: [Message] }
    private struct Send: Decodable { let text: String }

    private func respond(_ method: String, _ target: String, _ token: String, _ body: Data) -> (Int, Data) {
        guard let id = UUID(uuidString: token), let session = grants[id]?.session,
              !session.invalidated, session.conversationID == id, session.mode == .general else { return (410, Data()) }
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
