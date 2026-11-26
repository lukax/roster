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
    @Published private(set) var current: String?
    @Published private(set) var status = ""
    private var transfer: Task<Void, Never>?
    init(root: URL, onInstall: @escaping () -> Void) { self.root = root; self.onInstall = onInstall }
    static var hasRuntime: Bool {
        guard let url = Bundle.main.executableURL?.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Helpers/llama-server") else { return false }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }
    func install(_ model: StarterModel) {
        guard current == nil else { return }
        let a = NSAlert(); a.messageText = "Download \(model.name)?"
        let roomy = model.bytes < Int64(ProcessInfo.processInfo.physicalMemory)
        a.informativeText = "\(model.size) of weights · ~/Models/\(model.folder)\n\nCompleted files are reused. No server will start." + (roomy ? "" : "\n\nThese weights exceed this Mac’s physical memory. Choose a smaller GGUF for local inference.")
        a.addButton(withTitle: "Download"); a.addButton(withTitle: "Cancel"); guard a.runModal() == .alertFirstButtonReturn else { return }
        current = model.id; status = "Checking disk space…"
        transfer = Task { [self] in
            defer { current = nil; transfer = nil }
            do {
                _ = try await Hub.installStarter(model) { text in Task { @MainActor in if self.current == model.id { self.status = text } } }
                status = "\(model.name) is installed."; onInstall()
            } catch { status = Task.isCancelled ? "Download canceled. Completed files are kept." : error.localizedDescription }
        }
    }
    func cancel() { transfer?.cancel() }
}

struct StarterGuide: View {
    @ObservedObject var setup: StarterSetup
    let settings: () -> SettingsStatus
    let memory: () -> Void, login: () -> Void, browse: () -> Void
    var body: some View {
        TimelineView(.periodic(from: .now, by: 3)) { _ in
            let prefs = settings()
            VStack(alignment: .leading, spacing: 16) {
                Label("LOCAL MODELS   /   SETUP", systemImage: "cpu").font(.caption.bold()).tracking(1).foregroundStyle(.secondary)
                Text("Make this Mac ready").font(.largeTitle.bold())
                Label(StarterSetup.hasRuntime ? "Inference runtime included" : "Runtime missing · reinstall the complete app bundle", systemImage: StarterSetup.hasRuntime ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(StarterSetup.hasRuntime ? Color.green : Color.orange)
                Divider()
                HStack { Text("Choose a model").font(.headline); Spacer(); Button("Browse smaller models…", action: browse).buttonStyle(.link) }
                ForEach(StarterModel.defaults) { m in
                    let installed = m.installed(in: setup.root)
                    HStack(spacing: 12) {
                        Image(systemName: installed ? "checkmark.circle.fill" : "arrow.down.circle").font(.title2).foregroundStyle(installed ? Color.green : Color.accentColor)
                        VStack(alignment: .leading, spacing: 4) { Text(m.name).font(.headline); Text("\(m.size) · \(installed ? "Installed" : "Optional download")").font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        if setup.current == m.id { ProgressView().controlSize(.small); Button("Cancel") { setup.cancel() } }
                        else if !installed { Button("Download…") { setup.install(m) }.disabled(setup.current != nil) }
                    }.padding(12).background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                if !setup.status.isEmpty { Text(setup.status).font(.caption).lineLimit(3).textSelection(.enabled) }
                Divider()
                Text("Mac preferences").font(.headline)
                HStack { Label("Open at login", systemImage: "person.crop.circle"); Spacer(); Button(prefs.login + "…", action: login) }
                HStack { Label("Wired GPU budget", systemImage: "memorychip"); Spacer(); Button(prefs.wiredLabel + "…", action: memory) }
                Text("Start a model from the menu bar when you’re ready. Closing this window keeps downloads running while the app is open.").font(.callout).foregroundStyle(.secondary)
            }.padding(24).frame(width: 510, alignment: .leading)
        }
    }
}
