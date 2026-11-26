import Foundation
import Combine

@MainActor final class Downloads: ObservableObject {
    static let shared = Downloads()
    enum Source: Codable {
        case starter(String)
        case catalog(HubRevision, [String])
        var name: String {
            switch self {
            case .starter(let id): return StarterModel.defaults.first { $0.id == id }?.name ?? id
            case .catalog(let revision, _): return revision.repo
            }
        }
        func matches(_ other: Source) -> Bool {
            switch (self, other) {
            case let (.starter(a), .starter(b)): return a == b
            case let (.catalog(a, paths), .catalog(b, otherPaths)): return a.repo == b.repo && a.sha == b.sha && paths == otherPaths
            default: return false
            }
        }
    }
    enum State: String, Codable { case running, pausing, paused, failed }
    struct Item: Identifiable, Codable {
        let id: UUID, source: Source
        var state: State = .paused
        var progress: Hub.Transfer?
        var error: String?
    }
    @Published private(set) var items: [Item] = []
    @Published private(set) var storageError: String?
    private let file: URL
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var generations: [UUID: UUID] = [:]
    private var nextCheckpoint = ContinuousClock.now
    private var callbacks: [UUID: (URL) -> Void] = [:]
    init(file: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Local Models/downloads.json")) {
        self.file = file
        do {
            items = try JSONDecoder().decode([Item].self, from: Data(contentsOf: file))
            for i in items.indices where items[i].state != .failed { items[i].state = .paused }
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
        } catch { storageError = "Cannot read saved downloads: \(error.localizedDescription)" }
    }
    func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(items).write(to: file, options: .atomic)
            storageError = nil
        } catch { storageError = "Download queue could not be saved: \(error.localizedDescription)" }
    }
    @discardableResult func start(_ source: Source, installed: @escaping (URL) -> Void) -> UUID {
        let id = items.first { $0.source.matches(source) }?.id ?? UUID()
        if !items.contains(where: { $0.id == id }) { items.append(Item(id: id, source: source)) }
        callbacks[id] = installed
        resume(id)
        return id
    }
    func resume(_ id: UUID) {
        guard tasks[id] == nil, let i = items.firstIndex(where: { $0.id == id }) else { return }
        let source = items[i].source, generation = UUID()
        generations[id] = generation
        items[i].state = .running; items[i].error = nil; save()
        tasks[id] = Task { [self] in
            defer { tasks[id] = nil; generations[id] = nil; save() }
            let update: @Sendable (Hub.Transfer) -> Void = { progress in
                Task { @MainActor in
                    guard self.generations[id] == generation, let index = self.items.firstIndex(where: { $0.id == id }) else { return }
                    self.items[index].progress = progress
                    if ContinuousClock.now >= self.nextCheckpoint {
                        self.nextCheckpoint = .now + .seconds(15)
                        self.save()
                    }
                }
            }
            do {
                let url: URL
                switch source {
                case .starter(let key):
                    guard let m = StarterModel.defaults.first(where: { $0.id == key }) else { throw CocoaError(.fileNoSuchFile) }
                    url = try await Hub.installStarter(m, progress: update)
                case .catalog(let revision, let paths): url = try await Hub.install(revision, paths: paths, progress: update)
                }
                items.removeAll { $0.id == id }; callbacks.removeValue(forKey: id)?(url)
            } catch {
                if let index = items.firstIndex(where: { $0.id == id }) {
                    items[index].state = Task.isCancelled ? .paused : .failed
                    items[index].error = Task.isCancelled ? nil : error.localizedDescription
                }
            }
        }
    }
    func pause(_ id: UUID) {
        guard let task = tasks[id], let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].state = .pausing; task.cancel()
    }
    func dismiss(_ id: UUID) {
        guard tasks[id] == nil else { return }
        items.removeAll { $0.id == id }; callbacks[id] = nil; save()
    }
}
