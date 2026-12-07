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

enum APISetup: String {
    case serving = "Serving", sleeping = "Sleeping", stopped = "Stopped", starting = "Starting"
    case missingRuntime = "Runtime missing", needsModel = "Needs a model", failed = "Launch failed", unknown = "Unverified"

    init(models: [PanelModel], runtime: Bool) {
        if models.contains(where: { $0.endpointVerified && $0.state == "ready" }) { self = .serving }
        else if models.contains(where: { $0.endpointVerified && $0.state == "sleeping" }) { self = .sleeping }
        else if !runtime { self = .missingRuntime }
        else if models.contains(where: { $0.unavailable || $0.running }) { self = .unknown }
        else if models.contains(where: { !$0.stopped && !$0.failed }) { self = .starting }
        else if models.contains(where: \.failed) { self = .failed }
        else if models.allSatisfy(\.needsSetup) { self = .needsModel }
        else { self = .stopped }
    }
    var detail: String {
        switch self {
        case .serving: return "Verified local API endpoints:"
        case .sleeping: return "Model memory released. The next request wakes the model."
        case .stopped: return "No managed server is running. Start an installed model from the library."
        case .starting: return "The server is loading; its API is not ready yet."
        case .missingRuntime: return "Restore the complete Roster.app from your offline copy or app ZIP."
        case .needsModel: return "No complete model weights found. Restore your local files, or download a model when online."
        case .failed: return "Open the model’s launch log in the library."
        case .unknown: return "The app could not verify the local endpoint."
        }
    }
}

@MainActor final class OmpPluginConnection: ObservableObject {
    static let shared = OmpPluginConnection()
    @Published private(set) var busy = false
    @Published private(set) var message = ""

    func setUp(manual: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            let result = await Task.detached(priority: .utility) { OmpPluginSetup.installIfNeeded(manual: manual) }.value
            switch result {
            case .skipped: message = ""
            case .notInstalledHere: message = manual ? "Open Roster from ~/Applications/Roster.app to set up the plugin." : ""
            case .missingCLI: message = "omp not found. Install omp, then try again here."
            case .existing: message = "The plugin is already installed. Its omp settings were left unchanged."
            case .linked: message = "Plugin linked. Open a new omp session and choose a Roster model in /model."
            case .failed: message = "Setup failed. Check that omp plugin list works in Terminal, then try again."
            }
            busy = false
            if result == .linked || result == .failed { ModelActivity.shared.record(message, error: result == .failed) }
        }
    }
}

