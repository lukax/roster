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
    static var hasMLXWorker: Bool {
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

struct RecommendedModels: View {
    @ObservedObject var setup: StarterSetup
    let settings: () -> SettingsStatus
    let browse: (String, String) -> Void
    @ObservedObject private var downloads = Downloads.shared
    private static let physicalGiB = Double(ProcessInfo.processInfo.physicalMemory) / ModelFootprint.gib
    private static let device = MTLCreateSystemDefaultDevice()

    private var gpuGiB: Double {
        let wired = settings().wiredMB ?? 0
        return wired > 0 ? Double(wired) / 1024 : Double(Self.device?.recommendedMaxWorkingSetSize ?? 0) / ModelFootprint.gib
    }

    var budgetGiB: Double? {
        let gpu = gpuGiB
        return gpu > 0 ? ModelFootprint.budgetGiB(physical: Self.physicalGiB, metal: gpu) : nil
    }

    // Same F16 KV allowance above the base 8K context as packaging/admission.swift.
    // Cache dimensions are from the curated models' configs; launch reads the actual GGUF.
    private static func extraKV(tokens: Int, layers: Int, kvHeads: Int, headWidth: Int) -> Double {
        Double((tokens - 8192) * layers * kvHeads * headWidth * 4) / ModelFootprint.gib
    }

    private struct CatalogPick: Identifiable {
        let id: String, name: String, file: String, bytes: Int64, standardNeed: Double, compactCacheGiB: Double?
        var need: Double { need(on: RecommendedModels.physicalGiB) }
        func need(on physical: Double) -> Double {
            guard let compactCacheGiB, ModelFootprint.compactCandidate(bytes: Double(bytes), physicalGiB: physical) else { return standardNeed }
            return ModelFootprint.compactGiB(bytes: Double(bytes), cacheGiB: compactCacheGiB)
        }
        init(name: String, owner: String, bytes: Int64, extraGiB: Double, compactCacheGiB: Double? = nil) {
            self.name = name
            self.bytes = bytes
            self.id = "\(owner)/\(name)-GGUF"
            self.file = "\(name)-Q4_K_M.gguf"
            self.standardNeed = ModelFootprint.baseGiB(weightBytes: Double(bytes)) + extraGiB
            self.compactCacheGiB = compactCacheGiB
        }
    }
    // Largest to smallest launch footprint. Bytes are for the single Q4_K_M file in each HF repo.
    private static let smaller = [
        CatalogPick(name: "Qwen3-14B", owner: "unsloth", bytes: 9_001_753_984, extraGiB: extraKV(tokens: 40_960, layers: 40, kvHeads: 8, headWidth: 128)),
        CatalogPick(name: "Qwen3-8B", owner: "unsloth", bytes: 5_027_784_512, extraGiB: extraKV(tokens: 40_960, layers: 36, kvHeads: 8, headWidth: 128)),
        CatalogPick(name: "Qwen2.5-3B-Instruct", owner: "bartowski", bytes: 1_929_903_264, extraGiB: extraKV(tokens: 32_768, layers: 36, kvHeads: 2, headWidth: 128)),
        CatalogPick(name: "SmolLM2-1.7B-Instruct", owner: "bartowski", bytes: 1_055_609_824, extraGiB: 0),
        CatalogPick(name: "SmolLM2-360M-Instruct", owner: "bartowski", bytes: 270_590_880, extraGiB: 0),
        CatalogPick(name: "SmolLM2-135M-Instruct", owner: "bartowski", bytes: 105_454_432, extraGiB: 0,
                    compactCacheGiB: Double(ModelFootprint.compactContext * 30 * 3 * 64 * 4) / ModelFootprint.gib)
    ]

    init(setup: StarterSetup, settings: @escaping () -> SettingsStatus, browse: @escaping (String, String) -> Void) {
        self.setup = setup
        self.settings = settings
        self.browse = browse
    }

    private static func need(_ starter: StarterModel) -> Double {
        // The Qwen hybrid uses full attention on 10 of its 40 layers; Flash uses its compact 4K profile.
        let extra = starter.id == "qwen" ? extraKV(tokens: 65_536, layers: 10, kvHeads: 2, headWidth: 256) : 0
        return ModelFootprint.baseGiB(id: starter.id, weightBytes: Double(starter.bytes)) + extra
    }

    static func bestDefault(physicalGiB: Double, gpuGiB: Double) -> (budget: Double, id: String?) {
        let budget = ModelFootprint.budgetGiB(physical: physicalGiB, metal: gpuGiB)
        let id = StarterModel.defaults.first { need($0) <= budget }?.id
            ?? smaller.first { $0.need(on: physicalGiB) <= budget }?.id
        return (budget, id)
    }

    private struct MLXPick: Identifiable {
        let id: String, name: String, bytes: Int64, need: Double
    }
    private static let mlxPicks: [MLXPick] = [
        MLXPick(id: "mlx-community/Qwen4-35B-A3B-oQ4e-mtp", name: "Qwen4-35B-A3B (MLX MTP)", bytes: 35_220_000_000, need: 39.0),
        MLXPick(id: "mlx-community/Qwen3-30B-A3B-4bit", name: "Qwen3-30B-A3B (MLX 4-bit)", bytes: 18_468_359_372, need: 20.5),
        MLXPick(id: "mlx-community/Qwen3-30B-A3B-3bit", name: "Qwen3-30B-A3B (MLX 3-bit MoE)", bytes: 14_500_000_000, need: 16.5),
        MLXPick(id: "mlx-community/Qwen3-14B-4bit", name: "Qwen3-14B (MLX 4-bit)", bytes: 9_019_431_321, need: 11.5),
        MLXPick(id: "mlx-community/Qwen3-8B-4bit", name: "Qwen3-8B (MLX 4-bit)", bytes: 4_939_212_390, need: 7.0),
        MLXPick(id: "mlx-community/Qwen2.5-3B-Instruct-4bit", name: "Qwen2.5-3B-Instruct (MLX 4-bit)", bytes: 1_825_361_100, need: 3.0)
    ]

    private struct CompactMoEPick: Identifiable {
        let id: String, repo: String, name: String, quant: String, bytes: Int64, need: Double
    }
    private static let compactMoEPicks: [CompactMoEPick] = [
        CompactMoEPick(id: "qwen36-ud-q3-k-xl", repo: "unsloth/Qwen3.6-35B-A3B-GGUF", name: "Qwen3.6-35B-A3B (UD-Q3_K_XL)", quant: "UD-Q3_K_XL", bytes: 16_800_000_000, need: 19.5),
        CompactMoEPick(id: "qwen36-ud-q2-k-xl", repo: "unsloth/Qwen3.6-35B-A3B-GGUF", name: "Qwen3.6-35B-A3B (UD-Q2_K_XL)", quant: "UD-Q2_K_XL", bytes: 12_300_000_000, need: 15.0)
    ]

    var body: some View {
        let gpu = gpuGiB
        let (budget, preferred) = Self.bestDefault(physicalGiB: Self.physicalGiB, gpuGiB: gpu)
        let fitsStarter = StarterModel.defaults.contains { $0.id == preferred }
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Recommended models").font(.headline).accessibilityAddTraits(.isHeader)
                if gpu > 0 {
                    Text("Chosen for \(SizeText.gib(budget)) of usable model memory on this Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if StarterSetup.hasMLXWorker && gpu > 0, let mlxPick = Self.mlxPicks.first(where: { $0.need <= budget }) {
                RecommendationCard(eyebrow: "Fastest on Apple Silicon · Native MLX", tint: .teal,
                                   title: mlxPick.name,
                                   detail: "\(SizeText.gib(Double(mlxPick.bytes) / ModelFootprint.gib)) download · about \(SizeText.gib(mlxPick.need)) to run",
                                   action: "Browse MLX",
                                   perform: { browse(mlxPick.id, "config.json") })
                    .accessibilityLabel("Browse MLX for \(mlxPick.name)")
            }
            if !fitsStarter && gpu > 0 {
                if let moePick = Self.compactMoEPicks.first(where: { $0.need <= budget }) {
                    RecommendationCard(eyebrow: "Compact MoE · Dynamic quant", tint: .indigo,
                                       title: moePick.name,
                                       detail: "\(SizeText.gib(Double(moePick.bytes) / ModelFootprint.gib)) download · about \(SizeText.gib(moePick.need)) to run",
                                       action: "Browse \(moePick.quant)",
                                       perform: { browse(moePick.repo, moePick.quant) })
                        .accessibilityLabel("Browse \(moePick.quant) for \(moePick.name)")
                }
                let picks = Self.smaller.drop(while: { $0.need > budget }).prefix(2)
                if picks.isEmpty, let smallest = Self.smaller.last {
                    Text("No curated model fits this budget. The smallest needs about \(SizeText.gib(smallest.need)).")
                        .font(.callout)
                }
                ForEach(picks) { pick in
                    let best = pick.id == picks.first?.id
                    RecommendationCard(eyebrow: best ? "Best default for this Mac" : "Smaller alternative",
                                       tint: best ? .accentColor : .secondary,
                                       title: pick.name,
                                       detail: "\(SizeText.gib(Double(pick.bytes) / ModelFootprint.gib)) download · about \(SizeText.gib(pick.need)) to run",
                                       action: "Browse Q4_K_M",
                                       perform: { browse(pick.id, pick.file) })
                        .accessibilityLabel("Browse Q4_K_M for \(pick.name)")
                }
            }
            if !fitsStarter {
                Text("Other downloads").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.top, 6).padding(.leading, 4).accessibilityAddTraits(.isHeader)
            }
            ForEach(StarterModel.defaults) { m in
                starterRow(m, budget: budget, knownLimit: gpu > 0)
            }
            if let error = downloads.storageError { Text(error).font(.caption).foregroundStyle(.red) }
            if !setup.status.isEmpty { Text(setup.status).font(.callout).textSelection(.enabled) }
        }
    }

    private func starterRow(_ m: StarterModel, budget: Double, knownLimit: Bool) -> some View {
        let installed = m.installed(in: setup.root)
        let footprint = Self.need(m)
        let fits = footprint <= budget
        let best = m.id == "qwen"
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
                        if fits {
                            Text(best ? "Best default for chat and coding" : "Larger alternative · 4K context")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(best ? Color.accentColor : Color.secondary)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background {
                                    if best { Capsule().fill(Color.accentColor.opacity(0.13)) }
                                    else { Capsule().fill(.quaternary.opacity(0.55)) }
                                }
                                .fixedSize()
                        }
                    }
                    Spacer(minLength: 4)
                    if !installed && setup.pending?.model.id != m.id {
                        Button("Download…") { setup.install(m) }
                            .controlSize(.small).accessibilityLabel("Review download of \(m.name)")
                    }
                }
                if knownLimit {
                    Label(fits
                          ? "About \(SizeText.gib(footprint)) to run · \(SizeText.gib(budget - footprint)) left in budget"
                          : "Not a fit: needs about \(SizeText.gib(footprint)), over this Mac’s model budget.",
                          systemImage: fits ? "memorychip" : "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(fits ? Color.secondary : Color.orange)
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
                .help("\(action) in the catalog")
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
