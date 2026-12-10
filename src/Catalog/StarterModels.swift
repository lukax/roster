import AppKit
import Metal
import SwiftUI

struct StarterModel: Identifiable {
    let id: String, name: String, folder: String, revision: String
    let artifacts: [(file: String, bytes: Int64)]
    var repo: String { "unsloth/\(folder)-GGUF" }
    static let defaults: [Self] = [
        Self(id: "qwen", name: "Qwen3.6-35B-A3B", folder: "Qwen3.6-35B-A3B", revision: "a483e9e6cbd595906af30beda3187c2663a1118c", artifacts: [("Qwen3.6-35B-A3B-UD-Q4_K_M.gguf", 22_134_528_992)]),
        Self(id: "deepseek", name: "DeepSeek-V4-Flash", folder: "DeepSeek-V4-Flash-0731", revision: "fbbb5b93fb787c21338159b0af3318bb3f4d9768", artifacts: [5_257_664, 49_956_780_160, 40_964_890_464].enumerated().map { index, bytes in
            ("UD-IQ2_M/DeepSeek-V4-Flash-0731-UD-IQ2_M-0000\(index + 1)-of-00003.gguf", Int64(bytes))
        })
    ]
    func installed(in root: URL) -> Bool {
        let dir = root.appendingPathComponent(folder)
        return artifacts.allSatisfy { file, bytes in
            GGUFMagic.fileBytes(dir.appendingPathComponent(file), expectedBytes: bytes, parts: artifacts.count, allowLinkedDirectories: true) != nil
        }
    }
    var bytes: Int64 { artifacts.reduce(0) { $0 + $1.bytes } }
    var size: String { String(format: "%.1f GiB", Double(bytes) / 1_073_741_824) }
}

