import Foundation
import Darwin
import Network

@main
struct TestModelDelete {
    static func fail(_ message: String) -> Never {
        fputs("test_model_delete: \(message)\n", stderr)
        exit(1)
    }

    static func expect(_ condition: Bool, _ message: String) {
        if !condition { fail(message) }
    }

    static func refused(_ message: String, _ action: () throws -> Void) {
        do { try action(); fail(message) } catch { }
    }

    // Real sockets: a redirect must not replay even a POST to a second local
    // path, and subsequent requests in the same session must not carry cookies.
    private static func checkLoopbackTransport() async throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let fixture = try NWListener(using: params)
        let queue = DispatchQueue(label: "roster.tests.loopback")
        @Sendable func receive(_ connection: NWConnection, _ prefix: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { bytes, _, eof, error in
                var data = prefix
                if let bytes { data.append(bytes) }
                guard error == nil, data.count <= 8192 else { connection.cancel(); return }
                let request = String(decoding: data, as: UTF8.self)
                let post = request.hasPrefix("POST ")
                guard request.contains("\r\n\r\n"), !post || request.hasSuffix("prompt") else {
                    if eof { connection.cancel() } else { receive(connection, data) }
                    return
                }
                let response: String
                if request.hasPrefix("POST /redirect ") {
                    response = "307 Temporary Redirect\r\nLocation: /sink\r\nContent-Length: 0\r\n\r\n"
                } else if request.hasPrefix("GET /cookie ") {
                    let cookie = request.lowercased().contains("\r\ncookie:") ? "yes" : "no"
                    response = "200 OK\r\nSet-Cookie: roster=secret; Path=/\r\n\r\n\(cookie)"
                } else {
                    response = "200 OK\r\n\r\nlonger"
                }
                connection.send(content: Data("HTTP/1.1 \(response)".utf8), contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        fixture.newConnectionHandler = { connection in connection.start(queue: queue); receive(connection, Data()) }
        let ports = AsyncThrowingStream<UInt16, Error> { events in
            fixture.stateUpdateHandler = { [weak fixture] state in
                switch state {
                case .ready:
                    if let port = fixture?.port { events.yield(port.rawValue) }
                    events.finish()
                case .failed(let error), .waiting(let error): events.finish(throwing: error)
                default: break
                }
            }
        }
        defer { fixture.cancel() }
        fixture.start(queue: queue)
        var iterator = ports.makeAsyncIterator()
        guard let port = try await iterator.next() else { fail("could not bind loopback fixture") }
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let session = LoopbackHTTP.session(timeout: 3)
        defer { session.invalidateAndCancel() }
        var post = URLRequest(url: base.appendingPathComponent("redirect"))
        post.httpMethod = "POST"
        post.httpBody = Data("prompt".utf8)
        let (_, reply) = try await session.data(for: post)
        expect((reply as? HTTPURLResponse)?.statusCode == 307, "never follow a prompt redirect")
        for _ in 0..<2 {
            let received = try await LoopbackHTTP.data(from: base.appendingPathComponent("cookie"), session: session, limit: 8)
            expect(received == Data("no".utf8), "loopback requests must not send server cookies")
        }
        do {
            _ = try await LoopbackHTTP.data(from: base.appendingPathComponent("unframed"), session: session, limit: 2)
            fail("reject an oversized response even without Content-Length")
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum { }
    }

    // Exercise the planner's stat-based receipt contract on sparse local fixtures.
    // No real weights are read, copied, downloaded or sent to the user's Trash.
    private static func checkPreparedRemoval(root: URL, control: URL, home: URL, vision: Bool) throws {
        let fm = FileManager.default, folder = root.appendingPathComponent(vision ? "Hub/org/vision" : "Hub/org/prepared")
        let variant = vision ? SplashPackage.original.withVision : SplashPackage.original
        let shard = folder.appendingPathComponent(variant.first)
        let bundle = shard.appendingPathExtension("splash")
        let privateMode: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        for path in ["target", "tokenizer", "draft"] + (vision ? ["vision"] : []) {
            try fm.createDirectory(at: bundle.appendingPathComponent(path), withIntermediateDirectories: true, attributes: privateMode)
        }
        try fm.setAttributes(privateMode, ofItemAtPath: bundle.path)
        func sparse(_ url: URL, bytes: Int64) throws {
            try Data().write(to: url)
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.truncate(atOffset: UInt64(bytes))
        }
        for (path, asset) in variant.assets {
            try sparse(bundle.appendingPathComponent(path), bytes: asset.bytes)
            if path.hasPrefix("target/") { try sparse(folder.appendingPathComponent(String(path.dropFirst(7))), bytes: asset.bytes) }
        }
        try variant.descriptor.write(to: bundle.appendingPathComponent("model.json"))
        let key = ModelFolderGrant.registryKey(for: shard.path), id = "hub-" + key
        try JSONEncoder().encode(Hub.RegistryEntry(name: "fixture", path: shard.path, sizes: nil))
            .write(to: control.appendingPathComponent("installed/\(key).json"))
        func review() throws -> Hub.ModelRemovalPlan {
            try Hub.removalPlan(for: id, weightsPath: shard.path, sourceRoot: nil, root: root)
        }
        refused("a similarly named directory without a receipt must not authorize Trash") { _ = try review() }
        let receipt = SplashPackage.receipt(shard)
        try fm.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: privateMode)
        try JSONEncoder().encode(SplashPackage.inventory(root: bundle, model: shard)).write(to: receipt)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: receipt.path)
        let plan = try review()
        expect(plan.packageFileCount == variant.assets.count + 1, "missing prepared assets in removal review")
        let extra = bundle.appendingPathComponent("unrelated-note")
        refused("a new unreviewed file must invalidate prepared removal") {
            try Hub.trashManagedModel(plan, drain: { _ in try Data([1]).write(to: extra) },
                                      moveToTrash: { _ in fail("trashed a changed package") })
        }
        expect(try Data(contentsOf: extra) == Data([1]), "user file lost on refused removal")
        try fm.removeItem(at: extra)
        let trashed = home.appendingPathComponent(vision ? "Vision removal" : "Prepared removal")
        try Hub.trashManagedModel(try review(), drain: { _ in }, moveToTrash: { try fm.moveItem(at: $0, to: trashed) })
        expect(!fm.fileExists(atPath: bundle.path) && !fm.fileExists(atPath: receipt.path) &&
               fm.fileExists(atPath: trashed.appendingPathComponent(variant.directoryName + "/draft/model.safetensors").path),
               "verified prepared bundle must be recoverable in Trash without leaving a duplicate library entry")
        if vision {
            let projector = trashed.appendingPathComponent(variant.directoryName + "/" + SplashPackage.visionCompanion.destination)
            expect(fm.fileExists(atPath: projector.path), "vision projector must be recoverable with the prepared model")
        }
    }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == home.path,
              let account = getpwuid(getuid()), home.resolvingSymlinksInPath().path != String(cString: account.pointee.pw_dir),
              try fm.contentsOfDirectory(atPath: home.path).isEmpty else { fail("Requires a fresh, isolated CFFIXED_USER_HOME.") }
        let root = home.appendingPathComponent("Models", isDirectory: true)
        let control = root.appendingPathComponent("LocalModels", isDirectory: true)
        try fm.createDirectory(at: control.appendingPathComponent("installed", isDirectory: true), withIntermediateDirectories: true)

        // 1. ContextPreference & ReasoningBudget round-trip + symlink rejection
        let revDir = root.appendingPathComponent("Hub/org/model/rev1", isDirectory: true)
        let shard1 = revDir.appendingPathComponent("m-00001-of-00002.gguf")
        let key = ModelFolderGrant.registryKey(for: shard1.path), id = "hub-" + key
        expect(ContextPreference.read(id: id, controlRoot: control) == .auto, "missing ctx should be auto")
        try ContextPreference.write(.fixed(tokens: 131_072, kv: .q8), id: id, controlRoot: control)
        expect(ContextPreference.read(id: id, controlRoot: control) == .fixed(tokens: 131_072, kv: .q8), "ctx q8 round-trip failed")
        try ContextPreference.write(.fixed(tokens: 131_072, kv: .q4), id: id, controlRoot: control)
        let q4Pref = ContextPreference.read(id: id, controlRoot: control)
        expect(q4Pref == .fixed(tokens: 131_072, kv: .q4) && q4Pref.shortLabel == "128K Q4", "ctx q4 round-trip failed")
        try ContextPreference.write(.auto, id: id, controlRoot: control)
        expect(ContextPreference.read(id: id, controlRoot: control) == .auto, "ctx auto reset failed")

        expect(ReasoningBudget.read(id: id, controlRoot: control) == .runtimeDefault, "missing reasoning should be default")
        try ReasoningBudget.write(.tokens(4096), id: id, controlRoot: control)
        expect(ReasoningBudget.read(id: id, controlRoot: control) == .tokens(4096), "reasoning tokens round-trip failed")
        try ReasoningBudget.write(.off, id: id, controlRoot: control)
        expect(ReasoningBudget.read(id: id, controlRoot: control) == .off, "reasoning off round-trip failed")
        try ReasoningBudget.write(.unlimited, id: id, controlRoot: control)
        expect(ReasoningBudget.read(id: id, controlRoot: control) == .unlimited, "reasoning unlimited round-trip failed")
        try ReasoningBudget.write(.runtimeDefault, id: id, controlRoot: control)
        expect(ReasoningBudget.read(id: id, controlRoot: control) == .runtimeDefault, "reasoning reset failed")

        // Symlink rejection
        let decoy = home.appendingPathComponent("decoy.txt")
        try Data("off\n".utf8).write(to: decoy)
        let rdir = control.appendingPathComponent("reasoning", isDirectory: true)
        try fm.createDirectory(at: rdir, withIntermediateDirectories: true)
        let linked = rdir.appendingPathComponent("hub-link1234")
        try fm.createSymbolicLink(at: linked, withDestinationURL: decoy)
        expect(ReasoningBudget.read(id: "hub-link1234", controlRoot: control) == .runtimeDefault, "symlinked reasoning file must be ignored")
        var writeThrew = false
        do { try ReasoningBudget.write(.off, id: "hub-link1234", controlRoot: control) } catch { writeThrew = true }
        expect(writeThrew, "writing over symlinked reasoning file must throw")

        // 2. ModelContextInfo estimate math (F16 vs Q8) & extended YaRN context
        expect(ContextPreference.formatTokens(524_288) == "512K", "512K formatting mismatch")
        expect(ContextPreference.formatTokens(1_048_576) == "1M", "1M formatting mismatch")
        expect(ContextPreference.presets.contains(524_288) && ContextPreference.presets.contains(1_048_576), "presets must include 512K and 1M")
        let parsed = ModelContextInfo.parse("262144 65536 32768 20.0 96.0 16384 adjustable")
        expect(parsed != nil, "ModelContextInfo.parse failed")
        if let info = parsed {
            let f16 = info.estimate(for: .fixed(tokens: 131_072, kv: .f16))
            let q8 = info.estimate(for: .fixed(tokens: 131_072, kv: .q8))
            let q4 = info.estimate(for: .fixed(tokens: 131_072, kv: .q4))
            expect(f16.tokens == 131_072 && q8.tokens == 131_072 && q4.tokens == 131_072, "tokens mismatch")
            expect(q4.kvDeltaGiB < q8.kvDeltaGiB && q8.kvDeltaGiB < f16.kvDeltaGiB, "Q4 < Q8 < F16 KV memory ordering failed")
            expect(f16.fitsBudget && q8.fitsBudget && q4.fitsBudget, "all should fit 96 GiB budget")
            expect(ModelFootprint.sparseMoEBaseGiB(weightBytes: 12 * ModelFootprint.gib, baseKVGiB: 0.2) < ModelFootprint.baseGiB(weightBytes: 12 * ModelFootprint.gib),
                   "sparse MoE base estimate must be lower than dense fallback")

            expect(info.maxSelectableTokens == 1_048_576, "256K trained model should allow up to 1M")
            expect(!info.isExtended(262_144) && info.yarnExtension(for: 262_144) == nil, "native 256K must not use YaRN")
            let yarn2 = info.yarnExtension(for: 524_288)
            expect(info.isExtended(524_288) && yarn2?.scale == "2" && yarn2?.origCtx == 262_144, "512K on 256K model must use 2x YaRN")
            let yarn4 = info.yarnExtension(for: 1_048_576)
            expect(info.isExtended(1_048_576) && yarn4?.scale == "4" && yarn4?.origCtx == 262_144, "1M on 256K model must use 4x YaRN")
            let est256 = info.estimate(for: .fixed(tokens: 262_144, kv: .q8))
            let est1m = info.estimate(for: .fixed(tokens: 1_048_576, kv: .q8))
            expect(est1m.tokens == 1_048_576 && est1m.kvDeltaGiB > est256.kvDeltaGiB, "1M estimate must not clamp to 256K")
        }
        if let trained128 = ModelContextInfo.parse("131072 65536 32768 20.0 96.0 0 adjustable") {
            expect(trained128.maxSelectableTokens == 524_288, "128K trained model must cap at 4x (512K)")
            expect(trained128.estimate(for: .fixed(tokens: 1_048_576, kv: .q8)).tokens == 524_288, "1M on 128K model must clamp to 512K")
        }
        if let trained200k = ModelContextInfo.parse("200000 65536 32768 20.0 96.0 0 adjustable") {
            let yarn = trained200k.yarnExtension(for: 524_288)
            expect(yarn?.scale == "2.63" && yarn?.origCtx == 200_000, "non-multiple YaRN scale must round up cleanly")
        }
        if let native1m = ModelContextInfo.parse("1048576 65536 32768 20.0 96.0 0 adjustable") {
            expect(!native1m.isExtended(1_048_576) && native1m.yarnExtension(for: 1_048_576) == nil, "native 1M model must not use YaRN")
        }

        // 3. Managed Hub multi-shard model removal preserves sibling quant in same revision
        try fm.createDirectory(at: revDir, withIntermediateDirectories: true)
        let shard2 = revDir.appendingPathComponent("m-00002-of-00002.gguf")
        let sibling = revDir.appendingPathComponent("m-Q8_0.gguf")
        try Data(repeating: 1, count: 1024).write(to: shard1)
        try Data(repeating: 2, count: 2048).write(to: shard2)
        try Data(repeating: 3, count: 512).write(to: sibling)

        let receipt = control.appendingPathComponent("installed/\(key).json")
        let record = Hub.RegistryEntry(name: "m", path: shard1.path, sizes: [1024, 2048])
        try JSONEncoder().encode(record).write(to: receipt)
        try ContextPreference.write(.fixed(tokens: 65_536, kv: .f16), id: id, controlRoot: control)
        try ReasoningBudget.write(.tokens(4096), id: id, controlRoot: control)
        try SplashPreference.write(.llama, id: id, controlRoot: control)
        expect(SplashPreference.read(id: id, controlRoot: control) == .llama, "llama.cpp override must persist")
        try SplashPreference.write(.automatic, id: id, controlRoot: control)
        expect(!fm.fileExists(atPath: control.appendingPathComponent("backend/\(id)").path),
               "returning to automatic must clear the backend override")
        try SplashPreference.write(.splash, id: id, controlRoot: control)
        expect(SplashPreference.read(id: id, controlRoot: control) == .splash, "Splash override must persist")
        try SplashContextPreference.write(32_768, id: id, controlRoot: control)

        func review() throws -> Hub.ModelRemovalPlan {
            try Hub.removalPlan(for: id, weightsPath: shard1.path, sourceRoot: nil, root: root)
        }
        let firstPlan = try review()
        expect(firstPlan.weightCount == 2 && firstPlan.totalBytes == 3072, "wrong weight set")
        // Restore a different inode with exactly the same pathname and size.
        try Data(repeating: 4, count: 2048).write(to: shard2, options: .atomic)
        refused("same-size replacement must invalidate review") {
            try Hub.trashManagedModel(firstPlan, drain: { _ in fail("stale review stopped a worker") },
                                      moveToTrash: { _ in fail("stale review moved a replacement") })
        }
        try fm.removeItem(at: shard2)
        let missing = try review()
        refused("newly restored shard was not reviewed") {
            try Hub.trashManagedModel(missing, drain: { _ in try Data(repeating: 4, count: 2048).write(to: shard2) },
                                      moveToTrash: { _ in fail("new member was trashed") })
        }
        let plan = try review()
        refused("failed Trash move must not succeed") {
            try Hub.trashManagedModel(plan, drain: { _ in }, moveToTrash: { _ in throw CocoaError(.fileWriteNoPermission) })
        }
        expect(try Data(contentsOf: shard2) == Data(repeating: 4, count: 2048), "failed Trash move lost a reviewed shard")
        expect(try review() == plan, "failed Trash move did not restore weights and settings")

        let recovered = home.appendingPathComponent("Trashed model", isDirectory: true)
        try Hub.trashManagedModel(plan, drain: { _ in }, moveToTrash: { group in
            // Use an isolated destination; never invoke the logged-in user's actual Trash.
            let competingLock = open(control.appendingPathComponent("lifecycle.lock").path, O_RDWR)
            expect(competingLock >= 0, "missing lifecycle lock")
            defer { close(competingLock) }
            expect(flock(competingLock, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK, "lifecycle lock released before moving weights")
            try fm.moveItem(at: group, to: recovered)
        })
        expect(try Data(contentsOf: recovered.appendingPathComponent("Weights/\(shard1.lastPathComponent)")) == Data(repeating: 1, count: 1024), "trashed weights must be recoverable")

        expect(!fm.fileExists(atPath: shard1.path), "shard 1 should be trashed")
        expect(!fm.fileExists(atPath: shard2.path), "shard 2 should be trashed")
        expect(fm.fileExists(atPath: sibling.path), "sibling quant in same revision must be preserved")
        expect(!fm.fileExists(atPath: receipt.path), "receipt should be removed")
        expect(ContextPreference.read(id: id, controlRoot: control) == .auto, "ctx sidecar should be removed")
        expect(ReasoningBudget.read(id: id, controlRoot: control) == .runtimeDefault, "reasoning sidecar should be removed")
        expect(SplashPreference.read(id: id, controlRoot: control) == .automatic, "re-import must not inherit a backend override")
        expect(SplashContextPreference.read(id: id, controlRoot: control) == nil, "re-import must not inherit a larger Splash reservation")
        try checkPreparedRemoval(root: root, control: control, home: home, vision: false)
        try checkPreparedRemoval(root: root, control: control, home: home, vision: true)

        // 4. Folder-indexed model (sourceRoot != nil) must NEVER be deleted
        let extDir = home.appendingPathComponent("ExternalModels", isDirectory: true)
        try fm.createDirectory(at: extDir, withIntermediateDirectories: true)
        let extFile = extDir.appendingPathComponent("keep.gguf")
        try Data(repeating: 9, count: 256).write(to: extFile)
        refused("folder-indexed model deletion must be refused") {
            _ = try Hub.removalPlan(for: "hub-eeee1111", weightsPath: extFile.path, sourceRoot: extDir.path, root: root)
        }
        expect(fm.fileExists(atPath: extFile.path), "external model file must remain untouched")

        // Pinned starter models may launch through linked directories, but that
        // permission is not authority to trash files at the link target.
        let qwen = StarterModel.defaults.first { $0.id == "qwen" }!
        let starter = root.appendingPathComponent(qwen.folder, isDirectory: true)
        let name = qwen.artifacts[0].file, outside = extDir.appendingPathComponent(name)
        try Data([42]).write(to: outside)
        try fm.createSymbolicLink(at: starter, withDestinationURL: extDir)
        func starterPlan() throws -> Hub.ModelRemovalPlan {
            try Hub.removalPlan(for: qwen.id, weightsPath: nil, sourceRoot: nil, root: root)
        }
        refused("linked model directory must not authorize removal") { _ = try starterPlan() }
        expect(Hub.diskSizeBytes(for: qwen.id, weightsPath: nil, sourceRoot: nil, root: root) == nil, "size followed a linked model directory")
        try fm.removeItem(at: starter)
        try fm.createDirectory(at: starter, withIntermediateDirectories: false)
        let weight = starter.appendingPathComponent(name)
        try fm.linkItem(at: outside, to: weight)
        refused("hard-linked weights must not be removed") { _ = try starterPlan() }
        try fm.removeItem(at: weight)
        try Data([17]).write(to: weight)
        let portDir = control.appendingPathComponent("ports")
        try fm.createSymbolicLink(at: portDir, withDestinationURL: extDir)
        try Data([88]).write(to: extDir.appendingPathComponent(qwen.id))
        refused("linked preference directory must block removal") { _ = try starterPlan() }
        try fm.removeItem(at: portDir)
        let impostor = portDir.appendingPathComponent(qwen.id, isDirectory: true)
        try fm.createDirectory(at: impostor, withIntermediateDirectories: true)
        let keep = impostor.appendingPathComponent("important")
        try Data([8]).write(to: keep)
        refused("a directory is not a disposable preference") { _ = try starterPlan() }
        expect(try Data(contentsOf: keep) == Data([8]), "sidecar cleanup erased a directory")
        expect(try Data(contentsOf: outside) == Data([42]), "an external weight was modified")

        let coder = root.appendingPathComponent(CoderModel.directory + "/IQ2_XXS", isDirectory: true)
        try fm.createDirectory(at: coder, withIntermediateDirectories: true)
        for i in 1...6 {
            try Data(repeating: UInt8(i), count: i).write(to: coder.appendingPathComponent("\(CoderModel.name)-IQ2_XXS-0000\(i)-of-00006.gguf"))
        }
        let coderPlan = try Hub.removalPlan(for: CoderModel.id, weightsPath: nil, sourceRoot: nil, root: root)
        expect(coderPlan.weightCount == 6 && coderPlan.totalBytes == 21, "Coder shards were not found at their installed paths")

        let huge = revDir.appendingPathComponent("oversized-00001-of-999999999.gguf")
        let hugeKey = ModelFolderGrant.registryKey(for: huge.path)
        try JSONEncoder().encode(Hub.RegistryEntry(name: "invalid", path: huge.path, sizes: nil))
            .write(to: control.appendingPathComponent("installed/\(hugeKey).json"))
        refused("oversized shard count was accepted") {
            _ = try Hub.removalPlan(for: "hub-" + hugeKey, weightsPath: huge.path, sourceRoot: nil, root: root)
        }

        // A multi-selection may cover the model even when another quant is the
        // visible transfer. It cannot start during removal or be deleted while queued.
        let revision = HubRevision(repo: "org/model", sha: String(repeating: "a", count: 40),
                                   files: [HubFile(path: "a.gguf", bytes: 10), HubFile(path: "b.gguf", bytes: 20)])
        let covered = "hub-" + ModelFolderGrant.registryKey(for: root.appendingPathComponent("Hub/org/model/\(revision.sha)/a.gguf").path)
        let downloads = Downloads(file: home.appendingPathComponent("queue.json"))
        expect(downloads.reserveRemoval(covered), "could not reserve initial removal")
        expect(downloads.blocksUpdateRestart, "an update could interrupt model removal")
        let job = downloads.start(.catalog(revision, ["a.gguf", "b.gguf"])) { _ in fail("download published during removal") }
        expect(downloads.items.first(where: { $0.id == job })?.state == .failed, "download began during removal")
        downloads.finishRemoval()
        expect(!downloads.blocksUpdateRestart, "a failed download blocked updates after removal finished")
        expect(!downloads.reserveRemoval(covered), "queued multi-quant retry was ignored")
        downloads.dismiss(job)
        expect(downloads.reserveRemoval(covered), "dismissed download still blocked removal")
        downloads.finishRemoval()

        // 5. Parallel slots, draft model, warm KV cache preferences + scaling
        expect(ParallelSlotsPreference.read(id: id, controlRoot: control) == 1, "default parallel should be 1")
        try ParallelSlotsPreference.write(2, id: id, controlRoot: control)
        expect(ParallelSlotsPreference.read(id: id, controlRoot: control) == 2, "parallel 2 round-trip failed")
        try ParallelSlotsPreference.write(1, id: id, controlRoot: control)
        expect(ParallelSlotsPreference.saved(id: id, controlRoot: control) == 1, "explicit single slot must override Auto")
        try ParallelSlotsPreference.write(nil, id: id, controlRoot: control)
        expect(ParallelSlotsPreference.saved(id: id, controlRoot: control) == nil, "reset left a fixed slot count")
        for saved in [1, 4, 2] {
            try ParallelSlotsPreference.write(saved, id: id, controlRoot: control)
            expect(ParallelSlotsPreference.read(id: id, controlRoot: control, splash: true) == saved, "Splash slots \(saved) round-trip failed")
        }
        expect(ParallelSlotsPreference.saved(id: id, controlRoot: control) == 2, "explicit two was lost")
        try ParallelSlotsPreference.write(nil, id: id, controlRoot: control)
        expect(ParallelSlotsPreference.saved(id: id, controlRoot: control) == nil, "Splash Auto retained a fixed count")
        expect(SplashContextPreference.automaticLanes(for: 65536, budgetGiB: 36) == 8, "rotation did not fit")
        expect(SplashContextPreference.automaticLanes(for: 65536, budgetGiB: 35.9) == 2, "rotation exceeded its budget")
        try ParallelSlotsPreference.write(1, id: id, controlRoot: control)
        expect(ParallelSlotsPreference.read(id: id, controlRoot: control) == 1 && ParallelSlotsPreference.read(id: id, controlRoot: control, splash: true) == 1, "an explicit 1 must hold for Splash")
        let unknown = control.appendingPathComponent("parallel/\(id)")
        try "3\n".write(to: unknown, atomically: true, encoding: .utf8)
        expect(ParallelSlotsPreference.read(id: id, controlRoot: control, splash: true) == 2 && ParallelSlotsPreference.read(id: id, controlRoot: control) == 1, "an unoffered count must fall back")
        try ParallelSlotsPreference.write(1, id: id, controlRoot: control)

        try DraftModelPreference.write("qwen", id: id, controlRoot: control)
        expect(DraftModelPreference.read(id: id, controlRoot: control) == "qwen", "draft round-trip failed")
        try DraftModelPreference.write(nil, id: id, controlRoot: control)
        expect(DraftModelPreference.read(id: id, controlRoot: control) == nil, "draft reset failed")
        expect(SpeculativePreference.read(id: id, controlRoot: control) == .auto, "spec default failed")
        try SpeculativePreference.write(.mtpK1, id: id, controlRoot: control)
        expect(SpeculativePreference.read(id: id, controlRoot: control) == .mtpK1, "spec round-trip failed")
        try SpeculativePreference.write(.auto, id: id, controlRoot: control)
        expect(SpeculativePreference.read(id: id, controlRoot: control) == .auto, "spec reset failed")

        let badgeBenchCfg = ModelBenchmarkResult.Config(modelID: id, artifact: "art-1", backend: "metal", contextTokens: 65536, kvCache: "q8", parallelSlots: 1, draftPath: nil, mtp: true, generation: nil)
        let firstBench = ModelBenchmarkResult(timestamp: Date(), prefillTokPerSec: 1000, decodeTokPerSec: 120.0, rssGiB: 32.0, promptTokens: 50, predictedTokens: 96, config: badgeBenchCfg)
        let updatedBench = ModelBenchmarkResult(timestamp: Date(), prefillTokPerSec: 1100, decodeTokPerSec: 145.5, rssGiB: 32.0, promptTokens: 50, predictedTokens: 96, config: badgeBenchCfg)
        try ModelBenchmarkResult.save(firstBench, id: id, controlRoot: control)
        expect(ModelBenchmarkResult.load(id: id, controlRoot: control).first?.compactDecode == "120 tok/s", "first benchmark save failed")
        // A Splash benchmark is labelled with the slots it ran with, as a llama.cpp one is.
        for (slots, label) in [(2, "2 slots"), (1, "1 slot")] {
            let cfg = ModelBenchmarkResult.Config(modelID: id, artifact: "art-1", backend: "splash", contextTokens: 65536, kvCache: "bf16", parallelSlots: slots, draftPath: nil, mtp: true, generation: nil)
            let bench = ModelBenchmarkResult(timestamp: Date(), prefillTokPerSec: 1000, decodeTokPerSec: 120.0, rssGiB: 24.0, promptTokens: 50, predictedTokens: 96, config: cfg)
            expect(bench.configSummary == "Splash Metal · 64K · BF16 KV · \(label) · DFlash2", "Splash benchmark label: \(bench.configSummary ?? "none")")
        }
        try ModelBenchmarkResult.save(updatedBench, id: id, controlRoot: control)
        let reloadedBench = ModelBenchmarkResult.load(id: id, controlRoot: control)
        expect(reloadedBench.count == 1 && reloadedBench.first?.compactDecode == "146 tok/s", "re-benchmark did not update saved speed")

        try SlotCachePreference.write(true, id: id, controlRoot: control)
        expect(SlotCachePreference.read(id: id, controlRoot: control) == true, "slotcache on failed")
        try SlotCachePreference.write(false, id: id, controlRoot: control)
        expect(SlotCachePreference.read(id: id, controlRoot: control) == false, "slotcache off failed")

        if let info = parsed {
            let p1 = info.estimate(for: .fixed(tokens: 65_536, kv: .f16), parallel: 1)
            let p2 = info.estimate(for: .fixed(tokens: 65_536, kv: .f16), parallel: 2)
            expect(p2.totalGiB - p1.totalGiB == 3, "a second 64K slot needs 2 GiB of target KV plus 1 GiB of draft KV")
            let small = ModelContextInfo.parse("4096 4096 0 0.75 6 0 fixed")!
            let compact = small.estimate(for: .fixed(tokens: 262_144, kv: .q8), parallel: 4)
            expect(!small.allowsOverrides && compact.tokens == 4096 && compact.totalGiB == 0.75, "fixed launch must ignore saved overrides")
            expect(small.maxSelectableTokens == 4096 && !small.isExtended(1_048_576) && small.yarnExtension(for: 1_048_576) == nil, "fixed launch must never extend context")
        }

        // Client snippets, benchmarks, router headroom, and multimodal install choices.
        // Evaluate the generated shell, with curl replaced by a local argument
        // recorder. Apostrophes occur in real filenames; shell expansion must
        // never change either the model value or the JSON payload.
        let wire = #"O'Brien "Model" \ $(printf WRONG) `$HOME`: #1"#
        let base = "http://127.0.0.1:11435/v1"
        func snippet(_ kind: ClientSnippet) -> String {
            kind.render(modelID: wire, baseURL: base, contextTokens: 4096)
        }
        func shellOutput(_ script: String) throws -> Data {
            let shell = Process(), output = Pipe()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", script]
            shell.standardOutput = output
            try shell.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            shell.waitUntilExit()
            expect(shell.terminationStatus == 0, "generated command failed to parse")
            return data
        }
        expect(try shellOutput(snippet(.env) + "\nprintf '%s' \"$OPENAI_MODEL\"") == Data(wire.utf8),
               "exported model must be literal")
        let claudeOut = try shellOutput("claude() { printf '%s|%s|%s' \"$ANTHROPIC_BASE_URL\" \"$1\" \"$2\"; }\n" + snippet(.claudeCode))
        expect(String(decoding: claudeOut, as: UTF8.self) == "http://127.0.0.1:11435|--model|\(wire)",
               "claude snippet must strip /v1 and pass literal model")
        let codexOut = try shellOutput("codex() { printf '%s|%s|%s' \"$OPENAI_BASE_URL\" \"$1\" \"$2\"; }\n" + snippet(.codex))
        expect(String(decoding: codexOut, as: UTF8.self) == "\(base)|-m|\(wire)",
               "codex snippet must preserve baseURL and literal model")

        expect(SamplingPreset.override(id: "hub-unconfigured", controlRoot: control) == nil, "fresh model must inherit runtime sampling")
        try SamplingPreset.write(.runtimeDefault, id: id, controlRoot: control, explicitDefault: true)
        expect(SamplingPreset.override(id: id, controlRoot: control) == .runtimeDefault, "explicit model defaults must survive an upgrade")
        try SamplingPreset.write(.qwen3, id: id, controlRoot: control)
        expect(SamplingPreset.override(id: id, controlRoot: control) == .qwen3, "sampling preset round-trip failed")
        try SamplingPreset.write(.runtimeDefault, id: id, controlRoot: control)
        expect(SamplingPreset.override(id: id, controlRoot: control) == nil, "automatic must clear just the sampler override")
        try ModelRole.write(id, for: .code, controlRoot: control)
        expect(ModelRole.read(.code, controlRoot: control) == id && ModelRole.allAssignments(controlRoot: control)["roster/code"] == id,
               "model role round-trip failed")
        try ModelRole.write(nil, for: .code, controlRoot: control)
        expect(ModelRole.read(.code, controlRoot: control) == nil, "model role clear failed")

        let brokenArgs = Data(#"{"timings":{"prompt_n":200,"cache_n":150},"choices":[{"message":{"role":"assistant","tool_calls":[{"id":"c1","type":"function","function":{"name":"f","arguments":"```json\n{\"a\": 1,}\n```"}}]}}]}"#.utf8)
        let fixedArgs = LocalModelRouter.repairChatResponse(brokenArgs, hadTools: true, repairEnabled: true)
        expect(fixedArgs.repaired == 1 && fixedArgs.promptTokens == 200 && fixedArgs.cachedTokens == 150, "tool-call JSON repair failed")
        let noopArgs = LocalModelRouter.repairChatResponse(brokenArgs, hadTools: true, repairEnabled: false)
        expect(noopArgs.repaired == 0 && noopArgs.data == brokenArgs, "disabled tool-call repair must be a no-op")
        let leakedTag = Data(#"{"choices":[{"message":{"role":"assistant","content":"<tool_call>{\"name\":\"read_file\",\"arguments\":{\"path\":\"README.md\"}}</tool_call>"}}]}"#.utf8)
        let rescued = LocalModelRouter.repairChatResponse(leakedTag, hadTools: true, repairEnabled: true)
        expect(rescued.repaired == 1, "leaked <tool_call> rescue failed")
        let sseLine = Data("data: {\"timings\":{\"prompt_n\":120,\"cache_n\":96}}\n\n".utf8)
        let sseStats = LocalModelRouter.extractSSECacheStats(from: sseLine)
        expect(sseStats?.promptTokens == 120 && sseStats?.cachedTokens == 96, "SSE cache stats extraction failed")

        let cliTmp = control.appendingPathComponent("cli-test", isDirectory: true)
        let fakeScript = cliTmp.appendingPathComponent("Roster.app/Contents/Resources/scripts/roster")
        try fm.createDirectory(at: fakeScript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: fakeScript)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeScript.path)
        let linkURL = cliTmp.appendingPathComponent(".local/bin/roster")
        expect(RosterCLISetup.inspect(linkURL: linkURL, targetURL: fakeScript) == .notInstalled, "expected notInstalled")
        try RosterCLISetup.installLink(linkURL: linkURL, targetURL: fakeScript)
        expect(RosterCLISetup.inspect(linkURL: linkURL, targetURL: fakeScript) == .linked(linkURL), "expected linked")
        try RosterCLISetup.removeLink(linkURL: linkURL)
        expect(RosterCLISetup.inspect(linkURL: linkURL, targetURL: fakeScript) == .notInstalled, "expected removed")
        try Data("other".utf8).write(to: linkURL)
        expect(RosterCLISetup.inspect(linkURL: linkURL, targetURL: fakeScript) == .conflict(linkURL), "expected conflict")
        var blockedOverwrite = false
        do { try RosterCLISetup.installLink(linkURL: linkURL, targetURL: fakeScript) } catch { blockedOverwrite = true }
        expect(blockedOverwrite, "CLI setup must never overwrite an existing non-Roster file")
        let curlBody = try shellOutput("curl() { printf '%s' \"$6\"; }\n" + snippet(.curl))
        let decodedCurl = try JSONSerialization.jsonObject(with: curlBody) as? [String: Any]
        expect(decodedCurl?["model"] as? String == wire, "curl must send the original model as valid JSON")
        let config = try JSONSerialization.jsonObject(with: Data(snippet(.openCode).utf8)) as? [String: Any]
        let provider = (config?["provider"] as? [String: Any])?["roster"] as? [String: Any]
        let spec = (provider?["models"] as? [String: Any])?[wire] as? [String: Any]
        expect(spec?["name"] as? String == wire && (spec?["limit"] as? [String: Int])?["context"] == 4096,
               "OpenCode must preserve model and slot context")
        let omp = snippet(.omp)
        guard let modelLine = omp.components(separatedBy: "\n").first(where: { $0.contains("- id: ") }),
              let prefix = modelLine.range(of: "- id: ") else { fail("missing omp model") }
        expect(try JSONDecoder().decode(String.self, from: Data(modelLine[prefix.upperBound...].utf8)) == wire &&
               omp.contains("contextWindow: 4096") && omp.contains("maxTokens: 2048"), "omp must use a quoted YAML scalar and reported slot size")

        func benchmarkConfig(model: String? = nil, artifact: String = "weights-A", backend: String = "metal",
                             tokens: Int = 65_536, kv: String = "q4", mtp: Bool? = true,
                             generation: String? = nil) -> ModelBenchmarkResult.Config {
            .init(modelID: model ?? id, artifact: artifact, backend: backend, contextTokens: tokens, kvCache: kv,
                  parallelSlots: 2, draftPath: nil, mtp: mtp, generation: generation)
        }
        let benchCfg = benchmarkConfig()
        let bench = ModelBenchmarkResult(timestamp: Date(), prefillTokPerSec: 420, decodeTokPerSec: 52.5, rssGiB: 21.4,
                                         promptTokens: 256, predictedTokens: 96, config: benchCfg)
        try ModelBenchmarkResult.save(bench, id: id, controlRoot: control)
        var chatBench = bench; chatBench.config = benchmarkConfig(tokens: 8192)
        try ModelBenchmarkResult.save(chatBench, id: id, controlRoot: control)
        let records = ModelBenchmarkResult.load(id: id, controlRoot: control)
        expect(records.first(where: { $0.matches(benchCfg) }) == bench && records.first == chatBench,
               "measuring chat must not displace the exact coding benchmark")
        for other in [benchmarkConfig(model: "other"), benchmarkConfig(artifact: "weights-B"), benchmarkConfig(backend: "mlx"),
                      benchmarkConfig(kv: "q8"), benchmarkConfig(mtp: false), benchmarkConfig(mtp: nil)] {
            expect(!bench.matches(other), "benchmark was reused for different weights or launch settings")
        }
        var depthSeven = benchCfg
        depthSeven.speculation = "draft-dflash2-code"
        var measuredDepthSeven = bench; measuredDepthSeven.config = depthSeven
        var lowerDepth = depthSeven; lowerDepth.speculation = "draft-dflash2"
        expect(!measuredDepthSeven.matches(lowerDepth) && !measuredDepthSeven.matches(benchCfg),
               "a depth-seven speed must not be advertised for a shorter or unknown verifier profile")
        var mlxBench = bench; mlxBench.config = benchmarkConfig(backend: "mlx", generation: "17")
        expect(mlxBench.matches(benchmarkConfig(backend: "mlx", mtp: nil, generation: "17")) &&
               !mlxBench.matches(benchmarkConfig(backend: "mlx", mtp: nil, generation: "18")),
               "a dynamically chosen MTP mode is only attributable to the measured worker")
        let legacy = try JSONDecoder().decode(ModelBenchmarkResult.self, from: Data(#"{"timestamp":0,"prefillTokPerSec":100,"decodeTokPerSec":20,"promptTokens":64,"predictedTokens":32}"#.utf8))
        expect(!legacy.matches(benchCfg), "untagged timings must not be offered as a speed prediction")

        let readyAgent = ModelBenchmarkResult.AgentReadiness.make(toolCallValid: true, editAdherence: true, jsonAdherence: true)
        expect(readyAgent.rating == "Agent Ready" && readyAgent.passedCount == 3 && readyAgent.totalCount == 3 && readyAgent.checks.count == 3,
               "3/3 agent checks must rate as Agent Ready")
        let partialAgent = ModelBenchmarkResult.AgentReadiness.make(toolCallValid: true, editAdherence: false, jsonAdherence: true)
        expect(partialAgent.rating == "Partial" && partialAgent.passedCount == 2 && partialAgent.totalCount == 3,
               "2/3 agent checks must rate as Partial")
        let chatOnlyAgent = ModelBenchmarkResult.AgentReadiness.make(toolCallValid: false, editAdherence: false, jsonAdherence: false)
        expect(chatOnlyAgent.rating == "Chat only" && chatOnlyAgent.passedCount == 0 && chatOnlyAgent.totalCount == 3,
               "0/3 agent checks must rate as Chat only")
        func variant(_ mode: SpeculationStrategy, _ speed: Double, _ checks: ModelBenchmarkResult.AgentReadiness) -> ModelBenchmarkResult {
            var result = ModelBenchmarkResult(timestamp: Date(), prefillTokPerSec: 420, decodeTokPerSec: speed,
                                              rssGiB: nil, promptTokens: 256, predictedTokens: 96, config: benchCfg,
                                              agentReadiness: checks, optimization: .init(toolCall: .native))
            result.config?.speculation = mode.rawValue
            result.config?.mtp = mode == .mtp1 || mode == .mtp2
            return result
        }
        let baseline = variant(.mtp2, 40, readyAgent)
        let quicker = variant(.mtp1, 52, readyAgent)
        let slower = variant(.ngram, 30, readyAgent)
        let poor = variant(.off, 100, partialAgent)
        let trials = [baseline, quicker, slower, poor]
        expect(MeasuredStrategy.winner(in: trials, matching: benchCfg, hasMTP: true) == .mtp1, "faster profile must preserve agent quality")
        expect(MeasuredStrategy.winner(in: trials, matching: benchCfg, hasMTP: false) == nil, "unavailable prediction heads must never be selected")
        expect(MeasuredStrategy.winner(in: [baseline, variant(.off, 41, readyAgent)], matching: benchCfg, hasMTP: true) == nil,
               "measurement noise changed the launch profile")
        expect(MeasuredStrategy.advice(for: baseline, records: trials)?.contains("52 tok/s") == true, "wrong measured profile recommended")
        var obsolete = quicker
        obsolete.config?.fingerprint = "previous-runtime"
        expect(MeasuredStrategy.winner(in: [baseline, obsolete], matching: benchCfg, hasMTP: true) == nil,
               "an obsolete measurement altered the launch profile")
        var changed = benchCfg
        changed.reasoningBudget = 0
        expect(MeasuredStrategy.winner(in: trials, matching: changed, hasMTP: true) == nil,
               "different thinking settings changed the launch profile")
        changed = benchCfg
        changed.sampling = "0.80 0.95 0.00 1.00"
        expect(MeasuredStrategy.winner(in: trials, matching: changed, hasMTP: true) == nil,
               "a changed sampling profile inherited old measurements")
        let legacyReadiness = try JSONDecoder().decode(ModelBenchmarkResult.AgentReadiness.self,
                                                       from: Data(#"{"toolCallValid":true,"editAdherence":true,"passedCount":2,"totalCount":2,"rating":"Agent Ready"}"#.utf8))
        expect(legacyReadiness.jsonAdherence == nil && legacyReadiness.checks.count == 2 && legacyReadiness.rating == "Agent Ready",
               "legacy 2-check AgentReadiness JSON must decode cleanly")
        var withAgent = bench
        withAgent.agentReadiness = readyAgent
        try ModelBenchmarkResult.save(withAgent, id: id, controlRoot: control)
        expect(ModelBenchmarkResult.load(id: id, controlRoot: control).first?.agentReadiness == readyAgent,
               "benchmark save/load must preserve AgentReadiness")
        expect(ModelBenchmark.isValidStrictJSONProbe("  {\"ok\": true, \"count\": 3}\n"),
               "strict JSON probe must accept valid JSON object")
        expect(!ModelBenchmark.isValidStrictJSONProbe("```json\n{\"ok\": true, \"count\": 3}\n```"),
               "strict JSON probe must reject markdown fences")
        expect(!ModelBenchmark.isValidStrictJSONProbe("{\"ok\": true, \"count\": 2}"),
               "strict JSON probe must reject wrong values")
        let pieceOne = control.appendingPathComponent("bench-00001-of-00002.gguf")
        let pieceTwo = control.appendingPathComponent("bench-00002-of-00002.gguf")
        try Data([1]).write(to: pieceOne); try Data([2]).write(to: pieceTwo)
        guard let identity = Hub.benchmarkIdentity(path: pieceOne.path, mlx: false) else { fail("missing shard signature") }
        try Data([3]).write(to: pieceTwo, options: .atomic)
        expect(Hub.benchmarkIdentity(path: pieceOne.path, mlx: false) != identity,
               "replacing a same-size non-entry shard must invalidate the old speed measurement")
        try fm.removeItem(at: pieceTwo)
        expect(Hub.benchmarkIdentity(path: pieceOne.path, mlx: false) == nil,
               "partial shard families must not get benchmark evidence")

        let mlxDir = control.appendingPathComponent("mlx-test-model", isDirectory: true)
        try fm.createDirectory(at: mlxDir, withIntermediateDirectories: true)
        let mlxConfig = #"{"model_type":"qwen3","max_position_embeddings":131072,"num_hidden_layers":36,"num_attention_heads":32,"num_key_value_heads":8,"hidden_size":4096,"num_experts":0,"quantization":{"bits":4,"group_size":64},"vision_config":null}"#
        try Data(mlxConfig.utf8).write(to: mlxDir.appendingPathComponent("config.json"))
        try Data(repeating: 0x42, count: 4096).write(to: mlxDir.appendingPathComponent("model-00001-of-00001.safetensors"))
        guard let mlxMeta = MLXMetadata.inspect(directory: mlxDir, expectedSizes: [4096]) else {
            fail("valid MLX directory rejected")
        }
        expect(!mlxMeta.isSparseMoE, "dense MLX model with num_experts: 0 must not be marked sparse MoE")

        let mlxMoEDir = control.appendingPathComponent("mlx-moe-model", isDirectory: true)
        try fm.createDirectory(at: mlxMoEDir, withIntermediateDirectories: true)
        let mlxMoEConfig = #"{"model_type":"qwen3_moe","max_position_embeddings":131072,"num_hidden_layers":48,"num_attention_heads":32,"num_key_value_heads":4,"hidden_size":2048,"num_experts":128,"num_experts_per_tok":8,"quantization":{"bits":3,"group_size":64}}"#
        try Data(mlxMoEConfig.utf8).write(to: mlxMoEDir.appendingPathComponent("config.json"))
        try Data(repeating: 0x42, count: 4096).write(to: mlxMoEDir.appendingPathComponent("model-00001-of-00001.safetensors"))
        guard let mlxMoEMeta = MLXMetadata.inspect(directory: mlxMoEDir, expectedSizes: [4096]) else {
            fail("valid MLX MoE directory rejected")
        }
        expect(mlxMoEMeta.isSparseMoE && mlxMoEMeta.quantizationBits == 3, "sparse MLX MoE metadata mismatch")
        expect(mlxMeta.modelType == "qwen3" && mlxMeta.trainedContext == 131_072 && mlxMeta.quantizationBits == 4 &&
               mlxMeta.totalWeightBytes == 4096 && !mlxMeta.hasVision && mlxMeta.kvBytesPerToken == 147_456,
               "MLXMetadata fields mismatch")
        expect(MLXMetadata.inspect(directory: mlxDir, expectedSizes: [1234]) == nil,
               "MLXMetadata must reject mismatched safetensors shard sizes")
        let mlxVlmDir = control.appendingPathComponent("mlx-vlm-model", isDirectory: true)
        try fm.createDirectory(at: mlxVlmDir, withIntermediateDirectories: true)
        let vlmConfig = #"{"model_type":"qwen2_vl","vision_config":{"depth":24},"text_config":{"max_position_embeddings":32768,"num_hidden_layers":28,"num_attention_heads":28,"num_key_value_heads":4,"hidden_size":3584}}"#
        try Data(vlmConfig.utf8).write(to: mlxVlmDir.appendingPathComponent("config.json"))
        try Data(repeating: 0x11, count: 2048).write(to: mlxVlmDir.appendingPathComponent("model.safetensors"))
        expect(MLXMetadata.inspect(directory: mlxVlmDir)?.hasVision == true, "MLX VLM vision_config not detected")

        let mlxRev = HubRevision(repo: "mlx-community/Qwen2.5-3B-Instruct-4bit", sha: "0123456789abcdef0123456789abcdef01234567", files: [
            HubFile(path: "config.json", bytes: 512),
            HubFile(path: "tokenizer.json", bytes: 1024),
            HubFile(path: "model.safetensors", bytes: 1_000_000)
        ])
        let mlxChoices = Hub.modelFiles(mlxRev)
        expect(mlxChoices.count == 1 && mlxChoices[0].path == "config.json" && mlxChoices[0].bytes == 1_001_536,
               "Hub.modelFiles must surface MLX repo as single config.json choice")
        let discovered = try Hub.localModels(at: control)
        expect(discovered.contains(where: { $0.path == mlxDir.path }), "Hub.localModels must discover MLX directories")
        let scanRoot = home.appendingPathComponent("Scan prepared")
        let bundle = scanRoot.appendingPathComponent(SplashPackage.original.directoryName)
        try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
        let preparedDraft = bundle.appendingPathComponent("draft")
        try fm.copyItem(at: mlxDir, to: preparedDraft)
        expect(try Hub.localModels(at: scanRoot).isEmpty, "discovery must not publish a second MLX model from the private draft")
        refused("manual selection of a prepared draft must also be rejected") { _ = try Hub.localModels(at: preparedDraft) }

        let modelsRoot = control.deletingLastPathComponent()
        let managedMLX = modelsRoot.appendingPathComponent("Hub/mlx-community/test/0123456789abcdef0123456789abcdef01234567", isDirectory: true)
        try fm.createDirectory(at: managedMLX, withIntermediateDirectories: true)
        try Data(mlxConfig.utf8).write(to: managedMLX.appendingPathComponent("config.json"))
        try Data(repeating: 0x33, count: 4096).write(to: managedMLX.appendingPathComponent("model.safetensors"))
        let mlxKey = ModelFolderGrant.registryKey(for: managedMLX.path)
        let mlxReceipt = control.appendingPathComponent("installed/\(mlxKey).json")
        try JSONEncoder().encode(Hub.RegistryEntry(name: "mlx-community/test · MLX", path: managedMLX.path, sizes: [4096], backend: "mlx"))
            .write(to: mlxReceipt)
        let mlxPlan = try Hub.removalPlan(for: "hub-" + mlxKey, weightsPath: managedMLX.path, sourceRoot: nil, root: modelsRoot)
        expect(mlxPlan.weightCount == 2 && mlxPlan.totalBytes > 4096, "Hub.removalPlan must collect managed MLX files")

        // Passive decode tok/s extraction
        let timingPayload = Data(#"{"choices":[{"message":{"content":"ok"}}],"timings":{"prompt_n":40,"cache_n":20,"predicted_per_second":218.9}}"#.utf8)
        let repaired = LocalModelRouter.repairChatResponse(timingPayload, hadTools: false, repairEnabled: true)
        expect(repaired.promptTokens == 40 && repaired.cachedTokens == 20 && abs((repaired.decodeTokPerSec ?? 0) - 218.9) < 0.01,
               "repairChatResponse must extract passive decodeTokPerSec")
        let sseChunk = Data("data: {\"timings\":{\"prompt_n\":50,\"cache_n\":30,\"predicted_per_second\":160.5}}\n\n".utf8)
        let sse = LocalModelRouter.extractSSECacheStats(from: sseChunk)
        expect(sse?.promptTokens == 50 && sse?.cachedTokens == 30 && abs((sse?.decodeTokPerSec ?? 0) - 160.5) < 0.01,
               "extractSSECacheStats must extract passive decodeTokPerSec")

        try await checkLoopbackTransport()
        let first = LocalModelRouter.Route(worker: .init(id: "hub-one", port: 8001, pid: 10),
                                          alias: "Local", originalName: "Same", reasoningBudget: .runtimeDefault)
        let second = LocalModelRouter.Route(worker: .init(id: "hub-two", port: 8002, pid: 20),
                                           alias: "hub-one", originalName: "Same", reasoningBudget: .tokens(16))
        let routes = [first, second]
        expect(LocalModelRouter.resolve("hub-one", in: routes) == first && LocalModelRouter.resolve("hub-two", in: routes) == second,
               "both installations must remain addressable by stable ID even if an alias shadows one")
        expect(LocalModelRouter.resolve("same", in: routes) == nil && LocalModelRouter.resolve("unknown", in: [first]) == nil &&
               LocalModelRouter.resolve("", in: [first]) == nil, "ambiguous, unknown and missing models must not route")
        let response = Data(#"{"data":[{"id":"same-upstream","meta":{"n_ctx":4096,"n_ctx_train":131072}}]}"#.utf8)
        for route in routes {
            guard let info = LocalModelRouter.ModelInfo(data: response, id: route.id) else { fail("worker metadata rejected") }
            let body = info.forwarding(["model": route.id, "max_tokens": 5], budget: route.reasoningBudget)
            expect(info.advertised["id"] as? String == route.id && info.context == 4096 && body["model"] as? String == "same-upstream",
                   "router advertises stable IDs, reads per-slot context and rewrites the upstream ID")
            expect(body["reasoning_budget_tokens"] as? Int == 2, "short outputs must keep room for visible tokens on b12977")
        }
        expect(LocalModelRouter.ModelInfo(data: Data(#"{"data":[{"id":"one"},{"id":"two"}]}"#.utf8), id: first.id) == nil,
               "a multi-model upstream has no unambiguous wire ID")
        var payload: [String: Any] = ["max_completion_tokens": 1, "thinking_budget_tokens": -1]
        LocalModelRouter.applyThinkingHeadroom(&payload, budget: .unlimited)
        expect(payload["thinking_budget_tokens"] as? Int == 0 && payload["reasoning_budget_tokens"] == nil,
               "the b12977 alias must not consume a one-token reply or be shadowed by a new field")
        var smaller: [String: Any] = ["max_tokens": 10, "reasoning_budget_tokens": 2]
        LocalModelRouter.applyThinkingHeadroom(&smaller, budget: .runtimeDefault)
        expect(smaller["reasoning_budget_tokens"] as? Int == 2, "preserve an explicitly smaller budget")
        let headers = "POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:11435\r\nContent-Type: application/json\r\nContent-Length: 5"
        func accepted(_ value: String) -> Bool {
            LocalModelRouter.parseHead(Data(value.utf8), port: 11435) != nil
        }
        expect(accepted(headers), "valid SDK requests must parse")
        expect(!accepted(headers + "\r\nContent-Length: 6") && !accepted(headers + "\r\nTransfer-Encoding: chunked") &&
               !accepted(headers + "\r\nOrigin: https://example.com") && !accepted(headers + "\r\nSec-Fetch-Site: cross-site") &&
               !accepted(headers.replacingOccurrences(of: "127.0.0.1:11435", with: "example.com:11435")) &&
               !accepted(headers.replacingOccurrences(of: "application/json", with: "text/plain")),
               "router must reject conflicting framing, rebinding hosts, cross-origin posts and simple form content")

        let rev = HubRevision(repo: "org/vlm", sha: "deadbeef", files: [
            HubFile(path: "vlm-Q4_K_M.gguf", bytes: 10_000_000),
            HubFile(path: "mmproj-vlm-F16.gguf", bytes: 800_000)
        ])
        expect(Hub.modelFiles(rev).first?.bytes == 10_000_000, "catalog choice must exclude the optional projector until selected")
        expect(Hub.pairedProjector(for: "vlm-Q4_K_M.gguf", in: rev)?.path == "mmproj-vlm-F16.gguf",
               "pairedProjector must surface the unambiguous vision projector")
        let ambiguous = HubRevision(repo: rev.repo, sha: rev.sha, files: rev.files + [
            HubFile(path: "mmproj-vlm-Q8_0.gguf", bytes: 400_000), HubFile(path: "mmproj-F16.gguf", bytes: 300_000)
        ])
        expect(Hub.pairedProjector(for: "vlm-Q4_K_M.gguf", in: ambiguous) == nil,
               "pairedProjector must return nil when multiple projectors match")
        expect(Hub.modelFiles(ambiguous).first?.bytes == 10_000_000, "do not pick an ambiguous or generic projector")

        print("test_model_delete: OK")
    }
}
