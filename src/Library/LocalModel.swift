import Foundation

struct LocalModel: Equatable {
    let id: String, name: String
    var source: (label: String, url: URL)? = nil
    var weightsPath: String? = nil
    var sourceRoot: String? = nil
    var healthWarning: String? = nil
    var benchmark: ModelBenchmarkResult? = nil
    var hasVision = false
    var isMLX = false
    var isSplash = false // Submitted worker, or verified next launch profile if stopped.
    var port = 0 // Only the lifecycle controller supplies an endpoint.
    var portMode = "auto"
    let logPath: String
    var needsSetup = false
    var workerPID = 0
    var plan = ""
    var slotContext = 0 // Per-slot launch profile (stopped) or submitted argv (registered).
    var submittedReasoningBudget: ReasoningBudget? // nil if unsupported or not registered
    static func == (a: Self, b: Self) -> Bool {
        guard a.benchmark == b.benchmark, a.slotContext == b.slotContext, a.isSplash == b.isSplash,
              a.submittedReasoningBudget == b.submittedReasoningBudget else { return false }
        return a.id == b.id && a.name == b.name && a.port == b.port && a.portMode == b.portMode && a.workerPID == b.workerPID && a.needsSetup == b.needsSetup && a.plan == b.plan && a.source?.url == b.source?.url && a.weightsPath == b.weightsPath && a.sourceRoot == b.sourceRoot && a.healthWarning == b.healthWarning && a.hasVision == b.hasVision && a.isMLX == b.isMLX
    }
    // Hugging Face repository, revision and entry file for the source link under each alias.
    private static func reference(repo: String, revision: String, file: String) -> (label: String, url: URL)? {
        URL(string: "https://huggingface.co/\(repo)/blob/\(revision)/\(file)").map { ("\(repo) · \((file as NSString).lastPathComponent)", $0) }
    }
    static func candidates(in root: URL, registeredHubIDs: [Substring]) -> [Self] {
        var result = StarterModel.defaults.map { model in
            Self(id: model.id, name: model.name, source: model.artifacts.first.flatMap { reference(repo: model.repo, revision: model.revision, file: $0.file) },
                 weightsPath: model.artifacts.first.map { root.appendingPathComponent(model.folder).appendingPathComponent($0.file).path },
                 logPath: "\(model.folder)/server.log", needsSetup: !model.installed(in: root))
        }
        result.append(Self(id: CoderModel.id, name: CoderModel.name,
                           source: reference(repo: "ISTA-DASLab/\(CoderModel.name)-GGUF", revision: CoderModel.revision, file: CoderModel.firstShard),
                           weightsPath: root.appendingPathComponent(CoderModel.directory).appendingPathComponent(CoderModel.firstShard).path,
                           logPath: "\(CoderModel.directory)/server.log", needsSetup: !CoderModel.installed(in: root)))
        let dir = root.appendingPathComponent("LocalModels/installed")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for file in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let entry = Hub.registryEntry(at: file) else { continue }
            let key = file.deletingPathExtension().lastPathComponent
            guard key.count >= 4, Int(key.prefix(4), radix: 16) != nil else { continue }
            // Show the weights' file name; the repository and revision stay in the registry record.
            let isMLX = entry.backend == "mlx"
            let url = URL(fileURLWithPath: entry.path, isDirectory: isMLX)
            // MLX serves the directory name verbatim; only GGUF files carry shard and quantization suffixes.
            let name = isMLX ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
                .replacingOccurrences(of: #"-[0-9]+-of-[0-9]+$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(-UD)?-(I?Q[0-9][A-Z0-9_]*|B?F16|F32)$"#, with: "", options: [.regularExpression, .caseInsensitive])
            // Registry paths are ~/Models/Hub/<owner>/<repo>/<revision>/<file>.
            let parts = entry.path.components(separatedBy: "/")
            let hub = parts.lastIndex(of: "Hub").flatMap { i in parts.count > i + 4 ? i : nil }
            let source = entry.sourceRoot == nil ? hub.flatMap { reference(repo: parts[$0 + 1] + "/" + parts[$0 + 2], revision: parts[$0 + 3], file: parts[($0 + 4)...].joined(separator: "/")) } : nil
            let id = "hub-" + key
            let vision = entry.mmprojPath != nil || (isMLX && MLXMetadata.inspect(directory: url)?.hasVision == true)
            result.append(Self(id: id, name: name, source: source, weightsPath: entry.path, sourceRoot: entry.sourceRoot, hasVision: vision, isMLX: isMLX, logPath: "LocalModels/installed/local.roster.\(id).log",
                               needsSetup: !Hub.installedEntry(entry.path, sizes: entry.sizes, sourceRoot: entry.sourceRoot, backend: entry.backend)))
        }
        // A lost or unreadable registry record must not strand a launchd job.
        let known = Set(result.map(\.id))
        for raw in registeredHubIDs where !known.contains(String(raw)) {
            let id = String(raw)
            result.append(Self(id: id, name: "Unrecognized running model",
                               logPath: "LocalModels/installed/local.roster.\(id).log", needsSetup: true))
        }
        return result
    }
}
