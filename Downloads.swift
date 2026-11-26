import SwiftUI
import CryptoKit


@MainActor struct DownloadActivity: View {
    @ObservedObject private var downloads = Downloads.shared
    var includeExternal = false
    var body: some View {
        if let error = downloads.storageError { Text(error).foregroundStyle(.red).font(.caption) }
        if downloads.items.count > 2 {
            ScrollView { VStack(spacing: 10) { nativeRows } }.frame(height: 140)
        } else { nativeRows }
        if includeExternal {
            ForEach(StarterModel.defaults) { model in
                if !downloads.items.contains(where: { $0.source.matches(.starter(model.id)) }) { ExternalActivity(model: model) }
            }
        }
    }
    private var nativeRows: some View {
        ForEach(downloads.items) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Self.row(item.source.name, item.progress, state: item.state == .paused ? "Paused" : item.state == .failed ? "Interrupted" : "Downloading") {
                        switch item.state {
                        case .running: Button("Pause") { downloads.pause(item.id) }
                        case .pausing: Text("Pausing…")
                        case .paused, .failed:
                            Button(item.state == .failed ? "Retry" : "Resume") { downloads.resume(item.id) }
                            Button { downloads.dismiss(item.id) } label: { Image(systemName: "xmark") }.help("Dismiss download; keep partial files")
                        }
                    }
                    if let error = item.error { Text(error).font(.caption).foregroundStyle(.red).lineLimit(3).help(error) }
                }
        }
    }
    static func row<Actions: View>(_ title: String, _ p: Hub.Transfer?, state: String, @ViewBuilder actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(title, systemImage: "arrow.down.circle").font(.caption.bold()).lineLimit(1)
                Spacer()
                if let p { Text("\(Int(p.fraction * 100))%").font(.caption.monospacedDigit()) }
                actions().controlSize(.small)
            }
            if let p {
                ProgressView(value: p.fraction)
                Text("\(state) · \(p.amount) · \(p.file)").lineLimit(1).truncationMode(.tail).help(p.file)
            } else { Text(state) }
        }.font(.caption2).foregroundStyle(.secondary)
    }
    // CLI downloads aren't owned by the app: show allocated bytes, not claimed network progress.
    nonisolated static func cache(_ model: StarterModel) -> (directory: URL, files: [URL], progress: Hub.Transfer)? {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Models/" + model.folder)
        var files: [URL] = []
        var complete: Int64 = 0, partial: Int64 = 0
        let keys: Set<URLResourceKey> = [.fileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey]
        for a in model.artifacts {
            let file = dir.appendingPathComponent(a.file)
            if (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(a.bytes) { complete += a.bytes; continue }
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

@MainActor private struct ExternalActivity: View {
    let model: StarterModel
    private final class Monitor: ObservableObject {
        @Published var progress: Hub.Transfer?
        @Published var state: ExternalTransfer.State?
        @Published var busy = false
        @Published var error: String?
    }
    @StateObject private var monitor = Monitor()
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let progress = monitor.progress {
                DownloadActivity.row(model.name, progress, state: monitor.state == .paused ? "External · paused" : monitor.state == .running ? "External download" : "Partial cache") {
                    if let state = monitor.state {
                        Button(state == .paused ? "Resume" : "Pause") {
                            monitor.busy = true
                            Task {
                                let message = await Task.detached { [model] () -> String? in
                                    guard let c = DownloadActivity.cache(model) else { return "Download is no longer present." }
                                    do { try ExternalTransfer.setPaused(state != .paused, modelDirectory: c.directory, partialFiles: c.files); return nil }
                                    catch { return error.localizedDescription }
                                }.value
                                monitor.error = message; await refresh(); monitor.busy = false
                            }
                        }.disabled(monitor.busy)
                    }
                }
            }
            if let error = monitor.error { Text(error).font(.caption).foregroundStyle(.red) }
        }.task(id: model.id) {
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }
    private func refresh() async {
        let sample = await Task.detached { [model] in
            DownloadActivity.cache(model).map { ($0.progress, ExternalTransfer.state(modelDirectory: $0.directory, partialFiles: $0.files)) }
        }.value
        guard !Task.isCancelled else { return }
        monitor.progress = sample?.0; monitor.state = sample?.1
    }
}
