import SwiftUI
import CryptoKit

extension Downloads.State {
    var displayName: String {
        switch self {
        case .running: return "Downloading"
        case .pausing: return "Pausing…"
        case .paused: return "Paused"
        case .failed: return "Interrupted"
        }
    }

    var symbol: String {
        switch self {
        case .running: return "arrow.down.circle"
        case .pausing, .paused: return "pause.circle"
        case .failed: return "exclamationmark.circle"
        }
    }
}

@MainActor enum DownloadActivity {
    static func nativeRow(_ item: Downloads.Item, title: String? = nil) -> some View {
        let downloads = Downloads.shared
        let preparing = item.state == .running && item.progress == nil
        return VStack(alignment: .leading, spacing: 5) {
            row(title ?? item.source.name, item.progress, state: preparing ? "Preparing download…" : item.state.displayName,
                symbol: item.state.symbol, indeterminate: item.state == .running) {
                switch item.state {
                case .running:
                    Button("Pause") { downloads.pause(item.id) }
                        .help("Pause this download and keep its partial files")
                case .pausing:
                    EmptyView()
                case .paused, .failed:
                    Button(item.state == .failed ? "Retry" : "Resume") { downloads.resume(item.id) }
                    Button { downloads.dismiss(item.id) } label: { Image(systemName: "xmark") }
                        .help("Dismiss download; keep partial files")
                        .accessibilityLabel("Dismiss download").accessibilityHint("Keeps partial files on disk")
                }
            }
            if let error = item.error { issue(error).help(error) }
        }
    }
    static func row<Actions: View>(_ title: String, _ p: Hub.Transfer?, state: String, symbol: String,
                                   indeterminate: Bool = false, @ViewBuilder actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(title)
                Spacer(minLength: 2)
                actions().controlSize(.small)
            }
            HStack(spacing: 5) {
                if indeterminate && (p?.total ?? 0) <= 0 {
                    ProgressView().controlSize(.mini).accessibilityHidden(true)
                } else {
                    Image(systemName: symbol).accessibilityHidden(true)
                }
                Text(state).fontWeight(.medium)
                Spacer(minLength: 0)
                if let p {
                    if p.total > 0 {
                        Text("\(p.amount) · \(Int(p.fraction * 100))%").monospacedDigit()
                    } else {
                        Text("\(SizeText.bytes(p.received)) received").monospacedDigit()
                    }
                }
            }.font(.caption).foregroundStyle(.secondary).accessibilityElement(children: .combine)
            if let p {
                if p.total > 0 {
                    ProgressView(value: p.fraction).progressViewStyle(.linear).accessibilityHidden(true)
                }
                Text(verbatim: p.file).font(.caption).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary).help(p.file)
            }
        }
    }

    static func issue(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            Text(message).font(.caption).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }.accessibilityElement(children: .combine)
    }
    // CLI downloads aren't owned by the app: show allocated bytes, not claimed network progress.
    nonisolated static func cache(_ model: StarterModel) -> (directory: URL, files: [URL], progress: Hub.Transfer)? {
        let dir = Hub.models.appendingPathComponent(model.folder)
        var files: [URL] = []
        var complete: Int64 = 0, partial: Int64 = 0
        let keys: Set<URLResourceKey> = [.fileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey]
        for a in model.artifacts {
            let file = dir.appendingPathComponent(a.file)
            if GGUFMagic.fileBytes(file, expectedBytes: a.bytes, parts: model.artifacts.count, allowLinkedDirectories: true) != nil { complete += a.bytes; continue }
            // huggingface_hub._local_folder hashes the metadata basename, not the remote path.
            let hash = Insecure.SHA1.hash(data: Data((file.lastPathComponent + ".metadata").utf8))
            let prefix = Data(hash).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_") + "."
            let folder = dir.appendingPathComponent(".cache/huggingface/download/" + a.file).deletingLastPathComponent()
            var largest = 0
            for cached in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? [] where cached.lastPathComponent.hasPrefix(prefix) && cached.pathExtension == "incomplete" {
                files.append(cached)
                if let s = try? cached.resourceValues(forKeys: keys), s.isRegularFile == true { largest = max(largest, min(s.fileAllocatedSize ?? 0, s.fileSize ?? 0)) }
            }
            partial += min(Int64(largest), a.bytes)
        }
        guard !files.isEmpty else { return nil }
        return (dir, files, Hub.Transfer(file: "estimated on disk", received: min(complete + partial, model.bytes), total: model.bytes))
    }
}

@MainActor struct ModelInstallRow<Idle: View>: View {
    let model: StarterModel
    @ObservedObject private var downloads = Downloads.shared
    let idle: () -> Idle
    let restart: () -> Void
    init(_ model: StarterModel, restart: @escaping () -> Void, @ViewBuilder idle: @escaping () -> Idle) {
        self.model = model; self.restart = restart; self.idle = idle
    }
    private final class Monitor: ObservableObject {
        @Published var progress: Hub.Transfer?
        @Published var state: ExternalTransfer.State?
        @Published var busy = false
        @Published var error: String?
    }
    @StateObject private var monitor = Monitor()
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let item = downloads.items.first(where: { $0.source.matches(.starter(model.id)) }) {
                DownloadActivity.nativeRow(item)
            } else if let progress = monitor.progress {
                DownloadActivity.row(model.name, progress,
                                     state: monitor.state == .paused ? "External · paused" : monitor.state == .running ? "External download" : "Partial cache",
                                     symbol: monitor.state == .paused ? "pause.circle" : "externaldrive") {
                    if let state = monitor.state {
                        Button(monitor.busy ? (state == .paused ? "Resuming…" : "Pausing…") : (state == .paused ? "Resume" : "Pause")) {
                            monitor.busy = true
                            Task {
                                let message = await Task.detached { [model] () -> String? in
                                    guard let c = DownloadActivity.cache(model) else { return "Download is no longer present." }
                                    do { try ExternalTransfer.setPaused(state != .paused, modelDirectory: c.directory, partialFiles: c.files); return nil }
                                    catch { return error.localizedDescription }
                                }.value
                                if message == nil {
                                    ModelActivity.shared.record(state == .paused ? "External download resumed." : "External download paused.", model: model.name)
                                } else {
                                    ModelActivity.shared.record(state == .paused ? "Could not resume external download." : "Could not pause external download.",
                                                                model: model.name, error: true)
                                }
                                monitor.error = message; await refresh(); monitor.busy = false
                            }
                        }.disabled(monitor.busy)
                    } else { Button("Set up…", action: restart) }
                }
            } else { idle() }
            if let error = monitor.error { DownloadActivity.issue(error) }
        }.task(id: model.id) {
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }
    private func refresh() async {
        // The user can restore a backup while this view is open.
        if let job = downloads.items.first(where: { ($0.state == .paused || $0.state == .failed) && $0.source.matches(.starter(model.id)) }),
           model.installed(in: Hub.models) { downloads.dismiss(job.id) }
        let sample = await Task.detached { [model] in
            DownloadActivity.cache(model).map { ($0.progress, ExternalTransfer.state(modelDirectory: $0.directory, partialFiles: $0.files)) }
        }.value
        guard !Task.isCancelled else { return }
        monitor.progress = sample?.0; monitor.state = sample?.1
    }
}
