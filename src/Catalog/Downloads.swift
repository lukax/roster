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

extension Downloads {
    // A multi-file install has one pair of controls. Prefer the serving entry,
    // even when another selected variant is earlier in the library.
    func libraryRows(for models: [PanelModel]) -> (matched: [String: [Item]], pending: [Item]) {
        var matched = [String: [Item]](), pending = [Item]()
        for item in items {
            let ids = entryIDs(for: item)
            if let model = models.first(where: { $0.endpointVerified && ids.contains($0.id) })
                ?? models.first(where: { ids.contains($0.id) }) {
                matched[model.id, default: []].append(item)
            } else {
                pending.append(item)
            }
        }
        return (matched, pending)
    }
}

extension Downloads.Source {
    var starter: StarterModel? {
        guard case .starter(let id) = self else { return nil }
        return StarterModel.defaults.first { $0.id == id }
    }

    func belongs(to repo: String) -> Bool {
        (catalogSelection?.0.repo ?? starter?.repo)?.caseInsensitiveCompare(repo) == .orderedSame
    }

    // Progress is deliberately discarded on restore. Name the reviewed selection,
    // not whichever shard or companion happens to be transferring right now.
    var selectedFile: String {
        catalogSelection?.1.first ?? starter?.artifacts.first?.file ?? name
    }

    @MainActor var selectionLabel: String {
        let path = selectedFile
        let count = catalogSelection?.1.count ?? starter?.artifacts.count ?? 0
        let prefix: String
        if case .splash(_, _, let vision) = self {
            prefix = vision == true ? "Splash + vision · " : "Splash · "
        } else {
            prefix = ""
        }
        let file = path == "config.json" ? "MLX · config.json" : CatalogModel.quantLabel(path) ?? (path as NSString).lastPathComponent
        return prefix + file + (count > 1 ? " + \(count - 1) more" : "")
    }

    var revisionLabel: String? {
        (catalogSelection?.0.sha ?? starter?.revision).map { String($0.prefix(12)) }
    }
}

@MainActor enum DownloadActivity {
    static func cards(_ items: [Downloads.Item]) -> some View {
        ForEach(items) { job in
            nativeRow(job).padding(.vertical, 8).settingsGroup()
        }
    }

    static func externalStarters(installed: [PanelModel], recommended: @escaping (StarterModel) -> Bool = { _ in false },
                                 restart: ((StarterModel) -> Void)? = nil) -> some View {
        VStack(spacing: 8) {
            ForEach(StarterModel.defaults) { starter in
                if !recommended(starter) && !installed.contains(where: { $0.id == starter.id && !$0.needsSetup }) {
                    ModelInstallRow(starter, restart: restart, standalone: true) { EmptyView() }
                }
            }
        }
    }

