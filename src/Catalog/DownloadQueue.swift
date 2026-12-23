import Foundation
import Combine

@MainActor final class Downloads: ObservableObject {
    static let shared = Downloads()
    enum Source: Codable {
        case starter(String)
        case catalog(HubRevision, [String])
        // Older saved jobs omit vision and must resume as text-only.
        case splash(HubRevision, [String], vision: Bool? = nil)
        var catalogSelection: (HubRevision, [String])? {
            switch self {
            case .starter: return nil
            case let .catalog(revision, paths), let .splash(revision, paths, _): return (revision, paths)
            }
        }
        // A Splash review can mix one pinned target with other variants at the
        // browsed revision. Track the actual installed model IDs, not just the listing.
        var installations: [(HubRevision, [String])] {
            guard let (revision, paths) = catalogSelection else { return [] }
            guard case .splash = self, let variant = Hub.splashVariant(revision) else { return [(revision, paths)] }
            let others = paths.filter { $0 != variant.path }
            return [(Hub.splashRevision(variant), [variant.path])] + (others.isEmpty ? [] : [(revision, others)])
        }
        var name: String {
            switch self {
            case .starter(let id): return StarterModel.defaults.first { $0.id == id }?.name ?? id
            case .catalog(let revision, _), .splash(let revision, _, _): return revision.repo
            }
        }
        func matches(_ other: Source) -> Bool {
            switch (self, other) {
            case let (.starter(a), .starter(b)): return a == b
            case let (.splash(a, paths, vision), .splash(b, otherPaths, otherVision)):
                return a.repo == b.repo && a.sha == b.sha && paths == otherPaths && (vision == true) == (otherVision == true)
            case let (.catalog(a, paths), .catalog(b, otherPaths)):
                return a.repo == b.repo && a.sha == b.sha && paths == otherPaths
            default: return false
            }
        }
        var alreadyInstalled: Bool {
            switch self {
            case .starter(let id): return StarterModel.defaults.first { $0.id == id }?.installed(in: Hub.models) == true
            case .catalog(let revision, let paths): return Hub.alreadyInstalled(revision, paths: paths)
            case .splash(let revision, _, let vision):
                guard let variant = Hub.splashVariant(revision),
                      let package = try? SplashPackage(validating: Hub.splashTarget(variant)) else { return false }
                // An older draft can serve offline but does not complete a requested upgrade.
                return package.currentDraft && (vision != true || package.hasVision)
                    && installations.allSatisfy { Hub.alreadyInstalled($0.0, paths: $0.1) }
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
    private struct SavedRow: Decodable {
        let item: Item?
        init(from decoder: Decoder) { item = try? Item(from: decoder) }
    }
    @Published private(set) var items: [Item] = []
    @Published private(set) var storageError: String?
    private let file: URL
    private static let maximumStoreBytes = 128 << 20
    private var cachedEntries = [UUID: Set<String>]()
    private let configuration: () -> URLSessionConfiguration
    private var unreadableStore = false
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var generations: [UUID: UUID] = [:]
    private var nextCheckpoint = ContinuousClock.now
    private var callbacks: [UUID: (URL) -> Void] = [:]
    init(file: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Local Models/downloads.json"),
         configuration: @escaping () -> URLSessionConfiguration = { .ephemeral }) {
        self.configuration = configuration
        self.file = file
        do {
            let rows = try JSONDecoder().decode([SavedRow].self, from: readLocalModelRecord(file, upTo: Self.maximumStoreBytes))
            // Restore intent, never workers. A damaged row must not hide healthy jobs.
            var restored: [Item] = [], seen = Set<UUID>(), invalid = 0
            for row in rows {
                guard var item = row.item, seen.insert(item.id).inserted else { invalid += 1; continue }
                guard !item.source.alreadyInstalled else { continue }
                if item.state != .failed { item.state = .paused; item.error = nil }
                item.progress = nil // The files may have changed since the checkpoint.
                restored.append(item)
            }
            items = restored
            if invalid > 0 {
                unreadableStore = true
                storageError = "\(invalid) saved download record(s) could not be restored from \(file.path). Other downloads are available."
                ModelActivity.shared.record("Some saved downloads could not be restored.", error: true)
            } else if restored.count != rows.count { save() }
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
        } catch {
            unreadableStore = true
            storageError = "Cannot read saved downloads at \(file.path): \(error.localizedDescription)"
            ModelActivity.shared.record("Could not restore the download queue.", error: true)
        }
    }
    func save() { persist(userAction: false) }
    private func persist(userAction: Bool) {
        do {
            if unreadableStore {
                // Quit also checkpoints. Only a queue action may replace a damaged store.
                guard userAction else { return }
                let type = try FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
                guard type == .typeRegular else { throw CocoaError(.fileWriteFileExists) }
                let backup = file.deletingLastPathComponent().appendingPathComponent("downloads-unreadable-\(UUID().uuidString).json")
                try FileManager.default.copyItem(at: file, to: backup)
                unreadableStore = false
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(items)
            guard data.count <= Self.maximumStoreBytes else { throw CocoaError(.fileReadTooLarge) }
            try data.write(to: file, options: .atomic)
            storageError = nil
        } catch {
            let detail = "Download queue could not be saved: \(error.localizedDescription)"
            if storageError != detail { ModelActivity.shared.record("Could not save the download queue.", error: true) }
            storageError = detail
        }
    }
    func entryIDs(for item: Item) -> Set<String> {
        guard item.source.catalogSelection != nil else { return [] }
        if let entries = cachedEntries[item.id] { return entries }
        let entries = item.source.installations.reduce(into: Set<String>()) {
            $0.formUnion(Hub.selectedEntryIDs($1.0, paths: $1.1))
        }
        cachedEntries[item.id] = entries
        return entries
    }

    // Reserve before dispatching the off-main stop/Trash operation. A download
    // may include this installed quant alongside other files not installed yet.
    private var removing: String?
    var blocksUpdateRestart: Bool { !tasks.isEmpty || removing != nil }
    private func includes(_ item: Item, modelID: String) -> Bool {
        item.source.matches(.starter(modelID)) || entryIDs(for: item).contains(modelID)
    }
    func hasDownload(for modelID: String) -> Bool { items.contains { includes($0, modelID: modelID) } }
    func reserveRemoval(_ id: String) -> Bool {
        guard removing == nil, !hasDownload(for: id) else { return false }
        removing = id; return true
    }
    func finishRemoval() { removing = nil }
    @discardableResult func start(_ source: Source, installed: @escaping (URL) -> Void) -> UUID {
        let existing = items.first { $0.source.matches(source) }?.id
        let id = existing ?? UUID()
        if existing == nil { items.append(Item(id: id, source: source)) }
        callbacks[id] = installed
        begin(id, resumed: existing != nil)
        return id
    }
    func resume(_ id: UUID) { begin(id, resumed: true) }
    private func begin(_ id: UUID, resumed: Bool) {
        guard tasks[id] == nil, let i = items.firstIndex(where: { $0.id == id }) else { return }
        if let removing, includes(items[i], modelID: removing) {
            items[i].state = .failed
            items[i].error = "Model removal is in progress. Retry this download when removal finishes."
            persist(userAction: true); return
        }
        let source = items[i].source, generation = UUID()
        // Catalog IDs and saved rows can contain arbitrary input. Use a local queue
        // identifier, not a repository, selected filename, or network error.
        let label: String
        if case .starter(let key) = source, let model = StarterModel.defaults.first(where: { $0.id == key }) {
            label = model.name
        } else { label = "Download \(id.uuidString.prefix(8))" }
        generations[id] = generation
        items[i].state = .running; items[i].error = nil; persist(userAction: true)
        ModelActivity.shared.record(resumed ? "Download resumed." : "Download started.", model: label)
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
                    url = try await Hub.installStarter(m, configuration: configuration(), progress: update)
                case .catalog(let revision, let paths):
                    url = try await Hub.install(revision, paths: paths, configuration: configuration(), progress: update)
                case .splash(let revision, let paths, let vision):
                    url = try await Hub.installWithSplash(revision, paths: paths, vision: vision == true,
                                                          configuration: configuration(), progress: update)
                }
                ModelActivity.shared.record("Download finished.", model: label)
                items.removeAll { $0.id == id }; cachedEntries[id] = nil; callbacks.removeValue(forKey: id)?(url)
            } catch {
                if let index = items.firstIndex(where: { $0.id == id }) {
                    items[index].state = Task.isCancelled ? .paused : .failed
                    items[index].error = Task.isCancelled ? nil : error.localizedDescription
                    ModelActivity.shared.record(Task.isCancelled ? "Download paused." : "Download failed.",
                                                model: label, error: !Task.isCancelled)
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
        items.removeAll { $0.id == id }; cachedEntries[id] = nil; callbacks[id] = nil; persist(userAction: true)
    }
}