struct StarterGuide: View {
    @ObservedObject var setup: StarterSetup
    @ObservedObject private var inventory = ToolInventory.shared
    @ObservedObject private var ompConnection = OmpPluginConnection.shared
    @AppStorage("autoStartModel") private var autoStartID: String?
    @AppStorage("modelIdleMinutes") private var idleMinutes = 15
    @ObservedObject private var repairSession = RepairSession.shared
    let models: [PanelModel]
    let settings: () -> SettingsStatus
    let externalServers: String, busy: Bool
    @ObservedObject private var updates = RuntimeUpdates.shared
    @AppStorage(AutoUpdates.key) private var autoUpdates = true
    @ObservedObject private var appUpdates = AppUpdates.shared
    let restart: (String) -> Void
    let changed: () -> Void, openModel: (String) -> Void, repair: () -> Void
    private final class Search: ObservableObject { @Published var text = "" }
    @StateObject private var search = Search()
    @FocusState private var filterFocused: Bool
    var body: some View {
        TimelineView(.periodic(from: .now, by: 3)) { _ in
            let runtime = StarterSetup.hasRuntime
            let api = APISetup(models: models, runtime: runtime)
            let term = search.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let matches: (String) -> Bool = { term.isEmpty || $0.localizedCaseInsensitiveContains(term) }
            let runtimeMatch = matches("Auto updates llama.cpp runtime installed build latest stable check now automatic checks Roster app updates GitHub releases")
            let prefs = runtimeMatch || matches("Preferences GPU memory budget Workspace folder access Auto-start last model Sleep idle models Open at login")
            let services = runtimeMatch || matches("Local services Repair assistant Model connections omp plugin Model API Web UI server Component checks External llama.cpp servers") || LocalComponent.allCases.contains { matches($0.title) }
            let listed = models.filter { matches("Model settings") || $0.matchesFilter(term) }.sorted { $0.endpointVerified && !$1.endpointVerified }
            VStack(alignment: .leading, spacing: 12) {
                PanelSearchField(text: $search.text)
                    .focused($filterFocused).onAppear { filterFocused = true }
                if prefs {
                heading("Preferences")
                VStack(alignment: .leading, spacing: 0) {
                    PanelPreferences(kind: .memory, current: settings, changed: changed)
                    Divider()
                    Toggle(isOn: Binding(get: { WorkspaceFolder.accessEnabled }, set: {
                        WorkspaceFolder.accessEnabled = $0
                        changed()
                    })) { preferenceLabel("Workspace folder access", icon: "folder.badge.gearshape") }
                    .toggleStyle(SettingsToggleStyle()).padding(.vertical, 8)
                    .help("Allow Workspace to read its shared folder and propose new files for your review. Turning this off closes the open Workspace without forgetting saved folders.")
                    Divider()
                    Toggle(isOn: Binding(get: { autoStartID != nil }, set: { autoStartID = $0 ? "last" : nil })) {
                        preferenceLabel("Auto-start last model", icon: "play.circle")
                    }.toggleStyle(SettingsToggleStyle()).padding(.vertical, 8).help("Start the last used model when the app opens.")
                    Divider()
                    HStack(spacing: 8) {
                        Image(systemName: "moon").frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
                        Text("Sleep idle models")
                        Spacer()
                        Picker("Sleep idle models", selection: $idleMinutes) {
                            Text("Never").tag(0)
                            ForEach([5, 15, 30, 60], id: \.self) { Text("\($0) min").tag($0) }
                        }.labelsHidden().fixedSize()
                    }.padding(.vertical, 8).help("Release model memory after inactivity. A message wakes the model. Changes apply on the next model start.")
                    Divider()
                    PanelPreferences(kind: .login, current: settings, changed: changed)
                    Divider()
                    Toggle(isOn: Binding(get: { autoUpdates }, set: {
                        AutoUpdates.set($0, in: .standard, runtime: updates, app: appUpdates)
                    })) { preferenceLabel("Auto updates", icon: "arrow.triangle.2.circlepath") }
                        .toggleStyle(SettingsToggleStyle()).padding(.vertical, 8)
                        .help("Check daily for new Roster and llama.cpp releases. Alerts only; nothing is installed automatically.")
                }.font(.callout).padding(.horizontal, 12).rowSurface()
                }

                if !listed.isEmpty || matches("Model settings") {
                    heading("Model settings")
                    if listed.isEmpty { Text("No models in the library.").foregroundStyle(.secondary) }
                    else {
                        VStack(spacing: 0) {
                            ForEach(listed) { model in
                                setting(model.name, value: model.endpointVerified ? model.chatReadiness : "", icon: model.icon) { openModel(model.id) }
                                if model.id != listed.last?.id { Divider() }
                            }
                        }.font(.callout).padding(.horizontal, 12).rowSurface()
                    }
                } else if !prefs && !services { Text("No matching settings").foregroundStyle(.secondary) }
                if services {
                heading("Local services").id("local-services")
                VStack(alignment: .leading, spacing: 0) {
                    ServiceRow("Roster app", status: appUpdates.availableBuild.map { "Update available · \($0)" } ?? appUpdates.installed.map { "v\($0)" } ?? "Unknown version",
                               icon: "macwindow", color: appUpdates.availableBuild == nil ? nil : .orange) {
                        ReleaseDetails(updates: appUpdates, installedLabel: "Installed version", latestLabel: "Latest release", format: { $0.description })
                        Button("Copy releases URL") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("https://github.com/lukax/roster/releases/latest", forType: .string)
                        }
                    }
                    Divider()
                    component(.server)
                    Divider()
                    ServiceRow("Model connections", status: api.rawValue, icon: "cable.connector", color: api == .serving ? .green : api == .failed || api == .missingRuntime ? .red : .secondary) {
                        Text(api.detail)
                        ForEach(models.filter { PanelModel.registered($0.state) }) { model in
                            let url = model.endpointVerified ? URL(string: "http://127.0.0.1:\(model.port)/") : nil
                            VStack(alignment: .leading, spacing: 4) {
                                Text(model.name + " · " + model.caption).fontWeight(.medium)
                                if let url {
                                    Text(verbatim: url.appendingPathComponent("v1").absoluteString)
                                        .font(.caption.monospaced()).textSelection(.enabled)
                                }
                                HStack {
                                    if let url { Link("Open Web UI", destination: url) }
                                    Button("Restart server…") { restart(model.id) }
                                        .disabled(busy || model.needsSetup)
                                }.controlSize(.small)
                            }
                        }
                        Divider()
                        Button(ompConnection.busy ? "Checking omp…" : "Set up omp plugin") { ompConnection.setUp(manual: true) }
                            .controlSize(.small).disabled(ompConnection.busy)
                        if !ompConnection.busy && !ompConnection.message.isEmpty {
                            Text(ompConnection.message).textSelection(.enabled)
                        }
                    }
                    Divider()
                    ServiceRow("External llama.cpp servers", status: externalSummary, icon: "network", color: .secondary) {
                        Text(verbatim: externalServers).font(.caption.monospaced()).textSelection(.enabled)
                        Text("Servers under your account, managed outside this app. Roster won’t stop or restart them.")
                    }
                    Divider()
                    ForEach(LocalComponent.allCases, id: \.self) { item in
                        if item != .server {
                            component(item)
                            Divider()
                        }
                    }
                    setting("Repair assistant", value: repairSession.ready ? "Ready" : "Not connected", icon: "stethoscope", action: repair)
                        .font(.callout)
                }.padding(.horizontal, 12).rowSurface()
                }

            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func preferenceLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title)
        }
    }

    @ViewBuilder private func component(_ item: LocalComponent) -> some View {
        let check = inventory.result(for: item)
        let update = item == .server && check.state == .ready ? updates.availableBuild : nil
        let status = inventory.checking ? "Checking…" : update.map { "Update available · b\($0)" } ?? check.state.rawValue
        VStack(alignment: .leading, spacing: 0) {
            if item == .server {
                ServiceRow(item.title, status: status, icon: item.icon, color: update == nil ? check.state.color : .orange) {
                    ReleaseDetails(updates: updates, installedLabel: "Installed build", latestLabel: "Latest stable build", format: { "b\($0)" })
                }
            } else {
                ServiceLabel(title: item.title, status: status, icon: item.icon, color: check.state.color)
                    .accessibilityElement(children: .combine)
            }
            if check.state == .failed {
                Text(verbatim: check.detail)
                    .font(.caption).foregroundStyle(.secondary).padding(.leading, 28).padding(.bottom, 8)
            }
        }
        .contentShape(Rectangle())
        .help(check.detail + "\nControl-click for component actions.")
        .contextMenu { ComponentActions(item: item, inventory: inventory) }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.headline).accessibilityAddTraits(.isHeader)
    }
    private var externalSummary: String {
        switch externalServers {
        case "None detected": return "None"
        case "Detection unavailable": return "Unavailable"
        case "Checking…": return "Checking…"
        default: return "Detected"
        }
    }
    private func setting(_ name: String, value: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(name)
                Spacer(minLength: 6)
                Text(value).foregroundStyle(.secondary).monospacedDigit()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
            }.padding(.vertical, 8).frame(maxWidth: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("\(name): \(value)")
    }
}