    static func nativeRow(_ item: Downloads.Item, nested: Bool = false) -> some View {
        let downloads = Downloads.shared
        let preparing = item.state == .running && item.progress == nil
        let selection = item.source.selectionLabel
        let identity = "\(item.source.name), \(selection)" + (item.source.revisionLabel.map { ", revision \($0)" } ?? "")
        return VStack(alignment: .leading, spacing: 5) {
            if !nested {
                Text(verbatim: item.source.name).font(.callout.weight(.semibold)).lineLimit(2)
                    .truncationMode(.middle).fixedSize(horizontal: false, vertical: true).help(item.source.name)
            }
            row(selection, item.progress, state: preparing ? "Preparing download…" : item.state.displayName,
                symbol: item.state.symbol, indeterminate: item.state == .running) {
                switch item.state {
                case .running:
                    Button("Pause") { downloads.pause(item.id) }
                        .accessibilityLabel("Pause download for \(identity)")
                        .help("Pause this download and keep its partial files")
                case .pausing:
                    EmptyView()
                case .paused, .failed:
                    let action = item.state == .failed ? "Retry" : "Resume"
                    Button(action) { downloads.resume(item.id) }
                        .accessibilityLabel("\(action) download for \(identity)")
                        .help("\(action) this download using the saved files")
                    Button { downloads.dismiss(item.id) } label: { Image(systemName: "xmark") }
                        .help("Dismiss download; keep partial files")
                        .accessibilityLabel("Dismiss download for \(identity)").accessibilityHint("Keeps partial files on disk")
                }
            }
            .help(item.source.selectedFile)
            if let error = item.error { issue(error).help(error) }
        }.accessibilityElement(children: .contain)
    }
    static func row<Actions: View>(_ title: String, _ p: Hub.Transfer?, state: String, symbol: String,
                                   indeterminate: Bool = false, @ViewBuilder actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: title).font(.callout.weight(.medium)).lineLimit(2).truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                actions().controlSize(.small).fixedSize()
            }
            FlowLayout(spacing: 6, lineSpacing: 3) {
                HStack(spacing: 5) {
                    if indeterminate && (p?.total ?? 0) <= 0 {
                        ProgressView().controlSize(.mini).accessibilityHidden(true)
                    } else {
                        Image(systemName: symbol).accessibilityHidden(true)
                    }
                    Text(state).fontWeight(.medium)
                }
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
                    MeterBar(fraction: p.fraction, height: 4).accessibilityHidden(true)
                }
                if p.file != title {
                    Text(verbatim: p.file).font(.caption).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary).help(p.file)
                }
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
    let restart: ((StarterModel) -> Void)?
    let standalone: Bool
    init(_ model: StarterModel, restart: ((StarterModel) -> Void)?, standalone: Bool = false, @ViewBuilder idle: @escaping () -> Idle) {
        self.model = model; self.restart = restart; self.standalone = standalone; self.idle = idle
    }
    private final class Monitor: ObservableObject {
        @Published var progress: Hub.Transfer?
        @Published var state: ExternalTransfer.State?
        @Published var busy = false
        @Published var error: String?
    }
    @StateObject private var monitor = Monitor()
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !downloads.items.contains(where: { $0.source.matches(.starter(model.id)) }),
               let progress = monitor.progress, monitor.state != nil || restart != nil {
                if standalone {
                    externalRow(progress).padding(.vertical, 8).settingsGroup()
                } else {
                    externalRow(progress).padding(.vertical, 8)
                }
            } else { idle() }
        }.task(id: model.id) {
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }

    private func externalRow(_ progress: Hub.Transfer) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            DownloadActivity.row(model.name, progress,
                                 state: monitor.state == .paused ? "External · paused" : monitor.state == .running ? "External download" : "Partial cache",
                                 symbol: monitor.state == .paused ? "pause.circle" : "externaldrive") {
                if let state = monitor.state {
                    let action = state == .paused ? "Resume" : "Pause"
                    Button(monitor.busy ? (state == .paused ? "Resuming…" : "Pausing…") : action) {
                        monitor.busy = true
                        Task { await setExternalPaused(state != .paused) }
                    }.disabled(monitor.busy)
                        .accessibilityLabel("\(action) external download for \(model.name)")
                        .help("\(action) the verified Hugging Face download for \(model.name)")
                } else if let restart {
                    Button("Set up…") { restart(model) }
                        .help("Review a new download for \(model.name)")
                }
            }
            if let error = monitor.error { DownloadActivity.issue(error) }
        }
    }

    private func setExternalPaused(_ paused: Bool) async {
        let message = await Task.detached { [model] () -> String? in
            guard let c = DownloadActivity.cache(model) else { return "Download is no longer present." }
            do { try ExternalTransfer.setPaused(paused, modelDirectory: c.directory, partialFiles: c.files); return nil }
            catch { return error.localizedDescription }
        }.value
        if message == nil {
            ModelActivity.shared.record(paused ? "External download paused." : "External download resumed.", model: model.name)
        } else {
            ModelActivity.shared.record(paused ? "Could not pause external download." : "Could not resume external download.",
                                        model: model.name, error: true)
        }
        monitor.error = message
        await refresh()
        monitor.busy = false
    }
    private func refresh() async {
        // The user can restore a backup while this view is open.
        if let job = downloads.items.first(where: { $0.source.matches(.starter(model.id)) }) {
            if job.state == .paused || job.state == .failed {
                let installed = await Task.detached { [model] in model.installed(in: Hub.models) }.value
                if installed && !Task.isCancelled { downloads.dismiss(job.id) }
            }
            monitor.progress = nil
            return
        }
        let sample = await Task.detached { [model] in
            DownloadActivity.cache(model).map { ($0.progress, ExternalTransfer.state(modelDirectory: $0.directory, partialFiles: $0.files)) }
        }.value
        guard !Task.isCancelled else { return }
        monitor.progress = sample?.0; monitor.state = sample?.1
    }
}
