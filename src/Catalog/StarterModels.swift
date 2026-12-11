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
        let files = model.artifacts.map(\.file).joined(separator: "\n")
        var detail = "\(model.repo) · revision \(model.revision.prefix(12))\n\(files)\nSave \(model.size) to ~/Models/\(model.folder). Nothing starts automatically." + (roomy ? "" : "\nThe weights alone exceed this Mac’s unified memory.")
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
    enum Availability: Int { case start, nextStart, reviewSwitch, waitForMemory }
    struct Input: Equatable {
        let id: String, path: String, pid: Int, availability: Availability, measuredAt: Date?, plannedTokens: Int?
    }

    let id: String, info: ModelContextInfo, kv: String, slots: Int
    let plannedTokens: Int, reservationGiB: Double, benchmark: ModelBenchmarkResult?
    let availability: Availability

    static func read(_ input: Input, root: URL) -> Self? {
        let (ok, text) = control("recommendation-info", LocalModel(id: input.id, name: input.id, logPath: ""))
        let lines = text.split(separator: "\n")
        guard ok, lines.count >= 6, let first = lines.first, let mtp = lines.last,
              let info = ModelContextInfo.parse(String(first)),
              let profile = NextStartProfile(lines: lines.dropFirst().dropLast(), expectedPath: input.path),
              profile.backend != .mlx || StarterSetup.hasMLXWorker else { return nil }
        let evidence = ModelBenchmarkResult.load(id: input.id, controlRoot: root)
        var benchmark: ModelBenchmarkResult?
        if !evidence.isEmpty, mtp == "on" || mtp == "off",
           let artifact = Hub.benchmarkIdentity(path: input.path, mlx: profile.backend == .mlx,
                                                 draft: profile.draftPath, projector: profile.projectorPath) {
            let config = ModelBenchmarkResult.Config(modelID: input.id, artifact: artifact, backend: profile.backend.rawValue,
                contextTokens: profile.context, kvCache: profile.kv.lowercased(), parallelSlots: profile.slots,
                draftPath: profile.packagePath ?? profile.draftPath, mtp: mtp == "on", speculation: profile.speculation?.rawValue)
            benchmark = evidence.first { $0.matches(config) }
        }
        return Self(id: input.id, info: info, kv: profile.kv, slots: profile.slots, plannedTokens: profile.context,
                    reservationGiB: Double(profile.reservedMiB) / 1024, benchmark: benchmark, availability: input.availability)
    }

    func fits(_ workload: ModelWorkload) -> Bool {
        // Use admission's actual reservation for the whole pool, not the price of
        // a hypothetical smaller window that would require changing preferences.
        guard reservationGiB <= info.budgetGiB else { return false }
        if workload == .automatic { return plannedTokens > 0 }
        return info.allowsOverrides && info.kvBytesPerToken > 0 && info.trainedContext >= workload.tokens &&
            plannedTokens >= workload.tokens
    }

    static func preferred(_ profiles: [Self], workload: ModelWorkload) -> Self? {
        profiles.lazy.filter { $0.fits(workload) }.min {
            if $0.availability != $1.availability { return $0.availability.rawValue < $1.availability.rawValue }
            let lhs = $0.benchmark?.decodeTokPerSec ?? 0, rhs = $1.benchmark?.decodeTokPerSec ?? 0
            if lhs != rhs { return lhs > rhs }
            return $0.reservationGiB < $1.reservationGiB
        }
    }
}

struct RecommendedModels: View {
    @ObservedObject var setup: StarterSetup
    @ObservedObject var catalog: CatalogModel
    let installed: [PanelModel]
    let review: (String) -> Void, openChat: (String) -> Void
    let settings: () -> SettingsStatus
    let browse: (String, String) -> Void
    @ObservedObject private var downloads = Downloads.shared
    private static let physicalGiB = Double(ProcessInfo.processInfo.physicalMemory) / ModelFootprint.gib
    private static let device = MTLCreateSystemDefaultDevice()
    private struct LibraryKey: Equatable {
        let inputs: [InstalledRecommendation.Input], gpu: Double
    }
    private final class LibraryScan: ObservableObject {
        @Published var snapshot: (key: LibraryKey, profiles: [InstalledRecommendation])?
    }
    @StateObject private var scanState = LibraryScan()

