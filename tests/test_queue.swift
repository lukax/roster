import Foundation
import Darwin

// Run with a fresh CFFIXED_USER_HOME under $HOME, not under the /var symlink.
// All requests use the in-process transport; no network or real model files.
private func gguf(_ architecture: String) -> Data {
    var data = Data("GGUF".utf8)
    func number<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: n.littleEndian) { data.append(contentsOf: $0) } }
    func string(_ s: String) { number(UInt64(s.utf8.count)); data.append(contentsOf: s.utf8) }
    number(UInt32(3)); number(UInt64(1)); number(UInt64(1))
    string("general.architecture"); number(UInt32(8)); string(architecture)
    string("weight"); number(UInt32(1)); number(UInt64(16_384)); number(UInt32(0)); number(UInt64(0))
    data.append(Data(repeating: 0, count: (32 - data.count % 32) % 32 + 65_536))
    return data
}

private let fixture = gguf("llama")
private let projectorFixture = gguf("clip")
private let partialCount = 32_768

private final class QueueTransport: URLProtocol {
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func append(_ value: String) { lock.withLock { values.append(value) } }
        var requests: [String] { lock.withLock { values } }
    }
    static let log = Log()
    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QueueTransport.self]
        return config
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if let url = request.url, url.lastPathComponent.hasPrefix("mmproj-") {
            Self.log.append(url.lastPathComponent)
            let data = url.lastPathComponent == "mmproj-bad.gguf" ? fixture : projectorFixture
            let reply = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Length": "\(data.count)"])!
            client!.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
            client!.urlProtocol(self, didLoad: data)
            client!.urlProtocolDidFinishLoading(self)
            return
        }
        let range = request.value(forHTTPHeaderField: "Range")
        Self.log.append(range ?? "full")
        var headers = ["Content-Type": "application/octet-stream"]
        if range == nil { headers["Content-Length"] = "\(fixture.count)" }
        else { headers["Content-Range"] = "bytes \(partialCount)-\(fixture.count - 1)/\(fixture.count)" }
        let reply = HTTPURLResponse(url: request.url!, statusCode: range == nil ? 200 : 206, httpVersion: "HTTP/1.1", headerFields: headers)!
        client!.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: range == nil ? Data(fixture.prefix(partialCount)) : Data(fixture.dropFirst(partialCount)))
        if range != nil { client!.urlProtocolDidFinishLoading(self) }
    }
    override func stopLoading() {}
}

