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
            var config = ModelBenchmarkResult.Config(modelID: input.id, artifact: artifact, backend: profile.backend.rawValue,
                contextTokens: profile.context, kvCache: profile.kv.lowercased(), parallelSlots: profile.slots,
                draftPath: profile.packagePath ?? profile.draftPath, mtp: mtp == "on", speculation: profile.speculation?.rawValue)
            config.resolveSettings(controlRoot: root, publisher: evidence.contains { $0.config?.sampling != nil }
                ? ModelBenchmarkResult.Config.publisherDefaults(id: input.id) : nil)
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

    private static func gpuGiB(wiredMB: UInt64?) -> Double {
        guard let wired = wiredMB else { return 0 }
        return wired > 0 ? Double(wired) / 1024 : Double(Self.device?.recommendedMaxWorkingSetSize ?? 0) / ModelFootprint.gib
    }

    var budgetGiB: Double? { Self.budgetGiB(wiredMB: settings().wiredMB) }

    static func budgetGiB(wiredMB: UInt64?) -> Double? {
        let gpu = gpuGiB(wiredMB: wiredMB)
        return gpu > 0 ? ModelFootprint.budgetGiB(physical: Self.physicalGiB, metal: gpu) : nil
    }

    enum Category: String, CaseIterable, Identifiable {
        case recommended, performance, mlx, compact, frontier
        var id: String { rawValue }
        var title: String {
            switch self {
            case .recommended: return "Recommended"
            case .performance: return "Performance"
            case .mlx: return "MLX"
            case .compact: return "Compact"
            case .frontier: return "Frontier"
            }
        }
        var symbol: String {
            switch self {
            case .recommended: return "star.fill"
            case .performance: return "bolt.fill"
            case .mlx: return "cpu"
            case .compact: return "hare"
            case .frontier: return "sparkles"
            }
        }
        var tint: Color {
            switch self {
            case .recommended: return .accentColor
            case .performance: return .accentColor
            case .mlx: return .secondary
            case .compact: return .secondary
            case .frontier: return .secondary
            }
        }
    }

    // Curated architecture dimensions, not a measurement of the remote files.
    struct DownloadPick: Identifiable {
        let name: String, id: String, file: String, bytes: Int64, nativeContext: Int
        let layers: Int, kvHeads: Int, width: Int
        var sparse = false
        var subtitle = ""
        var fixedNeedGiB: Double? = nil
        var splash = false

        var starter: StarterModel? {
            StarterModel.defaults.first { $0.repo == id && $0.artifacts.first?.file == file }
        }

        func matches(_ source: Downloads.Source) -> Bool {
            switch source {
            case .starter(let key): return starter?.id == key
            case .catalog(let revision, let paths):
                return !splash && revision.repo == id && paths.contains(file)
            case .splash(let revision, let paths, _):
                guard revision.repo == id, paths.contains(file) else { return false }
                // A Splash review may also include ordinary quants from this repo.
                return splash == SplashPackage.variants.contains { $0.repo == id && $0.path == file }
            }
        }

        func need(_ workload: ModelWorkload, physical: Double) -> Double? {
            if let fixedNeedGiB {
                return nativeContext >= workload.tokens ? fixedNeedGiB : nil
            }
            guard nativeContext >= workload.tokens,
                  !ModelFootprint.compactCandidate(bytes: Double(bytes), physicalGiB: physical) else { return nil }
            let perToken = Double(layers * kvHeads * width * 4)
            let base = sparse
                ? ModelFootprint.sparseMoEBaseGiB(weightBytes: Double(bytes), baseKVGiB: perToken * 8192 / ModelFootprint.gib)
                : ModelFootprint.baseGiB(weightBytes: Double(bytes))
            return base + Double(workload.tokens - 8192) * perToken / ModelFootprint.gib
        }
    }

    private static let qwen4GGUF = DownloadPick(
        name: "Qwen4-35B-A3B", id: "unsloth/Qwen4-35B-A3B-GGUF",
        file: "UD-IQ4_XS/Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf",
        bytes: 32_036_540_704, nativeContext: 1_048_576, layers: 10, kvHeads: 2, width: 256,
        sparse: true, subtitle: "Latest Qwen4 MoE · 1M ctx · built-in MTP")
    private static let qwen4Compact = DownloadPick(
        name: "Qwen4-35B-A3B (UD-IQ2_XXS)", id: "unsloth/Qwen4-35B-A3B-GGUF",
        file: "UD-IQ2_XXS/Qwen4-35B-A3B-UD-IQ2_XXS-00001-of-00002.gguf",
        bytes: 23_396_782_368, nativeContext: 1_048_576, layers: 10, kvHeads: 2, width: 256,
        sparse: true, subtitle: "Compact Qwen4 MoE · 1M ctx · UD-IQ2_XXS")
    private static let qwen4Splash = DownloadPick(
        name: "Qwen4-35B-A3B (Splash)", id: SplashPackage.variants[0].repo,
        file: SplashPackage.variants[0].path, bytes: Hub.splashTargetBytes(SplashPackage.variants[0]),
        nativeContext: 4096, layers: 10, kvHeads: 2, width: 256,
        sparse: true, subtitle: "Splash Metal + DFlash2 · up to 64K auto · fastest decode", fixedNeedGiB: 52.0, splash: true)
    private static let gemma4MoE = DownloadPick(
        name: "Gemma 4 26B-A4B", id: "unsloth/gemma-4-26B-A4B-it-GGUF",
        file: "gemma-4-26B-A4B-it-UD-IQ4_XS.gguf",
        bytes: 13_597_177_568, nativeContext: 262_144, layers: 5, kvHeads: 2, width: 512,
        sparse: true, subtitle: "Google Gemma 4 MoE · 256K ctx")
    private static let gemma4_12B = DownloadPick(
        name: "Gemma 4 12B", id: "unsloth/gemma-4-12b-it-GGUF",
        file: "gemma-4-12b-it-UD-Q4_K_XL.gguf",
        bytes: 7_366_423_360, nativeContext: 262_144, layers: 8, kvHeads: 1, width: 512,
        subtitle: "Google Gemma 4 dense · 256K ctx")
    private static let gemma4E4B = DownloadPick(
        name: "Gemma 4 E4B", id: "unsloth/gemma-4-E4B-it-GGUF",
        file: "gemma-4-E4B-it-UD-Q4_K_XL.gguf",
        bytes: 5_126_306_944, nativeContext: 131_072, layers: 7, kvHeads: 2, width: 512,
        subtitle: "Lightweight Gemma 4 · 128K ctx")
    private static let gemma4E2B = DownloadPick(
        name: "Gemma 4 E2B", id: "unsloth/gemma-4-E2B-it-GGUF",
        file: "gemma-4-E2B-it-UD-Q4_K_XL.gguf",
        bytes: 3_184_496_736, nativeContext: 131_072, layers: 7, kvHeads: 1, width: 512,
        subtitle: "Ultra-compact Gemma 4 · 128K ctx")

    private static let mlxPicks: [DownloadPick] = [
        DownloadPick(name: "Qwen4-35B-A3B (MLX MTP)", id: "mlx-community/Qwen4-35B-A3B-oQ4e-mtp",
                     file: "config.json", bytes: 35_215_477_491, nativeContext: 1_048_576, layers: 10, kvHeads: 2, width: 256,
                     sparse: true, subtitle: "Native MLX · compiled MTP · 1M ctx"),
        DownloadPick(name: "Gemma 4 26B-A4B (MLX 4-bit)", id: "unsloth/gemma-4-26b-a4b-it-UD-MLX-4bit",
                     file: "config.json", bytes: 16_104_634_373, nativeContext: 262_144, layers: 5, kvHeads: 2, width: 512,
                     sparse: true, subtitle: "Native MLX Gemma 4 MoE · 256K ctx"),
        DownloadPick(name: "Gemma 4 E4B (MLX 4-bit)", id: "unsloth/gemma-4-E4B-it-UD-MLX-4bit",
                     file: "config.json", bytes: 6_574_700_807, nativeContext: 131_072, layers: 7, kvHeads: 2, width: 512,
                     subtitle: "Native MLX Gemma 4 · 128K ctx"),
        DownloadPick(name: "Gemma 4 E2B (MLX 4-bit)", id: "unsloth/gemma-4-E2B-it-UD-MLX-4bit",
                     file: "config.json", bytes: 4_517_847_503, nativeContext: 131_072, layers: 7, kvHeads: 1, width: 512,
                     subtitle: "Native MLX compact Gemma 4 · 128K ctx")
    ]

    private static func starterPick(_ starter: StarterModel) -> DownloadPick? {
        // The pinned Flash launches at a fixed 4K/32K. Qwen uses full attention on ten layers.
        guard starter.id == "qwen", let file = starter.artifacts.first?.file else { return nil }
        return DownloadPick(name: starter.name, id: starter.repo, file: file, bytes: starter.bytes, nativeContext: 262_144,
                            layers: 10, kvHeads: 2, width: 256, sparse: true)
    }

    private static var deepSeekFrontier: DownloadPick? {
        guard let starter = StarterModel.defaults.first(where: { $0.id == "deepseek" }),
              let file = starter.artifacts.first?.file else { return nil }
        return DownloadPick(name: starter.name, id: starter.repo, file: file, bytes: starter.bytes,
                            nativeContext: 32_768, layers: 0, kvHeads: 0, width: 0, sparse: true,
                            subtitle: "Pinned DeepSeek V4 Flash · UD-IQ2_M",
                            fixedNeedGiB: ModelFootprint.baseGiB(id: "deepseek", weightBytes: Double(starter.bytes)))
    }

    static func starterNeed(_ starter: StarterModel, workload: ModelWorkload) -> Double? {
        starterPick(starter)?.need(workload, physical: physicalGiB)
    }

    private static let recommendedPicks: [DownloadPick] = [
        qwen4GGUF, qwen4Compact, gemma4MoE, gemma4_12B, gemma4E4B, gemma4E2B
    ]
    private static let performancePicks: [DownloadPick] = [
        DownloadPick(name: gemma4MoE.name, id: gemma4MoE.id, file: gemma4MoE.file, bytes: gemma4MoE.bytes,
                     nativeContext: gemma4MoE.nativeContext, layers: gemma4MoE.layers, kvHeads: gemma4MoE.kvHeads,
                     width: gemma4MoE.width, sparse: true, subtitle: "4B active MoE · fast decode · 256K ctx"),
        DownloadPick(name: gemma4E4B.name, id: gemma4E4B.id, file: gemma4E4B.file, bytes: gemma4E4B.bytes,
                     nativeContext: gemma4E4B.nativeContext, layers: gemma4E4B.layers, kvHeads: gemma4E4B.kvHeads,
                     width: gemma4E4B.width, subtitle: "Fast Gemma 4 · 128K ctx"),
        gemma4E2B
    ]
    private static let compactPicks: [DownloadPick] = [gemma4E4B, gemma4E2B]
    private static let curated: [DownloadPick] = mlxPicks + recommendedPicks

    static func categoryPicks(budget: Double, workload: ModelWorkload, physical: Double = physicalGiB,
                              hasMLX: Bool = StarterSetup.hasMLXWorker,
                              supportsSplash: Bool = Hub.supportsSplashInstall(SplashPackage.variants[0])) -> [(category: Category, pick: DownloadPick, need: Double)] {
        guard budget > 0 else { return [] }
        var seen = Set<String>()
        var result: [(category: Category, pick: DownloadPick, need: Double)] = []
        func key(_ pick: DownloadPick) -> String { "\(pick.id)|\(pick.file)" }
        func pickBest(_ candidates: [DownloadPick], for category: Category) {
            for pick in candidates {
                guard !seen.contains(key(pick)),
                      let need = pick.need(workload, physical: physical), need <= budget else { continue }
                seen.insert(key(pick))
                result.append((category, pick, need))
                return
            }
        }
        pickBest(recommendedPicks, for: .recommended)
        if supportsSplash && workload != .coding && budget >= (qwen4Splash.fixedNeedGiB ?? 52.0) {
            seen.insert(key(qwen4Splash))
            result.append((.performance, qwen4Splash, qwen4Splash.fixedNeedGiB ?? 52.0))
        } else {
            pickBest(performancePicks, for: .performance)
        }
        if hasMLX { pickBest(mlxPicks, for: .mlx) }
        pickBest(compactPicks, for: .compact)
        if workload == .automatic, let frontier = deepSeekFrontier,
           let need = frontier.fixedNeedGiB, need <= budget {
            seen.insert(key(frontier))
            result.append((.frontier, frontier, need))
        }
        return result
    }

    private func installedMatch(for pick: DownloadPick) -> PanelModel? {
        let mlx = pick.file == "config.json"
        let starterID = pick.starter?.id
        return installed.first { model in
            guard !model.needsSetup else { return false }
            if model.id == starterID { return true }
            guard let path = model.weightsPath else { return false }
            if mlx { return model.isMLX && (model.source?.url.path.hasPrefix("/\(pick.id)/") == true || path.contains("/Hub/\(pick.id)/")) }
            return (!pick.splash || model.isSplash) &&
                path.range(of: "/" + pick.file, options: [.caseInsensitive, .anchored, .backwards]) != nil
        }
    }

    private func suggested(_ workload: ModelWorkload, budget: Double) -> (DownloadPick, Double)? {
        for pick in Self.curated {
            let mlx = pick.file == "config.json"
            guard !mlx || StarterSetup.hasMLXWorker,
                  let need = pick.need(workload, physical: Self.physicalGiB), need <= budget else { continue }
            if installedMatch(for: pick) == nil { return (pick, need) }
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
        let gpu = Self.gpuGiB(wiredMB: settings().wiredMB)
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
                installedRow(live, action: "Open chat",
                    summary: "\(ContextPreference.formatTokens(tokens)) per chat",
                    detail: live.state == "sleeping" ? "Sending a message wakes it." : "No restart or download needed.") {
                    openChat(live.id)
                }
            } else if let fit = current.flatMap({ InstalledRecommendation.preferred($0.profiles, workload: workload) }),
                      let model = installed.first(where: { $0.id == fit.id }) {
                let timing = fit.benchmark.map { "Measured locally: \($0.summary)." } ?? "Speed unmeasured."
                if fit.availability == .waitForMemory {
                    installedRow(model, action: "Model Controls", summary: "Low memory", tint: .orange,
                        detail: "Free memory to use this model. Its next start needs about \(SizeText.gib(fit.reservationGiB)).") {
                        review(model.id)
                    }
                } else {
                    let next = model.stopped ? (model.decision == "switch" ? "Review switch" : "Start and chat") : "Model Controls"
                    installedRow(model, action: next, summary: "\(ContextPreference.formatTokens(fit.plannedTokens)) next start",
                        detail: "\(fit.kv) KV, \(fit.slots) slot\(fit.slots == 1 ? "" : "s"). Estimated \(SizeText.gib(fit.reservationGiB)). \(timing)") {
                        model.stopped ? openChat(model.id) : review(model.id)
                    }
                }
            } else if current == nil && !inputs.isEmpty {
                ProgressView("Checking installed launch plans…").controlSize(.small)
            } else if gpu > 0, let (pick, need) = suggested(workload, budget: budget) {
                if !downloads.items.contains(where: { pick.matches($0.source) }) {
                    let localNote = hasLocal ? "No installed fit verified. " : ""
                    RecommendationCard(eyebrow: "Download candidate · Unverified", tint: .accentColor, title: pick.name,
                        detail: "\(localNote)About \(SizeText.gib(need)) to run at \(workload.contextLabel), based on catalog data. \(SizeText.gib(Double(pick.bytes) / ModelFootprint.gib)) download. Local fit and speed are unverified.",
                        action: "Review files", perform: {
                            if let starter = pick.starter { setup.install(starter) } else { browse(pick.id, pick.file) }
                        })
                }
            } else {
                RecommendationCard(eyebrow: "No verified fit", tint: .secondary, title: "Check another model",
                    detail: gpu > 0 ? "No installed fit verified and no curated download estimate within budget at \(workload.contextLabel). Add local files, search, or choose another workload."
                        : "Without a memory budget, Roster can’t recommend a download. Add local files or search the catalog.",
                    action: "Add from Mac…", perform: { catalog.showingLocalImport = true })
            }
            recommendations(budget: gpu > 0 && setup.pending == nil ? budget : 0, workload: workload)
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

    private func recommendations(budget: Double, workload: ModelWorkload) -> some View {
        let picks = Self.categoryPicks(budget: budget, workload: workload)
        let transfers = Dictionary(grouping: downloads.items) { job -> Category? in
            picks.first(where: { $0.pick.matches(job.source) })?.category
        }
        let restart: ((StarterModel) -> Void)?
        if setup.pending == nil { restart = { setup.install($0) } } else { restart = nil }
        return Group {
            DownloadActivity.cards(transfers[nil] ?? [])
            DownloadActivity.externalStarters(installed: installed, recommended: { starter in
                picks.contains { $0.pick.starter?.id == starter.id }
            }, restart: restart)
            if !picks.isEmpty {
                PanelSection("Best by category", symbol: "sparkles") {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(picks, id: \.category.id) { entry in
                            if entry.category != picks.first?.category { Divider().padding(.leading, 28) }
                            categoryRow(entry.category, pick: entry.pick, need: entry.need, jobs: transfers[entry.category] ?? [])
                        }
                    }.settingsGroup()
                }
            }
        }
    }

    private func installedRow(_ model: PanelModel, action: String, summary: String, tint: Color = .green,
                              detail: String, perform: @escaping () -> Void) -> some View {
        recommendationRow(title: model.name, subtitle: "\(action) · \(summary)",
                          symbol: model.icon, tint: tint, installed: true, perform: perform)
            .settingsGroup()
            .help("\(model.name) — \(detail)")
            .accessibilityHint(detail)
    }

    @ViewBuilder
    private func categoryRow(_ category: Category, pick: DownloadPick, need: Double, jobs: [Downloads.Item]) -> some View {
        let match = installedMatch(for: pick)
        let starter = pick.starter
        let cost = "\(SizeText.bytes(pick.bytes)) download · ~\(SizeText.gib(need)) memory"
        let row = recommendationRow(title: pick.name, subtitle: pick.subtitle, symbol: category.symbol, tint: category.tint,
                                    category: category.title, cost: cost, installed: match != nil, queued: !jobs.isEmpty) {
            if let match { review(match.id) }
            else if let starter { setup.install(starter) }
            else { browse(pick.id, pick.file) }
        }
        if let starter, match == nil {
            ModelInstallRow(starter, restart: setup.install) { row }
        } else {
            row
        }
        ForEach(jobs) { job in
            DownloadActivity.nativeRow(job, nested: true).padding(.leading, 28).padding(.bottom, 8)
        }
    }

    @ViewBuilder private func recommendationRow(title: String, subtitle: String, symbol: String, tint: Color,
                                                 category: String? = nil, cost: String? = nil, installed: Bool,
                                                 queued: Bool = false, perform: @escaping () -> Void) -> some View {
        let actionable = installed || !queued
        let label = HStack(spacing: 8) {
            IconTile(symbol: symbol, color: tint, size: 20, corner: 5).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                FlowLayout(spacing: 6, lineSpacing: 3) {
                    Text(verbatim: title).font(.callout.weight(.semibold)).lineLimit(2)
                        .truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                    if let category {
                        Text(category).font(.caption2.weight(.semibold)).foregroundStyle(tint)
                            .padding(.horizontal, 6).padding(.vertical, 1.5).tintedPill(tint)
                    }
                    if installed {
                        Text("Installed").font(.caption2.weight(.semibold)).foregroundStyle(.green)
                            .padding(.horizontal, 6).padding(.vertical, 1.5).tintedPill(.green)
                    }
                }
                if let cost {
                    Text(verbatim: cost).font(.caption.monospacedDigit()).foregroundStyle(Color.panelDetail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if actionable {
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }.padding(.vertical, 8)
        if actionable {
            Button(action: perform) { label.settingsRowHover() }.buttonStyle(.plain)
                .help(installed ? "Open \(title)" : "Review files for \(title) before downloading")
        } else {
            label
        }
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
                Text(title).font(.headline).tracking(-0.01).lineLimit(2)
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(tint: tint == .secondary ? nil : tint)
    }
}