    private var gpuGiB: Double {
        guard let wired = settings().wiredMB else { return 0 }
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

    private static func starterPick(_ starter: StarterModel) -> DownloadPick? {
        // The pinned Flash launches at a fixed 4K. Qwen uses full attention on ten layers.
        guard starter.id == "qwen", let file = starter.artifacts.first?.file else { return nil }
        return DownloadPick(name: starter.name, id: starter.repo, file: file, bytes: starter.bytes, nativeContext: 65_536,
                            layers: 10, kvHeads: 2, width: 256, sparse: true)
    }

    static func starterNeed(_ starter: StarterModel, workload: ModelWorkload) -> Double? {
        starterPick(starter)?.need(workload, physical: physicalGiB)
    }

    private static let otherPicks = mlxPicks + compactPicks + smaller
    private static let curated = StarterModel.defaults.compactMap(starterPick) + otherPicks

    private func suggested(_ workload: ModelWorkload, budget: Double) -> (DownloadPick, Double)? {
        for pick in Self.curated {
            let mlx = pick.file == "config.json"
            guard !mlx || StarterSetup.hasMLXWorker,
                  let need = pick.need(workload, physical: Self.physicalGiB), need <= budget else { continue }
            let present = installed.contains { model in
                guard !model.needsSetup, let path = model.weightsPath else { return false }
                if mlx { return model.isMLX && (model.source?.url.path.hasPrefix("/\(pick.id)/") == true || path.contains("/Hub/\(pick.id)/")) }
                return (path as NSString).lastPathComponent.localizedCaseInsensitiveContains(pick.file) &&
                    (pick.file.hasSuffix(".gguf") || model.source?.url.path.hasPrefix("/\(pick.id)/") == true)
            }
            if !present { return (pick, need) }
        }
        return nil
    }

    init(setup: StarterSetup, catalog: CatalogModel, installed: [PanelModel], settings: @escaping () -> SettingsStatus,
         review: @escaping (String) -> Void, openChat: @escaping (String) -> Void, browse: @escaping (String, String) -> Void) {
        self.setup = setup; self.catalog = catalog; self.installed = installed
        self.settings = settings; self.review = review; self.openChat = openChat; self.browse = browse
    }

    static func liveFit(_ installed: [PanelModel], workload: ModelWorkload) -> PanelModel? {
        var best: PanelModel?
        for model in installed {
            guard !model.needsSetup, !model.isDraftHelper, model.endpointVerified, model.running || model.state == "sleeping",
                  let tokens = model.contextTokens, tokens > 0, workload == .automatic || tokens >= workload.tokens else { continue }
            if let other = best {
                if model.running != other.running {
                    if model.running { best = model }
                    continue
                }
                if (model.benchmark?.decodeTokPerSec ?? 0) <= (other.benchmark?.decodeTokPerSec ?? 0) { continue }
            }
            best = model
        }
        return best
    }

    var body: some View {
        let gpu = gpuGiB
        let workload = catalog.workload
        let budget = ModelFootprint.budgetGiB(physical: Self.physicalGiB, metal: gpu)
        let live = Self.liveFit(installed, workload: workload)
        let inputs: [InstalledRecommendation.Input] = live == nil ? installed.compactMap { model in
            guard !model.needsSetup, !model.isDraftHelper, let path = model.weightsPath else { return nil }
            let availability: InstalledRecommendation.Availability
            if model.stopped {
                switch model.decision {
                case "start": availability = .start
                case "switch": availability = .reviewSwitch
                case "start-anyway": availability = .waitForMemory
                default: return nil
                }
            } else if model.endpointVerified { availability = .nextStart } else { return nil }
            return .init(id: model.id, path: path, pid: model.workerPID, availability: availability,
                         measuredAt: model.benchmark?.timestamp, plannedTokens: model.plannedContextTokens)
        } : []
        let key = LibraryKey(inputs: inputs, gpu: gpu)
        let current = scanState.snapshot.flatMap { $0.key == key ? $0 : nil }
        let hasLocal = installed.contains { !$0.needsSetup && !$0.isDraftHelper }
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Recommended models").font(.headline).accessibilityAddTraits(.isHeader)
                Text(gpu > 0 ? "\(workload.label) · \(SizeText.gib(budget)) model memory budget"
                     : "\(workload.label) · Model memory budget unknown")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let pending = setup.pending {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Review download").font(.headline).accessibilityAddTraits(.isHeader)
                    Text(pending.detail).font(.callout).textSelection(.enabled)
                    HStack {
                        Button("Cancel", action: setup.cancelReview)
                        Button("Download \(pending.model.size)", action: setup.confirm).buttonStyle(.borderedProminent)
                    }
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading).rowSurface()
            } else if let live, let tokens = live.contextTokens {
                RecommendationCard(eyebrow: "Keep installed · Live", tint: .green, title: live.name,
                    detail: "The local endpoint reports \(ContextPreference.formatTokens(tokens)) per chat. \(live.state == "sleeping" ? "Sending a message wakes it." : "No restart or download needed.")",
                    action: "Open chat", perform: { openChat(live.id) })
            } else if let fit = current.flatMap({ InstalledRecommendation.preferred($0.profiles, workload: workload) }),
                      let model = installed.first(where: { $0.id == fit.id }) {
                let timing = fit.benchmark.map { "Measured locally: \($0.summary)." } ?? "Speed unmeasured."
                if fit.availability == .waitForMemory {
                    RecommendationCard(eyebrow: "Keep installed · Waiting for memory", tint: .orange, title: model.name,
                        detail: "This model fits the budget, but not the memory available now. Its next start needs about \(SizeText.gib(fit.reservationGiB)). Free memory to use it; no download is needed.",
                        action: "Model settings", perform: { review(model.id) })
                } else {
                    let next = model.stopped ? (model.decision == "switch" ? "Review switch" : "Start and chat") : "Model settings"
                    RecommendationCard(eyebrow: "Keep installed · Next start", tint: .green, title: model.name,
                        detail: "The next launch plan provides \(ContextPreference.formatTokens(fit.plannedTokens)) per chat (\(fit.kv) KV, \(fit.slots) slot\(fit.slots == 1 ? "" : "s")). Estimated \(SizeText.gib(fit.reservationGiB)). \(timing)",
                        action: next, perform: { model.stopped ? openChat(model.id) : review(model.id) })
                }
            } else if current == nil && !inputs.isEmpty {
                ProgressView("Checking installed launch plans…").controlSize(.small)
            } else if gpu > 0, let (pick, need) = suggested(workload, budget: budget) {
                let starter = StarterModel.defaults.first { $0.repo == pick.id && $0.artifacts.first?.file == pick.file }
                if let queued = downloads.items.first(where: { item in
                    switch item.source {
                    case .starter(let id): return starter?.id == id
                    case .catalog(let revision, let paths), .splash(let revision, let paths):
                        return revision.repo == pick.id && paths.contains { $0.localizedCaseInsensitiveContains(pick.file) }
                    }
                }) {
                    DownloadActivity.nativeRow(queued)
                } else {
                    let localNote = hasLocal ? "No installed fit verified. " : ""
                    RecommendationCard(eyebrow: "Download candidate · Unverified", tint: .accentColor, title: pick.name,
                        detail: "\(localNote)About \(SizeText.gib(need)) to run at \(workload.contextLabel), based on catalog data. \(SizeText.gib(Double(pick.bytes) / ModelFootprint.gib)) download. Local fit and speed are unverified.",
                        action: "Review files", perform: {
                            if let starter { setup.install(starter) } else { browse(pick.id, pick.file) }
                        })
                }
            } else {
                RecommendationCard(eyebrow: "No verified fit", tint: .secondary, title: "Check another model",
                    detail: gpu > 0 ? "No installed fit verified and no curated download estimate within budget at \(workload.contextLabel). Add local files, search, or choose another workload."
                        : "Without a memory budget, Roster can’t recommend a download. Add local files or search the catalog.",
                    action: "Add from Mac…", perform: { catalog.showingLocalImport = true })
            }
            DisclosureGroup("Other download options") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(StarterModel.defaults) { m in starterRow(m, budget: budget, knownLimit: gpu > 0) }
                    ForEach(Self.otherPicks, id: \.name) { pick in
                        if pick.file != "config.json" || StarterSetup.hasMLXWorker {
                            Button { browse(pick.id, pick.file) } label: {
                                Label(pick.name, systemImage: "doc.text.magnifyingglass")
                            }.buttonStyle(.link)
                        }
                    }
                    if StarterSetup.hasMLXWorker {
                        Button("Qwen4-35B-A3B (MLX MTP)") { browse("mlx-community/Qwen4-35B-A3B-oQ4e-mtp", "config.json") }.buttonStyle(.link)
                    }
                }.padding(.top, 6)
            }
            if let error = downloads.storageError { Text(error).font(.caption).foregroundStyle(.red) }
            if !setup.status.isEmpty { Text(setup.status).font(.callout).textSelection(.enabled) }
        }.task(id: key) {
            guard !key.inputs.isEmpty else { return }
            let root = setup.root.appendingPathComponent("LocalModels")
            let scan = Task.detached(priority: .utility) {
                key.inputs.compactMap { input in
                    Task.isCancelled ? nil : InstalledRecommendation.read(input, root: root)
                }
            }
            let result = await withTaskCancellationHandler(operation: { await scan.value }, onCancel: { scan.cancel() })
            if !Task.isCancelled { scanState.snapshot = (key, result) }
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
                    Text("Fixed 4K launch profile · below the \(catalog.workload.contextLabel) download target.").font(.caption).foregroundStyle(.secondary)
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
                    .fixedSize(horizontal: false, vertical: true)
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
                .buttonStyle(.borderedProminent).controlSize(.small)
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
