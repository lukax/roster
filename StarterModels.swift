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
            guard let info = try? dir.appendingPathComponent(file).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
            return info.isRegularFile == true && info.fileSize == Int(bytes)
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
        var detail = "\(model.size) · ~/Models/\(model.folder). No server will start." + (roomy ? "" : " The weights exceed this Mac’s physical memory.")
        if let cache = DownloadActivity.cache(model) {
            if ExternalTransfer.state(modelDirectory: cache.directory, partialFiles: cache.files) != nil {
                status = "This model already has an external download. Use its Pause or Resume control below."; return
            }
            detail += " An external cache has \(cache.progress.amount) on disk. An incomplete external shard cannot be reused."
        }
        pending = (model, detail)
    }
    func cancelReview() { pending = nil }
    func confirm() {
        guard let model = pending?.model else { return }
        pending = nil
        status = ""
        Downloads.shared.start(.starter(model.id)) { [weak self] _ in
            self?.status = "\(model.name) is installed."; self?.onInstall()
        }
    }
}

enum APISetup: String {
    case checking = "Checking", serving = "Serving", stopped = "Stopped", starting = "Starting"
    case missingRuntime = "Runtime missing", needsModel = "Needs a model", failed = "Launch failed", unknown = "Unverified"

    init(models: [PanelModel], runtime: Bool) {
        if models.contains(where: { $0.running && (1...65535).contains($0.port) }) { self = .serving }
        else if !runtime { self = .missingRuntime }
        else if models.isEmpty { self = .checking }
        else if models.contains(where: { $0.unavailable || $0.running }) { self = .unknown }
        else if models.contains(where: { !$0.stopped && !$0.failed }) { self = .starting }
        else if models.contains(where: \.failed) { self = .failed }
        else if models.allSatisfy(\.needsSetup) { self = .needsModel }
        else { self = .stopped }
    }
    var detail: String {
        switch self {
        case .checking: return "Reading local server status."
        case .serving: return "Verified local API endpoints:"
        case .stopped: return "No managed server is running. Start an installed model from the library."
        case .starting: return "The server is loading; its API is not ready yet."
        case .missingRuntime: return "Reinstall the complete app bundle to restore the inference runtime."
        case .needsModel: return "Install model weights below, then start the model from the library."
        case .failed: return "Open the model’s launch log in the library."
        case .unknown: return "The app could not verify the local endpoint."
        }
    }
}

struct StarterGuide: View {
    @ObservedObject var setup: StarterSetup
    @ObservedObject private var downloads = Downloads.shared
    let models: [PanelModel]
    let settings: () -> SettingsStatus
    let memory: () -> Void, login: () -> Void, browse: () -> Void, quit: () -> Void
    var body: some View {
        TimelineView(.periodic(from: .now, by: 3)) { _ in
            let prefs = settings()
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: "Components".uppercased()).font(.caption.weight(.semibold)).tracking(1).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 9) {
                    component("Menu bar UI", status: "Running", icon: "menubar.rectangle", color: .green)
                    Text("Dashboard, chat and workspace controls. Quitting the UI leaves model servers running.").font(.caption).foregroundStyle(.secondary)
                    Divider()
                    let runtime = StarterSetup.hasRuntime
                    let api = APISetup(models: models, runtime: runtime)
                    component("Model server / API", status: api.rawValue, icon: "server.rack", color: api == .serving ? .green : api == .failed || api == .missingRuntime ? .red : .secondary)
                    Text("\(runtime ? "Runtime bundled" : "Runtime missing") · \(api.detail)").font(.caption).foregroundStyle(.secondary)
                    ForEach(models.filter { $0.running && (1...65535).contains($0.port) }) { model in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.name).lineLimit(1)
                            Text(verbatim: "http://127.0.0.1:\(model.port)/v1").font(.caption.monospaced()).textSelection(.enabled)
                        }.font(.caption)
                    }
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                Text(verbatim: "Preferences".uppercased()).font(.caption.weight(.semibold)).tracking(1).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    setting("Open at login", value: prefs.login, icon: "person.crop.circle", action: login)
                    setting("GPU memory budget", value: prefs.wiredLabel, icon: "memorychip", action: memory)
                    Toggle("Auto-start last model at launch", isOn: Binding(get: {
                        UserDefaults.standard.string(forKey: "autoStartModel") != nil
                    }, set: { on in
                        if on { UserDefaults.standard.set("last", forKey: "autoStartModel") }
                        else { UserDefaults.standard.removeObject(forKey: "autoStartModel") }
                    })).font(.callout)
                }.padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                Divider()
                HStack { Text(verbatim: "Default models".uppercased()).font(.caption.weight(.semibold)).tracking(1).foregroundStyle(.secondary); Spacer(); Button("Browse alternatives", action: browse).buttonStyle(.link) }
                ForEach(StarterModel.defaults) { m in
                    let installed = m.installed(in: setup.root)
                    // Mirrors the admission helper: the launch footprint (weights +
                    // cache/overhead) must fit the GPU budget (wired limit or Metal's
                    // recommendation), not just physical memory.
                    let physical = Double(ProcessInfo.processInfo.physicalMemory)
                    let metal = MTLCreateSystemDefaultDevice().map { Double($0.recommendedMaxWorkingSetSize) } ?? physical
                    let budget = min(metal, physical * 0.92)
                    let candidate = Double(m.bytes) + max(4, Double(m.bytes) * 0.20) + 1
                    let roomy = candidate < budget
                    ModelInstallRow(m, restart: { setup.install(m) }) {
                    HStack(spacing: 12) {
                        Image(systemName: installed ? "checkmark.circle.fill" : "arrow.down.circle").font(.title2).foregroundStyle(installed ? Color.green : Color.accentColor)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(m.name).font(.headline)
                            Text(verbatim: "\(m.size) · \(installed ? "Installed" : roomy ? "Optional download" : "Exceeds this Mac's memory")")
                                .font(.caption).foregroundStyle(installed || roomy ? Color.secondary : Color.orange)
                        }
                        Spacer()
                        if !installed {
                            Button("Download…") { setup.install(m) }
                        }
                    }
                    }.padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                if let pending = setup.pending {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Download \(pending.model.name)?").font(.headline)
                        Text(pending.detail).font(.caption).foregroundStyle(.secondary)
                        HStack { Button("Cancel", action: setup.cancelReview); Button("Download", action: setup.confirm).buttonStyle(.borderedProminent) }
                    }
                }
                if let error = downloads.storageError { Text(error).font(.caption).foregroundStyle(.red) }
                if !setup.status.isEmpty { Text(setup.status).font(.caption).lineLimit(3).textSelection(.enabled) }
                Divider()
                Button(action: quit) { Label("Quit Local Models", systemImage: "power") }
                    .help("Quit the menu bar app. Running model servers stay online.")
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func component(_ title: String, status: String, icon: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Label(title, systemImage: icon).fontWeight(.medium)
            Spacer(minLength: 8)
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(status).font(.caption.weight(.semibold))
            }.padding(.horizontal, 8).padding(.vertical, 3)
                .background(.quaternary.opacity(0.6), in: Capsule())
                .foregroundStyle(color)
        }.accessibilityElement(children: .combine)
    }
    private func setting(_ name: String, value: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary)
                Text(name); Text(value).fontWeight(.semibold).monospacedDigit()
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
            }.padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("\(name): \(value)")
    }
}
