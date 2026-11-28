import AppKit
import SwiftUI

private func catalogSize(_ bytes: Int64) -> String {
    bytes < 0 ? "Unknown size" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

@MainActor
final class CatalogModel: ObservableObject {
    @Published var query = ""
    @Published var filter = "" {
        didSet { updateVisibleFiles() }
    }
    @Published var confirming = false
    @Published var inspectedDownload: UUID?
    @Published private(set) var submitted = ""
    @Published private(set) var repos: [String] = []
    @Published private(set) var repo: String?
    @Published private(set) var revision: HubRevision? {
        didSet { updateVisibleFiles() }
    }
    private(set) var visibleFiles: [HubFile] = []
    @Published private(set) var searching = false
    @Published private(set) var loading = false
    @Published private(set) var searchError: String?
    @Published private(set) var fileError: String?
    @Published private(set) var chosen: Set<String> = []
    @Published private var totalBytes: Int64 = 0
    @Published private var unknownSizes = 0
    @Published private(set) var destination: URL?
    private var searchTask: Task<Void, Never>?
    private var fileTask: Task<Void, Never>?
    private let onInstall: () -> Void

    init(onInstall: @escaping () -> Void) { self.onInstall = onInstall }

    func search() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        searchTask?.cancel()
        select(nil)
        submitted = term
        searchError = nil
        repos = []
        // Direct lookup must also work for repositories absent from ranked search results.
        if term.components(separatedBy: "/").count == 2 && !term.contains(where: \.isWhitespace) {
            searching = false
            repos = [term]
            select(term)
            return
        }
        searching = true
        searchTask = Task {
            do {
                let matches = try await Hub.search(term)
                guard !Task.isCancelled else { return }
                repos = matches
            } catch {
                guard !Task.isCancelled else { return }
                searchError = error.localizedDescription
            }
            searching = false
        }
    }

    func select(_ id: String?) {
        fileTask?.cancel()
        repo = id
        revision = nil
        fileError = nil
        destination = nil
        confirming = false
        inspectedDownload = nil
        filter = ""
        clearSelection()
        loading = id != nil
        guard let id else { return }
        fileTask = Task {
            do {
                let result = try await Hub.files(id)
                guard !Task.isCancelled else { return }
                revision = result
            } catch {
                guard !Task.isCancelled else { return }
                fileError = error.localizedDescription
            }
            loading = false
        }
    }

    private func updateVisibleFiles() {
        let files = revision?.files ?? []
        visibleFiles = filter.isEmpty ? files : files.filter { $0.path.localizedCaseInsensitiveContains(filter) }
    }

    func set(_ file: HubFile, selected: Bool) {
        if selected {
            guard chosen.insert(file.path).inserted else { return }
        } else {
            guard chosen.remove(file.path) != nil else { return }
        }
        if file.bytes < 0 { unknownSizes += selected ? 1 : -1 }
        else { totalBytes += selected ? file.bytes : -file.bytes }
    }

    func clearSelection() {
        chosen.removeAll()
        totalBytes = 0
        unknownSizes = 0
    }

    func selectAll() {
        guard let files = revision?.files else { return }
        var paths = Set<String>(minimumCapacity: files.count)
        var bytes: Int64 = 0, unknown = 0
        for file in files {
            paths.insert(file.path)
            if file.bytes < 0 { unknown += 1 } else { bytes += file.bytes }
        }
        chosen = paths
        totalBytes = bytes
        unknownSizes = unknown
    }

    var summary: String {
        let count = chosen.count
        let size = unknownSizes == 0 ? catalogSize(totalBytes) : totalBytes == 0 ? "Size unknown" : "At least \(catalogSize(totalBytes))"
        return "\(count) \(count == 1 ? "file" : "files") · \(size)"
    }

    func install() {
        guard let revision, !chosen.isEmpty else { return }
        confirming = false
        let paths = revision.files.compactMap { chosen.contains($0.path) ? $0.path : nil }
        destination = nil
        Downloads.shared.start(.catalog(revision, paths)) { [weak self] url in
            if self?.revision?.sha == revision.sha && self?.revision?.repo == revision.repo { self?.destination = url }
            self?.onInstall()
        }
        clearSelection()
    }
}

