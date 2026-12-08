import Foundation

// Only completed, visible text is persisted; attachment payloads and tools never enter the store.
struct SavedTurn: Codable, Sendable {
    let question: String
    let answer: String
}

struct SavedChatSession: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let title: String
    let updatedAt: Date
    let turnCount: Int
}

actor ChatHistory {
    enum Scope: Equatable, Sendable {
        case general, workspace(UUID)
        fileprivate var directory: String {
            switch self { case .general: return "general"; case .workspace(let grant): return grant.uuidString }
        }
    }

    static let shared: ChatHistory = {
        #if PANEL_TEST
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #else
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Local Models", isDirectory: true)
        #endif
        return ChatHistory(root: root)
    }()

    private let root: URL
    private let fm = FileManager.default
    private let recentLimit = 50
    init(root: URL) { self.root = root }

    private func modelDirectory(_ modelID: String) throws -> URL {
        guard !modelID.isEmpty, modelID.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }) else { throw ChatFailure("Invalid model identifier for saved history.") }
        return root.appendingPathComponent("Scoped History", isDirectory: true).appendingPathComponent(modelID, isDirectory: true)
    }

    private func directory(_ modelID: String, _ scope: Scope) throws -> URL {
        try modelDirectory(modelID).appendingPathComponent(scope.directory, isDirectory: true)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    func recent(_ modelID: String, _ scope: Scope) throws -> [SavedTurn] {
        let url = try directory(modelID, scope).appendingPathComponent("recent.json")
        do { return try JSONDecoder().decode([SavedTurn].self, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    func append(_ turn: SavedTurn, modelID: String, scope: Scope) throws {
        var turns = try recent(modelID, scope)
        turns.append(turn)
        if turns.count > recentLimit { turns.removeFirst(turns.count - recentLimit) }
        try write(turns, to: directory(modelID, scope).appendingPathComponent("recent.json"))
    }

    private struct Snapshot: Codable {
        let summary: SavedChatSession
        let turns: [SavedTurn]
    }
    private struct Header: Decodable { let summary: SavedChatSession }
    private func snapshotFile(_ id: UUID, _ modelID: String, _ scope: Scope) throws -> URL {
        try directory(modelID, scope).appendingPathComponent("snapshots/\(id.uuidString).json")
    }
    func save(_ turns: [SavedTurn], modelID: String, scope: Scope) throws {
        guard let first = turns.first else { throw ChatFailure("No completed replies to save yet.") }
        let question = first.question.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = String(question.prefix(48)) + (question.dropFirst(48).isEmpty ? "" : "…")
        let summary = SavedChatSession(id: UUID(), title: title, updatedAt: Date(), turnCount: turns.count)
        try write(Snapshot(summary: summary, turns: turns), to: snapshotFile(summary.id, modelID, scope))
    }
    func sessions(_ modelID: String, _ scope: Scope) throws -> [SavedChatSession] {
        let dir = try directory(modelID, scope).appendingPathComponent("snapshots", isDirectory: true)
        let files: [URL]
        do { files = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        return try files.filter { $0.pathExtension == "json" }.map { url in
            let summary = try JSONDecoder().decode(Header.self, from: Data(contentsOf: url)).summary
            guard summary.id == UUID(uuidString: url.deletingPathExtension().lastPathComponent) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return summary
        }.sorted { $0.updatedAt > $1.updatedAt }
    }
    func load(_ id: UUID, modelID: String, scope: Scope) throws -> [SavedTurn] {
        let data = try Data(contentsOf: snapshotFile(id, modelID, scope))
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        guard snapshot.summary.id == id, snapshot.summary.turnCount == snapshot.turns.count, !snapshot.turns.isEmpty
        else { throw CocoaError(.fileReadCorruptFile) }
        return snapshot.turns
    }
    func delete(_ id: UUID, modelID: String, scope: Scope) throws {
        try fm.removeItem(at: snapshotFile(id, modelID, scope))
    }
    func clear(_ modelID: String) throws {
        let scoped = try modelDirectory(modelID)
        // Legacy data had no mode or folder identity. Never list, resume or migrate it.
        // Honor a model-wide deletion even if a Workspace permission has since been revoked.
        let legacy = root.appendingPathComponent("history", isDirectory: true)
        for url in [scoped, legacy.appendingPathComponent(modelID), legacy.appendingPathComponent("\(modelID).jsonl")] {
            do { try fm.removeItem(at: url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
        }
    }
}