private struct ServiceLabel: View {
    let title: String, status: String, icon: String, color: Color?
    var expanded: Bool? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title)
            Spacer(minLength: 6)
            if let color { Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true) }
            Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if let expanded {
                Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption).foregroundStyle(.secondary)
            }
        }.font(.callout).padding(.vertical, 8).contentShape(Rectangle())
    }
}

struct ServiceRow<Detail: View>: View {
    private final class Expansion: ObservableObject { @Published var open = false }
    @StateObject private var expansion = Expansion()
    let title: String, status: String, icon: String, color: Color?
    @ViewBuilder let detail: () -> Detail

    init(_ title: String, status: String, icon: String, color: Color? = nil, @ViewBuilder detail: @escaping () -> Detail) {
        self.title = title; self.status = status; self.icon = icon; self.color = color; self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { expansion.open.toggle() } label: {
                ServiceLabel(title: title, status: status, icon: icon, color: color, expanded: expansion.open)
            }.buttonStyle(.plain).accessibilityLabel("\(title): \(status)")
                .accessibilityValue(expansion.open ? "Expanded" : "Collapsed")
            if expansion.open {
                VStack(alignment: .leading, spacing: 6, content: detail)
                    .font(.caption).foregroundStyle(.secondary).padding(.leading, 28).padding(.bottom, 10)
            }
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

    var body: some View {
        let gpu = gpuGiB
        let (budget, preferred) = Self.bestDefault(physicalGiB: Self.physicalGiB, gpuGiB: gpu)
        let fitsStarter = StarterModel.defaults.contains { $0.id == preferred }
        VStack(alignment: .leading, spacing: 10) {
            Text("Recommended models").font(.headline).accessibilityAddTraits(.isHeader)
            if !fitsStarter && gpu > 0 {
                let picks = Self.smaller.drop(while: { $0.need > budget }).prefix(2)
                if picks.isEmpty, let smallest = Self.smaller.last {
                    Text("No curated model fits this budget. The smallest needs about \(SizeText.gib(smallest.need)).")
                        .font(.callout)
                }
                ForEach(picks) { pick in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(pick.id == picks.first?.id ? "Best default for this Mac" : "Smaller alternative").font(.caption).foregroundStyle(.secondary)
                        Text(pick.name).font(.headline)
                        Text("\(SizeText.gib(Double(pick.bytes) / ModelFootprint.gib)) download · about \(SizeText.gib(pick.need)) to run")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Browse Q4_K_M") { browse(pick.id, pick.file) }
                            .controlSize(.small).accessibilityLabel("Browse Q4_K_M for \(pick.name)")
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading).rowSurface()
                }
            }
            if !fitsStarter {
                Text("Other downloads").font(.headline).accessibilityAddTraits(.isHeader)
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
        return VStack(alignment: .leading, spacing: 8) {
            if fits {
                Text(m.id == "qwen" ? "Best default for chat and coding" : "Larger alternative · 4K context")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ModelInstallRow(m, restart: { setup.install(m) }) {
                HStack(spacing: 10) {
                    IconTile(symbol: installed ? "checkmark.circle" : "shippingbox", color: installed ? .green : .secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(m.name).font(.headline)
                        Text("\(m.id == "qwen" ? "UD-Q4_K_M" : "UD-IQ2_M") · \(m.size) · \(installed ? "Installed" : "Not installed")")
                            .font(.caption).foregroundStyle(.secondary)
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
                        .font(.caption).foregroundStyle(.secondary)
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