@MainActor
struct CatalogBrowser: View {
    @ObservedObject var model: CatalogModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.confirming, let revision = model.revision { confirmation(revision) }
            else if let repo = model.repo { repository(repo) }
            else { search }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var search: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Model name or owner/repository", text: $model.query)
                    .textFieldStyle(.plain).onSubmit { model.search() }
                    .accessibilityLabel("Search Hugging Face models or enter a repository ID")
                if !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                }
                Button("Search") { model.search() }
                    .disabled(model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .padding()
            Divider()
            if model.searching { loading("Searching Hugging Face…") }
            else if let error = model.searchError {
                notice("Search unavailable", error) { model.search() }
            } else if !model.repos.isEmpty {
                Text(verbatim: ("Repositories · " + String(model.repos.count)).uppercased())
                    .font(.caption.weight(.semibold)).tracking(1).foregroundStyle(.secondary)
                    .padding(.horizontal).padding(.top, 10)
                CatalogResults(repos: model.repos) { model.select($0) }
            } else if model.submitted.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 12) {
                            Image(systemName: "shippingbox").font(.system(size: 22, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 48, height: 48)
                                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: "Browse Hugging Face".uppercased())
                                    .font(.caption.weight(.semibold)).tracking(1).foregroundStyle(.secondary)
                                Text("Find a model").font(.title2.weight(.semibold))
                                Text("Search by name, or open an exact repository ID to choose files to install.")
                                    .font(.callout).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        HStack(spacing: 8) {
                            ForEach(["GGUF", "MLX", "Qwen", "Gemma"], id: \.self) { term in
                                Button { model.query = term; model.search() } label: {
                                    Label(term, systemImage: term == "GGUF" ? "doc.zipper"
                                          : term == "MLX" ? "cpu"
                                          : term == "Qwen" ? "sparkles" : "drop").font(.callout)
                                }
                                .accessibilityLabel("Search for \(term)")
                                .buttonStyle(.bordered)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding()
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "shippingbox").font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color.secondary)
                        .frame(width: 36, height: 36)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .accessibilityHidden(true)
                    Text("No matching repositories").font(.headline)
                    Text("Try a shorter name or enter the exact repository ID.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading).padding()
            }
        }
    }

    private func repository(_ repo: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                CatalogRepoHeader(repo: model.revision?.repo ?? repo, sha: model.revision?.sha,
                                  destination: model.destination, inspected: $model.inspectedDownload)
            }.padding(.horizontal).padding(.vertical, 10)
            Divider()
            if model.loading { loading("Loading repository files…") }
            else if let error = model.fileError {
                notice("Couldn’t open repository", error) { model.select(repo) }
            } else if let revision = model.revision {
                if revision.files.isEmpty {
                    notice("No files", "This revision doesn’t contain downloadable files.")
                } else { filePicker(revision) }
            }
        }
    }

    private func filePicker(_ revision: HubRevision) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                TextField("Filter \(revision.files.count) files", text: $model.filter)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("Filter files")
                Button("Select All") { model.selectAll() }
                    .help("Select the entire repository, including files hidden by the filter")
                    .accessibilityHint("Includes files hidden by the filter")
                    .disabled(model.chosen.count == revision.files.count)
                Button("Clear") { model.clearSelection() }.disabled(model.chosen.isEmpty)
            }.padding(.horizontal).padding(.vertical, 8)
            Divider()
            if model.visibleFiles.isEmpty {
                notice("No matching files", "Change the filter. Your selections are kept.")
            } else {
                List(model.visibleFiles, id: \.path) { file in
                    CatalogFileRow(file: file, model: model)
                }.listStyle(.inset)
            }
            Divider()
            HStack {
                Text(model.chosen.isEmpty ? "Select files to install" : model.summary).font(.callout)
                Spacer()
                Button("Review Install…") { model.confirming = true }
                    .buttonStyle(.borderedProminent).disabled(model.chosen.isEmpty)
            }.padding(.horizontal).padding(.vertical, 10)
        }
    }

    private func confirmation(_ revision: HubRevision) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Install selected files?").font(.headline)
                    Text(revision.repo).fontWeight(.medium)
                    Text(model.summary)
                    Text("Related shards may add to the download size. Files are downloaded, not run.")
                        .foregroundStyle(.secondary)
                    Text("Save to").font(.caption.bold())
                    Text("~/Models/Hub/\(revision.repo)/\(revision.sha)/")
                        .font(.caption.monospaced()).textSelection(.enabled)
                }.frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            Divider()
            HStack {
                Button("Cancel") { model.confirming = false }
                Spacer()
                Button("Install") { model.install() }.buttonStyle(.borderedProminent)
            }.padding()
        }
    }

    private func loading(_ text: String) -> some View {
        HStack { ProgressView().controlSize(.small); Text(text).foregroundStyle(.secondary) }
            .padding().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func notice(_ title: String, _ message: String, retry: (() -> Void)? = nil) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                if let retry { Button("Try Again", action: retry) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding()
        }
    }
}

private extension Downloads.Item {
    func belongs(to repo: String, sha: String? = nil) -> Bool {
        guard case .catalog(let revision, _) = source else { return false }
        return revision.repo.caseInsensitiveCompare(repo) == .orderedSame && (sha == nil || revision.sha == sha)
    }