@MainActor
final class StarterSetup: ObservableObject {
    let root: URL
    let onInstall: () -> Void
    @Published private(set) var status = ""
    @Published private(set) var pending: (model: StarterModel, detail: String)?
    init(root: URL, onInstall: @escaping () -> Void) { self.root = root; self.onInstall = onInstall }
    static var hasRuntime: Bool {
        guard let url = Bundle.main.executableURL?.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Helpers/llama-server") else { return false }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }
    nonisolated static var hasMLXWorker: Bool {
        guard let url = Bundle.main.executableURL?.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Helpers/mlx-worker") else { return false }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }
    func install(_ model: StarterModel) {
        guard !Downloads.shared.items.contains(where: { $0.source.matches(.starter(model.id)) }) else { return }
        status = ""
        let roomy = model.bytes < Int64(ProcessInfo.processInfo.physicalMemory)
        var detail = "From Hugging Face · \(model.repo)\nSave \(model.size) to ~/Models/\(model.folder). The model won’t start automatically." + (roomy ? "" : "\nThe weights alone exceed this Mac’s unified memory.")
        if let cache = DownloadActivity.cache(model) {
            if ExternalTransfer.state(modelDirectory: cache.directory, partialFiles: cache.files) != nil {
                ModelActivity.shared.record("Starter download blocked by an external transfer.", model: model.name, error: true)
                status = "\(model.name) has an external download. Use Pause or Resume in its row."; return
            }
            detail += "\nAn external cache has \(cache.progress.amount) on disk. An incomplete external shard cannot be reused."
        }
        pending = (model, detail)
    }
    func cancelReview() { pending = nil }
    func confirm() {
        guard let model = pending?.model else { return }
        pending = nil
        if model.installed(in: root) { status = "\(model.name) is already installed."; onInstall(); return }
        status = ""
        Downloads.shared.start(.starter(model.id)) { [weak self] _ in
            self?.status = "\(model.name) is installed."; self?.onInstall()
        }
    }
}

struct InstalledRecommendation {
    struct Input: Equatable {
        let id: String, path: String, port: Int, pid: Int, measuredAt: Date?
    }

    let id: String, path: String, info: ModelContextInfo, kv: KVCacheQuantization, slots: Int
    let plannedTokens: Int, backend: String, draftPath: String?, mtp: Bool?
    let evidence: [ModelBenchmarkResult], artifact: String?, live: ModelBenchmarkResult.Config?

    static func read(_ input: Input, root: URL) -> Self? {
        let (ok, text) = control("recommendation-info", LocalModel(id: input.id, name: input.id, logPath: ""))
        let lines = text.components(separatedBy: "\n")
        guard ok, lines.count == 6, let info = ModelContextInfo.parse(lines[0]), lines[2] == input.path else { return nil }
        let profile = lines[1].split(separator: " ")
        guard (7...8).contains(profile.count), let pool = Int(profile[2]), let slots = Int(profile[3]),
              ParallelSlotsPreference.options.contains(slots), pool > 0, pool % slots == 0,
              let kv = KVCacheQuantization(rawValue: String(profile[4])) else { return nil }
        let backend = String(profile[1])
        guard backend == "metal" || backend == "cpu" || (backend == "mlx" && StarterSetup.hasMLXWorker) else { return nil }
        let evidence = ModelBenchmarkResult.load(id: input.id, controlRoot: root)
        let live = !evidence.isEmpty && lines[5] == "runtime"
            ? ModelBenchmark.Worker.inspect(id: input.id, path: input.path, port: input.port, pid: input.pid)?.config : nil
        let draft = lines[3] == "-" ? nil : lines[3], projector = lines[4] == "-" ? nil : lines[4]
        let artifact = live?.artifact ?? (evidence.isEmpty ? nil : Hub.benchmarkIdentity(path: input.path, mlx: backend == "mlx", draft: draft, projector: projector))
        return Self(id: input.id, path: input.path, info: info, kv: kv, slots: slots, plannedTokens: pool / slots,
                    backend: backend, draftPath: draft,
                    mtp: lines[5] == "runtime" ? nil : lines[5] == "on",
                    evidence: evidence, artifact: artifact, live: live)
    }

    struct Fit {
        let profile: InstalledRecommendation, need: Double, benchmark: ModelBenchmarkResult?
    }

    func fit(_ workload: ModelWorkload) -> Fit? {
        // Respect native context; don't silently recommend a RoPE extension, a
        // fixed 4K profile, or an 8K fallback for missing context metadata.
        guard info.allowsOverrides, info.kvBytesPerToken > 0, info.trainedContext >= workload.tokens else { return nil }
        let estimate = info.estimate(for: .fixed(tokens: workload.tokens, kv: kv), parallel: slots)
        let reserved = ceil(estimate.totalGiB * 1024) / 1024
        guard estimate.tokens == workload.tokens, reserved <= info.budgetGiB else { return nil }
        let benchmark = artifact.flatMap { artifact in
            let config = ModelBenchmarkResult.Config(modelID: id, artifact: artifact, backend: backend,
                contextTokens: workload.tokens, kvCache: kv.rawValue, parallelSlots: slots, draftPath: draftPath,
                mtp: mtp, generation: live?.generation)
            return evidence.first { $0.matches(config) }
        }
        return Fit(profile: self, need: reserved, benchmark: benchmark)
    }

    static func preferred(_ profiles: [Self], workload: ModelWorkload) -> Fit? {
        var first: Fit?
        for profile in profiles {
            guard let fit = profile.fit(workload) else { continue }
            if fit.benchmark != nil { return fit }
            if first == nil { first = fit }
        }
        return first
    }
}

struct RecommendedModels: View {
    @ObservedObject var setup: StarterSetup
    @ObservedObject var catalog: CatalogModel
    let installed: [PanelModel]
    let review: (String) -> Void
    let settings: () -> SettingsStatus
    let browse: (String, String) -> Void
    @ObservedObject private var downloads = Downloads.shared
    private static let physicalGiB = Double(ProcessInfo.processInfo.physicalMemory) / ModelFootprint.gib
    private static let device = MTLCreateSystemDefaultDevice()
    private struct LibraryKey: Equatable {
        let inputs: [InstalledRecommendation.Input], gpu: Double
    }
    private final class LibraryScan: ObservableObject {
        @Published var snapshot: (key: LibraryKey, profiles: [InstalledRecommendation], mlx: Bool)?
    }
    @StateObject private var scanState = LibraryScan()

    private var gpuGiB: Double {
        let wired = settings().wiredMB ?? 0
        return wired > 0 ? Double(wired) / 1024 : Double(Self.device?.recommendedMaxWorkingSetSize ?? 0) / ModelFootprint.gib
    }

    var budgetGiB: Double? {
        let gpu = gpuGiB
        return gpu > 0 ? ModelFootprint.budgetGiB(physical: Self.physicalGiB, metal: gpu) : nil
    }

    // Curated architecture dimensions, not a measurement of the remote files.
    struct DownloadPick: Identifiable {
        let name: String, id: String, file: String, bytes: Int64, nativeContext: Int
        let layers: Int, kvHeads: Int, width: Int
        var sparse = false

        func need(_ workload: ModelWorkload, physical: Double) -> Double? {
            guard nativeContext >= workload.tokens,
                  !ModelFootprint.compactCandidate(bytes: Double(bytes), physicalGiB: physical) else { return nil }
            let perToken = Double(layers * kvHeads * width * 4)
            let base = sparse
                ? ModelFootprint.sparseMoEBaseGiB(weightBytes: Double(bytes), baseKVGiB: perToken * 8192 / ModelFootprint.gib)
                : ModelFootprint.baseGiB(weightBytes: Double(bytes))
            return base + Double(workload.tokens - 8192) * perToken / ModelFootprint.gib
        }
    }

    private static let smaller: [DownloadPick] = [
        ("Qwen3-14B", "unsloth", 9_001_753_984, 40_960, 40, 8, 128),
        ("Qwen3-8B", "unsloth", 5_027_784_512, 40_960, 36, 8, 128),
        ("Qwen2.5-3B-Instruct", "bartowski", 1_929_903_264, 32_768, 36, 2, 128),
        ("SmolLM2-1.7B-Instruct", "bartowski", 1_055_609_824, 8192, 24, 32, 64),
        ("SmolLM2-360M-Instruct", "bartowski", 270_590_880, 8192, 32, 5, 64),
        ("SmolLM2-135M-Instruct", "bartowski", 105_454_432, 8192, 30, 3, 64)
    ].map { (name, owner, bytes, native, layers, heads, width) in
        DownloadPick(name: name, id: "\(owner)/\(name)-GGUF", file: "\(name)-Q4_K_M.gguf", bytes: Int64(bytes),
                     nativeContext: native, layers: layers, kvHeads: heads, width: width)
    }
    private static let mlxPicks: [DownloadPick] = [
        DownloadPick(name: "Qwen3-30B-A3B (MLX 4-bit)", id: "mlx-community/Qwen3-30B-A3B-4bit", file: "config.json", bytes: 18_468_359_372, nativeContext: 40_960, layers: 48, kvHeads: 4, width: 128, sparse: true),
        DownloadPick(name: "Qwen3-30B-A3B (MLX 3-bit)", id: "mlx-community/Qwen3-30B-A3B-3bit", file: "config.json", bytes: 14_500_000_000, nativeContext: 40_960, layers: 48, kvHeads: 4, width: 128, sparse: true)
    ] + zip(smaller, [Int64(9_019_431_321), 4_939_212_390, 1_825_361_100]).map { gguf, bytes in
        return DownloadPick(name: gguf.name + " (MLX 4-bit)", id: "mlx-community/\(gguf.name)-4bit", file: "config.json", bytes: bytes,
                            nativeContext: gguf.nativeContext, layers: gguf.layers, kvHeads: gguf.kvHeads, width: gguf.width)
    }
    private static let compactPicks = [
        ("UD-Q3_K_XL", 16_800_000_000), ("UD-Q2_K_XL", 12_300_000_000)
    ].map { quant, bytes in
        DownloadPick(name: "Qwen3.6-35B-A3B (\(quant))", id: "unsloth/Qwen3.6-35B-A3B-GGUF", file: quant, bytes: Int64(bytes),
                     nativeContext: 65_536, layers: 10, kvHeads: 2, width: 256, sparse: true)
    }

    static func starterNeed(_ starter: StarterModel, workload: ModelWorkload) -> Double? {
        // The pinned Flash launches at a fixed 4K. Qwen uses full attention on ten layers.
        guard starter.id == "qwen" else { return nil }
        return DownloadPick(name: starter.name, id: starter.repo, file: "", bytes: starter.bytes, nativeContext: 65_536,
                            layers: 10, kvHeads: 2, width: 256, sparse: true).need(workload, physical: physicalGiB)
    }

    private func suggested(_ picks: [DownloadPick], workload: ModelWorkload, budget: Double) -> [(DownloadPick, Double)] {
        picks.compactMap { pick in
            guard let need = pick.need(workload, physical: Self.physicalGiB), need <= budget else { return nil }
            return (pick, need)
        }
    }

    init(setup: StarterSetup, catalog: CatalogModel, installed: [PanelModel], settings: @escaping () -> SettingsStatus,
         review: @escaping (String) -> Void, browse: @escaping (String, String) -> Void) {
        self.setup = setup; self.catalog = catalog; self.installed = installed
        self.settings = settings; self.review = review; self.browse = browse
    }

    private func downloadCard(_ pick: DownloadPick, need: Double, action: String) -> some View {
        RecommendationCard(eyebrow: "Download option · \(catalog.workload.contextLabel) estimate", tint: .secondary, title: pick.name,
                           detail: "\(SizeText.gib(Double(pick.bytes) / ModelFootprint.gib)) download · about \(SizeText.gib(need)) to run. Fit unverified until installed. Speed unmeasured.",
                           action: action, perform: { browse(pick.id, pick.file) })
    }

    var body: some View {
        let gpu = gpuGiB
        let workload = catalog.workload
        let budget = ModelFootprint.budgetGiB(physical: Self.physicalGiB, metal: gpu)
        let inputs = installed.compactMap { model -> InstalledRecommendation.Input? in
            guard !model.needsSetup, model.stopped || model.endpointVerified, let path = model.weightsPath else { return nil }
            return .init(id: model.id, path: path, port: model.port, pid: model.workerPID, measuredAt: model.benchmark?.timestamp)
        }
        let key = LibraryKey(inputs: inputs, gpu: gpu)
        let current = scanState.snapshot.flatMap { $0.key == key ? $0 : nil }
        let fitsStarter = StarterModel.defaults.contains { Self.starterNeed($0, workload: workload).map { $0 <= budget } == true }
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Recommended models").font(.headline).accessibilityAddTraits(.isHeader)
                if gpu > 0 {
                    Text("Chosen for \(SizeText.gib(budget)) of usable model memory on this Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let fit = current.flatMap({ InstalledRecommendation.preferred($0.profiles, workload: workload) }),
               let model = installed.first(where: { $0.id == fit.profile.id }) {
                let profile = fit.profile
                let measured = fit.benchmark.map { "\($0.summary) · \($0.configSummary ?? "")" } ?? "Speed unmeasured for this configuration."
                let setting = profile.plannedTokens == workload.tokens ? "" : " Next launch is set to \(ContextPreference.formatTokens(profile.plannedTokens)); review context in Model settings."
                RecommendationCard(eyebrow: "Keep installed", tint: .green,
                                   title: model.name,
                                   detail: "\((profile.path as NSString).lastPathComponent)\nLaunch estimate at \(workload.contextLabel): \(SizeText.gib(fit.need)) of \(SizeText.gib(profile.info.budgetGiB)) usable memory (\(profile.kv.shortLabel) KV, \(profile.slots) slot\(profile.slots == 1 ? "" : "s")).\(setting)\n\(measured)",
                                   action: "Model settings", perform: { review(model.id) })
            } else if current == nil && !inputs.isEmpty {
                Text("Checking installed models for \(workload.contextLabel)…").font(.caption).foregroundStyle(.secondary)
            }
            if current?.mlx == true, let (pick, need) = suggested(Self.mlxPicks, workload: workload, budget: budget).first {
                downloadCard(pick, need: need, action: "Browse MLX")
            }
            if !fitsStarter && gpu > 0 {
                let compact = suggested(Self.compactPicks, workload: workload, budget: budget).first
                if let (pick, need) = compact {
                    downloadCard(pick, need: need, action: "Browse \(pick.file)")
                }
                let picks = suggested(Self.smaller, workload: workload, budget: budget).prefix(2)
                ForEach(picks, id: \.0.id) { pick, need in downloadCard(pick, need: need, action: "Browse Q4_K_M") }
                if picks.isEmpty && compact == nil {
                    Text("No curated GGUF download estimate fits this budget at \(workload.contextLabel).").font(.callout)
                }
            }
            Text("Other downloads").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.top, 6).padding(.leading, 4).accessibilityAddTraits(.isHeader)
            let mlxBytes: Int64 = 35_220_000_000
            let base = CatalogFit(bytes: mlxBytes, budget: budget, workload: workload)
            if current?.mlx == true, let remaining = base.remaining, remaining >= 0 {
                RecommendationCard(eyebrow: "Other MLX download", tint: .secondary,
                                   title: "Qwen4-35B-A3B (MLX MTP)", detail: "\(SizeText.gib(Double(mlxBytes) / ModelFootprint.gib)) download · \(base.caption()). Speed unmeasured.",
                                   action: "Browse MLX", perform: { browse("mlx-community/Qwen4-35B-A3B-oQ4e-mtp", "config.json") })
            }
            ForEach(StarterModel.defaults) { m in
                starterRow(m, budget: budget, knownLimit: gpu > 0)
            }
            if let error = downloads.storageError { Text(error).font(.caption).foregroundStyle(.red) }
            if !setup.status.isEmpty { Text(setup.status).font(.callout).textSelection(.enabled) }
        }.task(id: key) {
            let root = setup.root.appendingPathComponent("LocalModels")
            let scan = Task.detached(priority: .utility) {
                let profiles = key.inputs.compactMap { input in
                    Task.isCancelled ? nil : InstalledRecommendation.read(input, root: root)
                }
                return (profiles, StarterSetup.hasMLXWorker)
            }
            let result = await withTaskCancellationHandler(operation: { await scan.value }, onCancel: { scan.cancel() })
            if !Task.isCancelled { scanState.snapshot = (key, result.0, result.1) }
        }
    }

    private func starterRow(_ m: StarterModel, budget: Double, knownLimit: Bool) -> some View {
        let installed = self.installed.contains { $0.id == m.id && !$0.needsSetup }
        let footprint = Self.starterNeed(m, workload: catalog.workload)
        let fits = footprint.map { $0 <= budget } == true
        return VStack(alignment: .leading, spacing: 8) {
            ModelInstallRow(m, restart: { setup.install(m) }) {
                HStack(spacing: 10) {
                    IconTile(symbol: installed ? "checkmark.circle" : "shippingbox", color: installed ? .green : .secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(m.name).font(.headline).lineLimit(1)
                        HStack(spacing: 5) {
                            Text("\(m.id == "qwen" ? "UD-Q4_K_M" : "UD-IQ2_M") · \(m.size)")
                                .foregroundStyle(.secondary)
                            if installed {
                                Text("Installed").font(.caption2.weight(.semibold)).foregroundStyle(.green)
                                    .padding(.horizontal, 6).padding(.vertical, 1.5).tintedPill(.green)
                            } else {
                                Text("· Not installed").foregroundStyle(.secondary)
                            }
                        }.font(.caption)
                        if !installed && fits {
                            Text("\(catalog.workload.contextLabel) fit estimated · Speed unmeasured").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 4)
                    if !installed && setup.pending?.model.id != m.id {
                        Button("Download…") { setup.install(m) }
                            .controlSize(.small).accessibilityLabel("Review download of \(m.name)")
                    }
                }
                if let footprint, knownLimit, !installed {
                    Label(fits
                          ? "Estimated \(SizeText.gib(footprint)) to run at \(catalog.workload.contextLabel) · fit unverified until checked locally."
                          : "Estimated \(SizeText.gib(footprint)) to run at \(catalog.workload.contextLabel), over this Mac’s model budget.",
                          systemImage: fits ? "memorychip" : "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(fits ? Color.secondary : Color.orange)
                } else if footprint == nil {
                    Text("Fixed 4K launch profile · below the \(catalog.workload.contextLabel) goal.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let pending = setup.pending, pending.model.id == m.id {
                Divider()
                Text("Review download").font(.headline).accessibilityAddTraits(.isHeader)
                Text(pending.detail).font(.callout).textSelection(.enabled)
                HStack {
                    Button("Cancel", action: setup.cancelReview)
                    Button("Download \(m.size)", action: setup.confirm).buttonStyle(.borderedProminent)
                }
            }
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading).rowSurface()
    }
}


/// One recommendation style for MLX, compact MoE and curated GGUF picks.
private struct RecommendationCard: View {
    let eyebrow: String
    let tint: Color
    let title: String
    let detail: String
    let action: String
    let perform: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(eyebrow)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
                    .lineLimit(1).truncationMode(.tail)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .tintedPill(tint)
                    .help(eyebrow)
                Spacer(minLength: 4)
                Button(action: perform) {
                    HStack(spacing: 4) {
                        Text(action).fixedSize()
                        Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true)
                    }
                }
                .buttonStyle(.bordered).controlSize(.small)
                .help(action)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline).lineLimit(2)
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .rowSurface()
    }
}
