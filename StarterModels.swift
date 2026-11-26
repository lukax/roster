import AppKit
import SwiftUI

struct StarterModel: Identifiable {
    let id: String, name: String, folder: String, revision: String
    let artifacts: [(file: String, bytes: Int64)]
    var repo: String { "unsloth/\(folder)-GGUF" }
    static let defaults: [Self] = [
        Self(id: "qwen", name: "Qwen3.6-35B-A3B", folder: "Qwen3.6-35B-A3B", revision: "a483e9e6cbd595906af30beda3187c2663a1118c", artifacts: [("Qwen3.6-35B-A3B-UD-Q4_K_M.gguf", 22_134_528_992)]),
        Self(id: "deepseek", name: "DeepSeek V4 Flash", folder: "DeepSeek-V4-Flash-0731", revision: "fbbb5b93fb787c21338159b0af3318bb3f4d9768", artifacts: [5_257_664, 49_956_780_160, 40_964_890_464].enumerated().map { index, bytes in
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
    init(root: URL, onInstall: @escaping () -> Void) { self.root = root; self.onInstall = onInstall }
    static var hasRuntime: Bool {
        guard let url = Bundle.main.executableURL?.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Helpers/llama-server") else { return false }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }
    func install(_ model: StarterModel) {
        guard !Downloads.shared.items.contains(where: { $0.source.matches(.starter(model.id)) }) else { return }
        let a = NSAlert(); a.messageText = "Download \(model.name)?"
        let roomy = model.bytes < Int64(ProcessInfo.processInfo.physicalMemory)
        a.informativeText = "\(model.size) of weights · ~/Models/\(model.folder)\n\nPause or resume from the dashboard. No server will start." + (roomy ? "" : "\n\nThese weights exceed this Mac’s physical memory. Choose a smaller GGUF for local inference.")
        if let cache = DownloadActivity.cache(model) {
            if ExternalTransfer.state(modelDirectory: cache.directory, partialFiles: cache.files) != nil {
                status = "This model already has an external download. Use its Pause or Resume control below."; return
            }
            a.informativeText += "\n\nAn external cache has \(cache.progress.amount) on disk. Starting here does not reuse another downloader’s incomplete shard."
        }
        a.addButton(withTitle: "Download"); a.addButton(withTitle: "Cancel"); guard a.runModal() == .alertFirstButtonReturn else { return }
        status = ""
        Downloads.shared.start(.starter(model.id)) { [weak self] _ in
            self?.status = "\(model.name) is installed."; self?.onInstall()
        }
    }
}

struct StarterGuide: View {
    @ObservedObject var setup: StarterSetup
    @ObservedObject private var downloads = Downloads.shared
    let settings: () -> SettingsStatus
    let memory: () -> Void, login: () -> Void, browse: () -> Void
    var body: some View {
        TimelineView(.periodic(from: .now, by: 3)) { _ in
            let prefs = settings()
            VStack(alignment: .leading, spacing: 12) {
                Label("LOCAL MODELS   /   SETUP", systemImage: "checklist").font(.caption.bold()).tracking(1).foregroundStyle(.secondary)
                Text("Set up this Mac").font(.title.bold())
                Label(StarterSetup.hasRuntime ? "Inference runtime included" : "Runtime missing · reinstall the complete app bundle", systemImage: StarterSetup.hasRuntime ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(StarterSetup.hasRuntime ? Color.green : Color.orange)
                Divider()
                HStack { Text("Default models").font(.headline); Spacer(); Button("Browse alternatives", action: browse).buttonStyle(.link) }
                ForEach(StarterModel.defaults) { m in
                    let installed = m.installed(in: setup.root)
                    HStack(spacing: 12) {
                        Image(systemName: installed ? "checkmark.circle.fill" : "arrow.down.circle").font(.title2).foregroundStyle(installed ? Color.green : Color.accentColor)
                        VStack(alignment: .leading, spacing: 4) { Text(m.name).font(.headline); Text("\(m.size) · \(installed ? "Installed" : "Optional download")").font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        if !installed && !downloads.items.contains(where: { $0.source.matches(.starter(m.id)) }) {
                            Button("Download…") { setup.install(m) }
                        }
                    }.padding(12).background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                DownloadActivity(includeExternal: true)
                if !setup.status.isEmpty { Text(setup.status).font(.caption).lineLimit(3).textSelection(.enabled) }
                Divider()
                Text("Mac preferences").font(.headline)
                HStack { Label("Open at login", systemImage: "person.crop.circle"); Spacer(); Button(prefs.login + "…", action: login) }
                HStack { Label("Wired GPU budget", systemImage: "memorychip"); Spacer(); Button(prefs.wiredLabel + "…", action: memory) }
                Text("Both downloads are optional. You can return here from ••• at any time.").font(.caption).foregroundStyle(.secondary)
            }.padding(16).frame(width: 404, alignment: .leading)
        }
    }
}