@main struct QueueCheck {
    struct Failure: LocalizedError { let message: String; var errorDescription: String? { message } }
    @MainActor static func waitFor(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Failure(message: "Timed out waiting for " + description) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    // Optional real-package exercise. Run inside a signed Roster.app test copy,
    // with a fresh isolated home. Reuse only the two large GGUFs via APFS clones.
    @MainActor static func splashInstall(from folder: URL, home: URL) async throws {
        let fm = FileManager.default, variant = SplashPackage.uncensored, rev = Hub.splashRevision(variant), first = variant.path
        guard Hub.supportsSplashInstall(variant) else { throw Failure(message: "Requires the signed runtime on a supported Mac") }
        let listing = HubRevision(repo: rev.repo, sha: String(repeating: "a", count: 40), files: rev.files)
        let source = Downloads.Source.splash(listing, [first])
        let destination = Hub.splashTarget(variant).deletingLastPathComponent()
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for file in rev.files {
            guard clonefile(folder.appendingPathComponent(file.path).path, destination.appendingPathComponent(file.path).path, 0) == 0
            else { throw Failure(message: "Could not clone pinned GGUF: \(errno)") }
        }
        // The fixture returns a response of the wrong size for the pinned draft.
        do {
            _ = try await Hub.installWithSplash(listing, paths: [first], configuration: QueueTransport.configuration()) { _ in }
            throw Failure(message: "Corrupt transport unexpectedly completed")
        } catch where error.localizedDescription.contains("Splash setup did not finish") {}
        precondition(Hub.alreadyInstalled(rev, paths: [first]) && !source.alreadyInstalled)
        let checkpoint = Downloads.Item(id: UUID(), source: source, state: .failed)
        let store = home.appendingPathComponent("splash-queue.json")
        try JSONEncoder().encode([checkpoint]).write(to: store)
        let downloads = Downloads(file: store)
        precondition(downloads.items.first?.state == .failed && downloads.items.first?.id == checkpoint.id)
        downloads.resume(checkpoint.id)
        let deadline = ContinuousClock.now + .seconds(300)
        while downloads.items.first?.state == .running {
            guard ContinuousClock.now < deadline else { throw Failure(message: "Splash transfer timed out") }
            try await Task.sleep(for: .milliseconds(200))
        }
        guard downloads.items.isEmpty, source.alreadyInstalled else {
            throw Failure(message: downloads.items.first?.error ?? "Missing verified Splash installation")
        }
        let id = Hub.selectedEntryIDs(rev, paths: [first]).first!
        let (ok, profile) = control("next-profile", LocalModel(id: id, name: "Qwen4", logPath: ""))
        guard ok, let next = NextStartProfile(profile, expectedPath: Hub.splashTarget(variant).path),
              next.backend == .splash, next.slots == SplashContextPreference.rotationLanes,
              next.context == SplashContextPreference.automaticCeiling else { throw Failure(message: profile) }
        print("Verified real pinned installation, interrupted companion recovery and Automatic next start: \(profile)")
    }
    // Optional offline exercise using two real, already verified packages.
    @MainActor static func draftUpgrade(legacy: URL, current: URL, home: URL) async throws {
        let variant = SplashPackage.original
        let revision = Hub.splashRevision(variant)
        let model = Hub.splashTarget(variant)
        let source = Downloads.Source.splash(revision, [variant.path])
        let folder = model.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in [variant.first, variant.second] {
            guard clonefile(legacy.appendingPathComponent("target/" + name).path, folder.appendingPathComponent(name).path, 0) == 0
            else { throw Failure(message: "Could not clone pinned GGUF: \(errno)") }
        }
        _ = try await Hub.install(revision, paths: [variant.path], configuration: QueueTransport.configuration()) { _ in }
        try SplashPackage.prepare(model: model, draft: legacy.appendingPathComponent("draft"), tokenizer: legacy.appendingPathComponent("tokenizer"))
        let store = home.appendingPathComponent("upgrade.json")
        let item = Downloads.Item(id: UUID(), source: source, state: .paused)
        try JSONEncoder().encode([item]).write(to: store)
        precondition(Hub.alreadyInstalled(revision, paths: [variant.path]))
        precondition(Downloads(file: store).items.first?.id == item.id, "Restoring an upgrade must retain the paused item")
        try SplashPackage.prepare(model: model, draft: current.appendingPathComponent("draft"), tokenizer: legacy.appendingPathComponent("tokenizer"))
        precondition(Downloads(file: store).items.isEmpty && source.alreadyInstalled, "The upgraded package must satisfy the queue")
        let vision = Downloads.Source.splash(revision, [variant.path], vision: true)
        let upgrade = Downloads.Item(id: UUID(), source: vision, state: .paused)
        try JSONEncoder().encode([upgrade]).write(to: store)
        let restored = Downloads(file: store)
        precondition(restored.items.first?.source.matches(vision) == true && !vision.matches(source))
        let status = Hub.SplashStatus(variant)
        precondition(status.targetInstalled && status.companionBytes(vision: true) == SplashPackage.visionCompanion.bytes)
        print("Verified paused upgrade recovery and completed upgrade removal")
    }

    @MainActor static func checkProjectors(home: URL) async throws {
        let repo = "fixture/vision", sha = String(repeating: "c", count: 40)
        let first = "tiny-Q4_K_M.gguf", other = "tiny-Q8_0.gguf", projector = "mmproj-tiny-F16.gguf"
        let bytes = Int64(fixture.count), extra = Int64(projectorFixture.count)
        let files = [HubFile(path: first, bytes: bytes), HubFile(path: other, bytes: bytes),
                     HubFile(path: projector, bytes: extra)]
        let revision = HubRevision(repo: repo, sha: sha, files: files)
        let fm = FileManager.default, root = Hub.models.appendingPathComponent("Hub/\(repo)/\(sha)")
        let url = root.appendingPathComponent(projector)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for path in [first, other] { try fixture.write(to: root.appendingPathComponent(path)) }
        let original = QueueTransport.log.requests
        let text = Downloads.Source.catalog(revision, [first])
        let vision = Downloads.Source.catalog(revision, [first, projector])
        func receipt(_ path: String) -> Hub.RegistryEntry? {
            let key = ModelFolderGrant.registryKey(for: root.appendingPathComponent(path).path)
            return Hub.registryEntry(at: Hub.models.appendingPathComponent("LocalModels/installed/\(key).json"))
        }
        func review(_ path: String) throws -> Hub.ModelRemovalPlan {
            let weights = root.appendingPathComponent(path).path
            return try Hub.removalPlan(for: "hub-" + ModelFolderGrant.registryKey(for: weights), weightsPath: weights, sourceRoot: nil)
        }
        _ = try await Hub.install(revision, paths: [first], configuration: QueueTransport.configuration()) { _ in }
        precondition(text.alreadyInstalled && !vision.alreadyInstalled && !text.matches(vision))
        precondition(QueueTransport.log.requests == original && !fm.fileExists(atPath: url.path) && receipt(first)?.mmprojPath == nil)
        for paths in [[], [projector]] {
            precondition(Hub.selectedEntryIDs(revision, paths: paths).isEmpty)
        }
        for candidate in [HubFile(path: "mmproj-F16.gguf", bytes: extra), HubFile(path: "sub/mmproj-tiny.gguf", bytes: extra),
                          HubFile(path: "mmproj-other.gguf", bytes: extra), HubFile(path: projector, bytes: 0)] {
            let listing = HubRevision(repo: repo, sha: sha, files: [files[0], candidate])
            precondition(Hub.pairedProjector(for: first, in: listing) == nil)
            precondition(Hub.selectedEntryIDs(listing, paths: [first, candidate.path]).isEmpty)
        }
        let ambiguous = HubRevision(repo: repo, sha: sha, files: files + [HubFile(path: "mmproj-tiny-Q8_0.gguf", bytes: -1)])
        precondition(Hub.pairedProjector(for: first, in: ambiguous) == nil)
        precondition(Hub.selectedEntryIDs(ambiguous, paths: [first, projector]).isEmpty)

        let store = home.appendingPathComponent("vision-queue.json")
        let upgrade = Downloads.Item(id: UUID(), source: vision)
        try JSONEncoder().encode([Downloads.Item(id: UUID(), source: text), upgrade]).write(to: store)
        let restored = Downloads(file: store, configuration: QueueTransport.configuration)
        precondition(restored.items.map(\.id) == [upgrade.id] && restored.items[0].source.matches(vision))
        precondition(QueueTransport.log.requests == original)
        restored.resume(upgrade.id)
        try await waitFor("projector upgrade") { restored.items.isEmpty || restored.items.first?.state == .failed }
        guard restored.items.isEmpty, vision.alreadyInstalled else { throw Failure(message: restored.items.first?.error ?? "Vision upgrade lost") }
        precondition(receipt(first)?.mmprojPath == url.path && receipt(first)?.mmprojBytes == extra)
        let stalePlan = try review(first)
        precondition(stalePlan.totalBytes == bytes + extra)
        _ = try await Hub.install(revision, paths: [first, other, projector], configuration: QueueTransport.configuration()) { transfer in
            precondition(transfer.total == 2 * bytes + extra)
        }
        precondition(QueueTransport.log.requests == original + [projector] && receipt(other)?.mmprojPath == url.path)
        do {
            try Hub.trashManagedModel(stalePlan, drain: { _ in preconditionFailure("Stopped a model after ownership changed") },
                                      moveToTrash: { _ in preconditionFailure("Moved a newly shared projector") })
            throw Failure(message: "Accepted stale projector ownership")
        } catch where error.localizedDescription.contains("reviewed files changed") {}
        let shared = try review(first)
        precondition(shared.totalBytes == bytes)
        try Hub.trashManagedModel(shared, drain: { _ in }, moveToTrash: { try fm.moveItem(at: $0, to: home.appendingPathComponent("first-trash")) })
        precondition(Hub.alreadyInstalled(revision, paths: [other, projector]))
        let last = try review(other), trash = home.appendingPathComponent("last-trash")
        precondition(last.totalBytes == bytes + extra)
        try Hub.trashManagedModel(last, drain: { _ in }, moveToTrash: { try fm.moveItem(at: $0, to: trash) })
        let recovered = try Data(contentsOf: trash.appendingPathComponent("Weights/\(projector)"))
        precondition(!fm.fileExists(atPath: url.path) && recovered == projectorFixture)

        let bad = "mmproj-bad.gguf", model = "bad.gguf"
        let invalid = HubRevision(repo: repo, sha: sha, files: [HubFile(path: model, bytes: bytes), HubFile(path: bad, bytes: bytes)])
        try fixture.write(to: root.appendingPathComponent(model))
        do {
            _ = try await Hub.install(invalid, paths: [model, bad], configuration: QueueTransport.configuration()) { _ in }
            throw Failure(message: "Accepted model weights as a CLIP projector")
        } catch where error.localizedDescription.contains("Invalid multimodal projector") {}
        precondition(receipt(model) == nil && !fm.fileExists(atPath: root.appendingPathComponent(bad).path))
    }

    @MainActor static func main() async throws {
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"], FileManager.default.homeDirectoryForCurrentUser.path == home, !FileManager.default.fileExists(atPath: home + "/Models") else { throw Failure(message: "Requires a fresh isolated home") }
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--draft-upgrade" {
            try await draftUpgrade(legacy: URL(fileURLWithPath: CommandLine.arguments[2]),
                                   current: URL(fileURLWithPath: CommandLine.arguments[3]), home: URL(fileURLWithPath: home))
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--splash-fixture" {
            try await splashInstall(from: URL(fileURLWithPath: CommandLine.arguments[2]), home: URL(fileURLWithPath: home))
            return
        }
        let repo = "fixture/offline", path = "models/tiny.gguf"
        let bytes = Int64(fixture.count)
        let rev = HubRevision(repo: repo, sha: String(repeating: "a", count: 40), files: [HubFile(path: path, bytes: bytes)])
        let store = URL(fileURLWithPath: home).appendingPathComponent("queue.json")
        @MainActor func load() -> Downloads { Downloads(file: store, configuration: QueueTransport.configuration) }
        let variant = SplashPackage.original
        let text = Downloads.Source.splash(Hub.splashRevision(variant), [variant.path])
        let vision = Downloads.Source.splash(Hub.splashRevision(variant), [variant.path], vision: true)
        let paused = [text, vision].map { Downloads.Item(id: UUID(), source: $0, state: .paused) }
        try JSONEncoder().encode(paused).write(to: store)
        let restoredSplash = load()
        precondition(restoredSplash.items.count == 2 && restoredSplash.items[0].source.matches(text)
                     && restoredSplash.items[1].source.matches(vision) && !restoredSplash.items[1].source.matches(text))
        for row in paused { restoredSplash.dismiss(row.id) }
        let first = load()
        let id = first.start(.catalog(rev, [path])) { _ in }
        try await waitFor("partial bytes") {
            guard let job = first.items.first, job.state != .failed else { return true }
            return job.progress.map { $0.received > 0 && $0.received < $0.total } ?? false
        }
        guard let job = first.items.first, job.state == .running else {
            throw Failure(message: first.items.first?.error ?? "Download finished before the pause")
        }
        guard first.blocksUpdateRestart else { throw Failure(message: "Update could interrupt a partial download") }
        first.pause(id)
        guard first.blocksUpdateRestart else { throw Failure(message: "Pause must finish before restarting") }
        try await waitFor("paused worker") { first.items.first?.state == .paused }
        guard !first.blocksUpdateRestart else { throw Failure(message: "A paused download blocked an idle update") }
        let saved = first.items[0].progress!.received
        guard saved > 0, !FileManager.default.fileExists(atPath: home + "/Models/Hub/" + repo + "/" + rev.sha + "/" + path) else { throw Failure(message: "Partial exposed as finished") }
        var checkpoint = first.items[0]
        checkpoint.state = .running // Simulate death before the last state checkpoint.
        func crashCheckpoint() throws { try JSONEncoder().encode([checkpoint]).write(to: store, options: .atomic) }
        try crashCheckpoint()
        let restored = load()
        guard restored.items.count == 1, restored.items[0].id == id, restored.items[0].state == .paused, restored.items[0].progress == nil,
              QueueTransport.log.requests == ["full"] else { throw Failure(message: "Restore must not start a worker or display stale progress") }
        restored.resume(id)
        try await waitFor("resumed transfer") { restored.items.isEmpty || restored.items.first?.state == .failed }
        guard restored.items.isEmpty else { throw Failure(message: restored.items[0].error ?? "Transfer failed") }
        guard !restored.blocksUpdateRestart else { throw Failure(message: "A completed download blocked an idle update") }
        let file = URL(fileURLWithPath: home).appendingPathComponent("Models/Hub/" + repo + "/" + rev.sha + "/" + path)
        guard try Data(contentsOf: file) == fixture, load().items.isEmpty, QueueTransport.log.requests == ["full", "bytes=\(partialCount)-"],
              Hub.installedEntry(file.path, sizes: [bytes]) else { throw Failure(message: "Wrong final file, manifest or resumed request") }

        let registry = Hub.models.appendingPathComponent("LocalModels/installed")
        let records = try FileManager.default.contentsOfDirectory(at: registry, includingPropertiesForKeys: nil)
        struct Record: Decodable { let path: String, sizes: [Int64] }
        guard records.count == 1, let registryFile = records.first else { throw Failure(message: "Expected one registry entry") }
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: registryFile))
        guard record.path == file.path, record.sizes == [bytes] else { throw Failure(message: "Expected pinned file size in registry") }
        try crashCheckpoint()
        guard load().items.isEmpty, try JSONDecoder().decode([Downloads.Item].self, from: Data(contentsOf: store)).isEmpty else { throw Failure(message: "Committed transfer reappeared after relaunch") }
        try FileManager.default.removeItem(at: registryFile)
        try crashCheckpoint()
        let repair = load()
        guard repair.items.first?.state == .paused else { throw Failure(message: "Lost an unregistered model's installation intent") }
        repair.resume(id)
        try await waitFor("offline registry repair") { repair.items.isEmpty || repair.items.first?.state == .failed }
        guard repair.items.isEmpty, FileManager.default.fileExists(atPath: registryFile.path),
              QueueTransport.log.requests.count == 2 else { throw Failure(message: "Did not recover missing registration offline") }

        let folder = file.deletingLastPathComponent()
        // A same-size payload with a GGUF filename is not an installed model.
        let badPath = "models/not-weights.gguf"
        let badRevision = HubRevision(repo: repo, sha: rev.sha, files: [HubFile(path: badPath, bytes: bytes)])
        try Data(repeating: 0, count: fixture.count).write(to: folder.appendingPathComponent("not-weights.gguf"))
        guard !Hub.alreadyInstalled(badRevision, paths: [badPath]) else { throw Failure(message: "Invalid weights discarded the installation intent") }
        do {
            _ = try await Hub.install(badRevision, paths: [badPath], configuration: QueueTransport.configuration()) { _ in }
            throw Failure(message: "Invalid weights reported as installed")
        } catch where error.localizedDescription.contains("not a runnable GGUF model") {}
        let shard1 = folder.appendingPathComponent("split-00001-of-00002.gguf"), shard2 = folder.appendingPathComponent("split-00002-of-00002.gguf")
        var metadataShard = fixture
        metadataShard.replaceSubrange(8..<16, with: repeatElement(UInt8(0), count: 8))
        try metadataShard.write(to: shard1) // Pinned DeepSeek models use a tensor-free first shard.
        guard !Hub.installedEntry(shard1.path, sizes: [bytes, bytes]) else { throw Failure(message: "Missing shard treated as installed") }
        try fixture.write(to: shard2)
        guard Hub.installedEntry(shard1.path, sizes: [bytes, bytes]), Hub.installedEntry(shard1.path),
              !Hub.installedEntry(shard2.path, sizes: [bytes, bytes]) else { throw Failure(message: "Invalid split family entry handling") }
        try fixture.dropLast().write(to: shard2)
        guard !Hub.installedEntry(shard1.path, sizes: [bytes, bytes]) else { throw Failure(message: "Truncated sibling treated as installed") }
        try Data(repeating: 0, count: fixture.count).write(to: shard2)
        guard !Hub.installedEntry(shard1.path), !Hub.installedEntry(shard1.path, sizes: [bytes, bytes]) else { throw Failure(message: "Invalid GGUF header accepted") }
        try await checkProjectors(home: URL(fileURLWithPath: home))
        let fifo = registry.appendingPathComponent("bad.json")
        guard mkfifo(fifo.path, 0o600) == 0, Hub.registryEntry(at: fifo) == nil else { throw Failure(message: "Nonregular registry entry must not block discovery") }

        let valid = Downloads.Item(id: UUID(), source: .starter("qwen"))
        var mixed = Data("[null,".utf8)
        mixed.append(try JSONEncoder().encode(valid)); mixed.append(contentsOf: "]".utf8)
        try mixed.write(to: store)
        let salvage = load()
        salvage.save()
        guard salvage.items.map(\.id) == [valid.id], salvage.storageError != nil, try Data(contentsOf: store) == mixed else { throw Failure(message: "Damaged row lost a valid paused job or overwrote its checkpoint") }
        salvage.dismiss(valid.id)
        let backups = try FileManager.default.contentsOfDirectory(at: store.deletingLastPathComponent(), includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("downloads-unreadable-") }
        guard let backup = backups.first, try Data(contentsOf: backup) == mixed, load().items.isEmpty else { throw Failure(message: "Damaged checkpoint was not preserved before dismissing a job") }

        let damaged = Data("unreadable checkpoint".utf8)
        try damaged.write(to: store)
        let damagedQueue = load()
        damagedQueue.save() // Also called on applicationWillTerminate.
        guard damagedQueue.storageError != nil, try Data(contentsOf: store) == damaged else { throw Failure(message: "Overwrote an unreadable queue") }
        print("Verified offline restore, pause/resume, stale jobs, registry repair and partial model handling.")
    }
}