    var catalogStatus: String {
        switch state {
        case .running:
            if let progress { return "\(Int(progress.fraction * 100))%" }
            return "Downloading"
        case .pausing: return "Pausing…"
        case .paused: return "Paused"
        case .failed: return "Interrupted"
        }
    }
}

private final class RowHover: ObservableObject {
    @Published var over = false
}

@MainActor private struct CatalogResultRow: View {
    let id: String
    let open: (String) -> Void
    @ObservedObject private var downloads = Downloads.shared
    @StateObject private var hover = RowHover()
    init(id: String, open: @escaping (String) -> Void) {
        self.id = id
        self.open = open
    }
    var body: some View {
        Button { open(id) } label: {
            HStack(spacing: 10) {
                Image(systemName: "shippingbox").font(.body.weight(.medium)).foregroundStyle(Color.secondary)
                    .frame(width: 30, height: 30)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)
                Text(id).lineLimit(2).truncationMode(.middle)
                Spacer()
                if let job = downloads.items.first(where: { $0.belongs(to: id) }) {
                    Label(job.catalogStatus, systemImage: "arrow.down.circle").font(.caption)
                }
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }.padding(.vertical, 4).contentShape(Rectangle())
                .background(hover.over ? Color.accentColor.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }.buttonStyle(.plain).help(id).accessibilityHint("Browse repository files")
            .onHover { over in withAnimation(.easeOut(duration: 0.12)) { hover.over = over } }
    }
}

@MainActor private struct CatalogFileRow: View {
    let file: HubFile
    let model: CatalogModel
    @StateObject private var hover = RowHover()
    var body: some View {
        Toggle(isOn: Binding(get: { model.chosen.contains(file.path) },
                             set: { model.set(file, selected: $0) })) {
            HStack {
                Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path)
                Spacer()
                Text(catalogSize(file.bytes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
            .background(hover.over ? Color.accentColor.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }.toggleStyle(.checkbox)
            .onHover { over in withAnimation(.easeOut(duration: 0.12)) { hover.over = over } }
    }
}

@MainActor private struct CatalogResults: View {
    let repos: [String]
    let open: (String) -> Void
    @ObservedObject private var downloads = Downloads.shared

    init(repos: [String], open: @escaping (String) -> Void) {
        self.repos = repos
        self.open = open
    }

    var body: some View {
        List(repos, id: \.self) { id in CatalogResultRow(id: id, open: open) }.listStyle(.inset)
    }
}

@MainActor private struct CatalogRepoHeader: View {
    let repo: String
    let sha: String?
    let destination: URL?
    @Binding var inspected: UUID?
    private final class CopyLabel: ObservableObject {
        @Published var copied = false
    }
    @StateObject private var copyLabel = CopyLabel()
    @ObservedObject private var downloads = Downloads.shared

    init(repo: String, sha: String?, destination: URL?, inspected: Binding<UUID?>) {
        self.repo = repo
        self.sha = sha
        self.destination = destination
        _inspected = inspected
    }

    var body: some View {
        let jobs = downloads.items.filter { $0.belongs(to: repo, sha: sha) }
        VStack(alignment: .leading, spacing: 4) {
            if !jobs.isEmpty {
                let index = jobs.firstIndex { $0.id == inspected } ?? 0
                DownloadActivity.nativeRow(jobs[index], title: repo)
                if jobs.count > 1 {
                    Button("Download \(index + 1) of \(jobs.count) · Next") {
                        inspected = jobs[(index + 1) % jobs.count].id
                    }.controlSize(.small)
                }
            } else {
                Text(repo).font(.headline).lineLimit(2).truncationMode(.middle).help(repo)
            }
            if let sha {
                Text("Revision \(sha.prefix(12))").font(.caption.monospaced()).foregroundStyle(.secondary).help(sha)
            }
            if let destination {
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Circle().fill(Color.green).frame(width: 6, height: 6).accessibilityHidden(true)
                        Text("Installed").font(.caption.weight(.semibold))
                    }.padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.quaternary.opacity(0.6), in: Capsule())
                        .foregroundStyle(Color.green)
                    Text(destination.path).lineLimit(1).truncationMode(.middle).help(destination.path)
                    Spacer(minLength: 0)
                    Button(copyLabel.copied ? "Copied" : "Copy Path") {
                        guard !copyLabel.copied else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(destination.path, forType: .string)
                        copyLabel.copied = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.5))
                            copyLabel.copied = false
                        }
                    }.accessibilityLabel(copyLabel.copied ? "Copied installation path" : "Copy installation path")
                }.font(.caption)
            }
            if let error = downloads.storageError {
                Text(error).font(.caption).foregroundStyle(.red).lineLimit(2).help(error)
            }
        }
    }
}
