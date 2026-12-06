import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class CatalogModel: ObservableObject {
    @Published var query = ""
    @Published var showingLocalImport = false
    @Published var localPath = "~/Models" {
        didSet { if oldValue != localPath { localEntries = []; localMessage = nil; detectedFolder = nil } }
    }
    @Published private(set) var localEntries: [URL] = []
    @Published private(set) var localMessage: String?
    @Published private(set) var localBusy = false
    @Published private(set) var directory: URL?
    @Published private(set) var children: [URL] = []
    @Published private(set) var modelFolders: [URL] = []
    @Published private(set) var scanningFolders = false
    @Published private(set) var folderIssue: String?
    @Published private(set) var folderScanSummary: String?
    @Published private(set) var detectedFolder: URL?
    private var lastScan: ContinuousClock.Instant?
    private enum FolderAction: Sendable {
        case add(URL), remove(URL), rescan(manual: Bool)
    }

    func refreshModelFolders(force: Bool = false) {
        if !force, let lastScan,
           (modelFolders.isEmpty && folderIssue == nil) || lastScan.duration(to: .now) < .seconds(60) { return }
        updateModelFolders(.rescan(manual: force))
    }

    func addModelFolder(_ folder: URL) {
        guard !scanningFolders else { return }
        closeChooser()
        detectedFolder = nil
        localEntries = []
        localMessage = nil
        updateModelFolders(.add(folder))
    }

    func removeModelFolder(_ folder: URL) {
        updateModelFolders(.remove(folder))
    }

    private func updateModelFolders(_ action: FolderAction) {
        guard !scanningFolders else { return }
        scanningFolders = true
        Task {
            // Keep the native picker's URL grant alive for both registration and discovery.
            let selected: URL?
            if case .add(let folder) = action, folder.startAccessingSecurityScopedResource() { selected = folder }
            else { selected = nil }
            defer { selected?.stopAccessingSecurityScopedResource() }
            let hadFolders = !modelFolders.isEmpty
            defer {
                lastScan = .now
                scanningFolders = false
                if hadFolders || !modelFolders.isEmpty { onInstall() }
            }
            var failure = "Model folder scan failed."
            var manual = true
            do {
                switch action {
                case .add(let folder):
                    failure = "Could not add model folder."
                    try await Task.detached(priority: .utility) { try ModelFolderIndex.add(folder) }.value
                    ModelActivity.shared.record("Added model folder.")
                case .remove(let folder):
                    failure = "Could not remove model folder."
                    try await Task.detached(priority: .utility) { try ModelFolderIndex.remove(folder) }.value
                    ModelActivity.shared.record("Removed model folder.")
                case .rescan(let requested):
                    manual = requested
                }
                failure = "Model folder scan failed."
                let folders = try await Task.detached(priority: .utility) { try ModelFolderIndex.folders() }.value
                modelFolders = folders
                let result: (models: Int, changed: Bool)
                if folders.isEmpty { result = (0, false) }
                else { result = try await Task.detached(priority: .utility) { try ModelFolderIndex.scan() }.value }
                folderScanSummary = folders.isEmpty ? nil : "\(result.models) \(result.models == 1 ? "model" : "models") indexed across \(folders.count) \(folders.count == 1 ? "folder" : "folders")."
                if manual || result.changed || folderIssue != nil || (lastScan == nil && !folders.isEmpty) {
                    ModelActivity.shared.record("Model folder scan: \(folders.count) folder(s), \(result.models) model(s) indexed.")
                }
                folderIssue = nil
            } catch {
                let detail = error.localizedDescription
                let code = error as NSError
                let denied = (code.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(code.code)) ||
                    (code.domain == NSCocoaErrorDomain && code.code == NSFileReadNoPermissionError)
                let message = denied ? "\(detail) Choose the model folder again to grant read access. If access is still blocked, check System Settings → Privacy & Security → Files & Folders." : detail
                if manual || folderIssue != message { ModelActivity.shared.record(failure, error: true) }
                folderIssue = message
            }
        }
    }

    func choose(in url: URL) {
        guard !localBusy else { return }
        directory = url
        children = []
        localMessage = nil
        localBusy = true
        Task {
            defer { localBusy = false }
            do {
                children = try await Task.detached(priority: .userInitiated) {
                    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
                    return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
                        .compactMap { child -> URL? in
                            guard let info = try? child.resourceValues(forKeys: keys), info.isSymbolicLink != true else { return nil }
                            if info.isDirectory == true { return URL(fileURLWithPath: child.path, isDirectory: true) }
                            return info.isRegularFile == true && child.pathExtension.lowercased() == "gguf" ? child : nil
                        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                }.value
            } catch {
                localMessage = error.localizedDescription
                ModelActivity.shared.record("Could not browse the selected folder.", error: true)
            }
        }
    }

    func closeChooser() { directory = nil; children = [] }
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

    let requestScanFolder: () -> Void
    init(onInstall: @escaping () -> Void, requestScanFolder: @escaping () -> Void) {
        self.onInstall = onInstall
        self.requestScanFolder = requestScanFolder
    }

    func scanLocal() {
        guard !localBusy else { return }
        closeChooser()
        let path = (localPath as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else {
            ModelActivity.shared.record("Local model detection requires an absolute path.", error: true)
            localMessage = "Enter a path starting with / or ~/."; return
        }
        localEntries = []
        localBusy = true
        localMessage = "Checking for GGUF models…"
        Task {
            defer { localBusy = false }
            do {
                let (entries, folder) = try await Task.detached(priority: .userInitiated) {
                    let url = URL(fileURLWithPath: path)
                    return (try Hub.localModels(at: url), try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true ? url : nil)
                }.value
                localEntries = entries
                detectedFolder = folder
                localMessage = entries.isEmpty ? "No complete GGUF models found here." : "Detected \(entries.count) model(s)."
                ModelActivity.shared.record("Local model detection found \(entries.count) model(s).")
            } catch {
                localMessage = error.localizedDescription
                ModelActivity.shared.record("Local model detection failed.", error: true)
            }
        }
    }

    func addLocal(_ entry: URL) {
        guard !localBusy, localEntries.contains(entry) else { return }
        localBusy = true
        localMessage = "Copying \(entry.lastPathComponent) to the library…"
        ModelActivity.shared.record("Local model import started.")
        Task {
            defer { localBusy = false }
            do {
                try await Task.detached(priority: .userInitiated) { try Hub.importLocal(entry) }.value
                localEntries.removeAll { $0 == entry }
                localMessage = "\(entry.lastPathComponent) is in your model library."
                ModelActivity.shared.record("Imported local model into the library.")
                onInstall()
            } catch {
                localMessage = error.localizedDescription
                ModelActivity.shared.record("Local model import failed.", error: true)
            }
        }
    }

    private var pendingSearch: Task<Void, Never>?

    func updateQuery(_ text: String) {
        query = text
        cancelPendingSearch()
        searchTask?.cancel()
        searching = false
        searchError = nil
        submitted = ""
        repos = []
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        pendingSearch = Task {
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            search(openExactMatch: false)
        }
    }

    func cancelPendingSearch() { pendingSearch?.cancel(); pendingSearch = nil }

    @discardableResult
    func openDropped(_ url: URL) -> Bool {
        guard let repo = Hub.repositoryID(from: url) else { return false }
        openRepository(repo)
        return true
    }

    func openRepository(_ repo: String) {
        cancelPendingSearch()
        searchTask?.cancel()
        showingLocalImport = false
        query = repo
        submitted = repo
        repos = [repo]
        searching = false
        searchError = nil
        select(repo)
    }

    func search(openExactMatch: Bool = true) {
        cancelPendingSearch()
        if let repo = Hub.repositoryID(from: query) { query = repo }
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
            if openExactMatch { select(term) }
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
                ModelActivity.shared.record("Catalog search failed.", error: true)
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
                ModelActivity.shared.record("Could not load catalog repository files.", error: true)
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
        let size = unknownSizes == 0 ? SizeText.bytes(totalBytes) : totalBytes == 0 ? "Size unknown" : "At least \(SizeText.bytes(totalBytes))"
        return "\(count) \(count == 1 ? "file" : "files") · \(size)"
    }

    func install() {
        guard let revision, !chosen.isEmpty else { return }
        confirming = false
        let paths = revision.files.compactMap { chosen.contains($0.path) ? $0.path : nil }
        destination = nil
        inspectedDownload = Downloads.shared.start(.catalog(revision, paths)) { [weak self] url in
            if self?.revision?.sha == revision.sha && self?.revision?.repo == revision.repo { self?.destination = url }
            self?.onInstall()
        }
        clearSelection()
    }
}

private final class CatalogDrop: ObservableObject {
    @Published var targeted = false
}

@MainActor
struct CatalogBrowser: View {
    @ObservedObject var model: CatalogModel
    @StateObject private var drop = CatalogDrop()
    @FocusState private var searchingField: Bool

    let recommendations: RecommendedModels
    init(model: CatalogModel, recommendations: RecommendedModels) {
        self.model = model
        self.recommendations = recommendations
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.showingLocalImport { localImport }
            else if model.confirming, let revision = model.revision { confirmation(revision) }
            else if let repo = model.repo { repository(repo) }
            else { search }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onDrop(of: [.url, .plainText], isTargeted: $drop.targeted) { providers in
            guard let provider = providers.first,
                  provider.hasItemConformingToTypeIdentifier(UTType.url.identifier)
                    || provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
            else { return false }
            Task { @MainActor in
                if let url = await provider.droppedWebLink() { _ = model.openDropped(url) }
            }
            return true
        }
        .overlay(alignment: .top) {
            if drop.targeted {
                Label("Drop to open this Hugging Face model", systemImage: "link")
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.regularMaterial, in: Capsule())
                    .overlay { Capsule().strokeBorder(Color.accentColor, lineWidth: 1) }
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            if drop.targeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
    }

    private var localImport: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Roster", systemImage: "folder").font(.headline)
            Text("Add a model folder to use its GGUFs in place. It is scanned at launch and about once a minute. To copy an individual model instead, drop its file or paste a path.")
                .font(.callout).foregroundStyle(.secondary)
            if let directory = model.directory {
                Text(verbatim: directory.path).font(.caption.monospaced()).lineLimit(1).truncationMode(.head)
                HStack {
                    Button("Up") { model.choose(in: directory.deletingLastPathComponent()) }.disabled(directory.path == "/")
                    Button("Add model folder") { model.addModelFolder(directory) }
                        .buttonStyle(.borderedProminent).disabled(model.scanningFolders)
                    Button("Detect files") { model.localPath = directory.path; model.scanLocal() }
                }.disabled(model.localBusy)
                List(model.children, id: \.self) { url in
                    Button {
                        if url.hasDirectoryPath { model.choose(in: url) }
                        else { model.localPath = url.path; model.scanLocal() }
                    } label: {
                        Label(url.lastPathComponent, systemImage: url.hasDirectoryPath ? "folder" : "doc")
                    }.buttonStyle(.plain)
                }
                if let message = model.localMessage { Text(verbatim: message).font(.caption) }
            } else {
            HStack {
                TextField("~/path/to/model or folder", text: $model.localPath)
                    .disabled(model.localBusy).onSubmit { model.scanLocal() }
                Button("Choose…") {
                    let models = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Models", isDirectory: true)
                    model.choose(in: FileManager.default.fileExists(atPath: models.path) ? models : models.deletingLastPathComponent())
                }.disabled(model.localBusy)
                Button("Detect", action: model.scanLocal).disabled(model.localBusy || model.localPath.isEmpty)
            }
            if let message = model.localMessage {
                HStack {
                    if model.localBusy { ProgressView().controlSize(.small) }
                    Text(verbatim: message).font(.callout).textSelection(.enabled)
                }
            }
            if let folder = model.detectedFolder, !model.modelFolders.contains(where: { $0.path == folder.path }) {
                Button("Add this model folder") { model.addModelFolder(folder) }
                    .buttonStyle(.borderedProminent).disabled(model.scanningFolders)
            }
            if !model.modelFolders.isEmpty || model.scanningFolders || model.folderIssue != nil {
                HStack {
                    Text("Model folders").font(.headline)
                    Spacer()
                    Button(model.scanningFolders ? "Scanning…" : "Rescan") { model.refreshModelFolders(force: true) }
                        .disabled(model.scanningFolders)
                }
                if !model.scanningFolders, model.folderIssue == nil, let summary = model.folderScanSummary {
                    Text(verbatim: summary).font(.caption).foregroundStyle(.secondary)
                }
                if let issue = model.folderIssue { Text(verbatim: issue).font(.caption).foregroundStyle(.secondary) }
                if model.folderIssue != nil {
                    Button("Choose folder…", action: model.requestScanFolder).disabled(model.scanningFolders)
                }
            }
            List {
                ForEach(model.modelFolders, id: \.self) { folder in
                    HStack {
                        Text(verbatim: folder.path).lineLimit(1).truncationMode(.middle).help(folder.path)
                        Spacer()
                        Button("Remove") { model.removeModelFolder(folder) }.disabled(model.scanningFolders)
                            .help("Stop scanning this folder. Files are not deleted.")
                    }
                }
                ForEach(model.localEntries, id: \.self) { entry in
                HStack {
                    VStack(alignment: .leading) {
                        Text(verbatim: entry.lastPathComponent)
                        Text(verbatim: entry.deletingLastPathComponent().path).font(.caption).foregroundStyle(.secondary)
                    }.lineLimit(1).truncationMode(.middle).help(entry.path)
                    Spacer()
                    Button("Copy to library", action: { model.addLocal(entry) }).disabled(model.localBusy)
                }
                }
            }.listStyle(.plain)
            }
        }.padding(14).dropDestination(for: URL.self) { urls, _ in
            guard !model.localBusy, urls.count == 1, let url = urls.first else { return false }
            if !url.isFileURL { return model.openDropped(url) }
            model.localPath = url.path
            model.scanLocal()
            return true
        }
    }

    private var search: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                PanelSearchField(text: Binding(get: { model.query }, set: { model.updateQuery($0) }))
                    .focused($searchingField).onSubmit { model.search() }
                    .help("Search by model name or Hugging Face repository ID. Return searches immediately.")
                    .onDisappear { model.cancelPendingSearch() }
                    .onAppear { searchingField = true }
                Button { model.showingLocalImport = true } label: {
                    Image(systemName: "folder.badge.plus")
                }.buttonStyle(.bordered).help("Add from Mac: import a GGUF file or scan a folder")
                    .accessibilityLabel("Add from Mac")
            }.padding(.horizontal, 14).padding(.vertical, 10)
            Button(action: model.requestScanFolder) {
                Label("Scan for local models…", systemImage: "doc.text.magnifyingglass")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(model.scanningFolders)
            .help("Choose a local folder to index its GGUF models in place. No files are copied.")
            .padding(.horizontal, 14).padding(.bottom, 10)
            Divider()
            if model.searching {
                loading("Searching for “\(model.submitted)”…").padding()
            } else if let error = model.searchError {
                ScrollView {
                    message("exclamationmark.triangle", "Search unavailable", error) {
                        Button("Retry Search") { model.query = model.submitted; model.search() }
                    }.padding()
                }
            } else if !model.repos.isEmpty {
                HStack {
                    Text("Repositories").font(.headline)
                    Text("· \(model.submitted)").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text("\(model.repos.count)").monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityLabel("\(model.repos.count) results")
                }.padding(.horizontal, 14).padding(.top, 10)
                List(model.repos, id: \.self) { id in
                    CatalogResultRow(id: id, open: { model.select($0) })
                }.listStyle(.inset)
            } else if model.submitted.isEmpty {
                ScrollView {
                    recommendations.padding()
                }
            } else {
                ScrollView {
                    message("magnifyingglass", "No matching repositories",
                            "No results for “\(model.submitted)”. Try a shorter name or an exact owner/repository ID.") {
                        Button("Edit Search") { searchingField = true }
                    }.padding()
                }
            }
        }
    }

    private func repository(_ repo: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // The header can contain a queue error or several download controls.
            // Let it scroll with the files, leaving Review reachable at any panel height.
            List {
                CatalogRepoHeader(repo: model.revision?.repo ?? repo, sha: model.revision?.sha,
                                  destination: model.destination, inspected: $model.inspectedDownload)
                    .padding(.vertical, 4)
                if model.loading {
                    loading("Loading repository files…")
                } else if let error = model.fileError {
                    message("exclamationmark.triangle", "Couldn’t open repository", error) {
                        Button("Retry Loading Files") { model.select(repo) }
                    }
                } else if let revision = model.revision {
                    if revision.files.isEmpty {
                        message("doc", "No downloadable files",
                                "This revision is empty. Go back to browse another repository.") { EmptyView() }
                    } else {
                        fileControls(revision.files.count)
                        if model.visibleFiles.isEmpty {
                            message("line.3.horizontal.decrease.circle", "No matching files",
                                    "No paths match this filter. Filtering doesn’t change your selection.") {
                                Button("Clear Filter") { model.filter = "" }
                            }
                        } else {
                            ForEach(model.visibleFiles, id: \.path) { file in
                                CatalogFileRow(file: file, selected: model.chosen.contains(file.path)) {
                                    model.set(file, selected: $0)
                                }
                            }
                        }
                    }
                }
            }.listStyle(.inset).buttonStyle(.bordered)
            if let revision = model.revision, !revision.files.isEmpty {
                Divider()
                HStack {
                    Text(model.chosen.isEmpty ? "Choose files to install" : model.summary)
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    Button("Review Install…") { model.confirming = true }
                        .buttonStyle(.borderedProminent).disabled(model.chosen.isEmpty)
                }.padding(.horizontal, 14).padding(.vertical, 9)
            }
        }
    }

    private func fileControls(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Files").font(.headline)
                Spacer(minLength: 2)
                Button("Select All \(count)") { model.selectAll() }
                    .help("Select the entire repository, including files hidden by the filter")
                    .accessibilityHint("Includes files hidden by the filter")
                    .disabled(model.chosen.count == count)
                Button("Deselect All") { model.clearSelection() }.disabled(model.chosen.isEmpty)
            }.controlSize(.small)
            PanelSearchField(text: $model.filter).help("Filter repository files by path")
            if !model.filter.isEmpty {
                Text("Showing \(model.visibleFiles.count) of \(count) files · Select All includes hidden files.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 3)
    }

    private func confirmation(_ revision: HubRevision) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    Text("Review installation").font(.title3.weight(.semibold))
                    Text(revision.repo).font(.headline).textSelection(.enabled)
                    Text("Files download to your Mac. Nothing is run. Related shards may increase the download size.")
                        .font(.callout).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Label("Save to", systemImage: "folder").font(.caption.weight(.semibold))
                        Text(verbatim: "~/Models/Hub/\(revision.repo)/\(revision.sha)/")
                            .font(.caption.monospaced()).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(9).rowSurface()
                    Text("Selected files").font(.headline).padding(.top, 2)
                    ForEach(revision.files.filter { model.chosen.contains($0.path) }, id: \.path) { file in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(verbatim: file.path).font(.callout).textSelection(.enabled)
                            Spacer(minLength: 0)
                            Text(SizeText.bytes(file.bytes)).font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary).fixedSize()
                        }.accessibilityElement(children: .combine)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
            Divider()
            HStack(spacing: 8) {
                Button("Edit Selection") { model.confirming = false }
                Spacer(minLength: 0)
                Text(model.summary).font(.caption).foregroundStyle(.secondary)
                Button("Install") { model.install() }.buttonStyle(.borderedProminent)
            }.padding(.horizontal, 14).padding(.vertical, 9)
        }
    }

    private func loading(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func message<Actions: View>(_ symbol: String, _ title: String, _ detail: String,
                                        @ViewBuilder actions: () -> Actions) -> some View {
        HStack(alignment: .top, spacing: 10) {
            IconTile(symbol: symbol).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                actions()
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private extension Downloads.Item {
    func belongs(to repo: String, sha: String? = nil) -> Bool {
        guard case .catalog(let revision, _) = source else { return false }
        return revision.repo.caseInsensitiveCompare(repo) == .orderedSame && (sha == nil || revision.sha == sha)
    }

    var catalogStatus: String {
        if state == .running, let progress, progress.total > 0 { return "\(Int(progress.fraction * 100))%" }
        return state.displayName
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
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if let slash = id.firstIndex(of: "/") {
                        Text(id[id.index(after: slash)...]).fontWeight(.medium).lineLimit(2)
                        Text(id[..<slash]).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        Text(id).fontWeight(.medium).lineLimit(2)
                    }
                }.truncationMode(.middle)
                Spacer(minLength: 4)
                if let job = downloads.items.first(where: { $0.belongs(to: id) }) {
                    Label(job.catalogStatus, systemImage: job.state.symbol).font(.caption)
                        .padding(.horizontal, 7).padding(.vertical, 2).pillSurface()
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }.padding(.horizontal, 4).padding(.vertical, 3).contentShape(Rectangle())
                .background(hover.over ? Color.accentColor.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain).help(id).accessibilityHint("Browse repository files")
            .onHover { hover.over = $0 }
    }
}

@MainActor private struct CatalogFileRow: View {
    let file: HubFile
    let selected: Bool
    let setSelected: (Bool) -> Void
    var body: some View {
        Toggle(isOn: Binding(get: { selected }, set: { setSelected($0) })) {
            HStack(spacing: 6) {
                Text(verbatim: file.path).lineLimit(2).truncationMode(.middle)
                Spacer(minLength: 0)
                Text(SizeText.bytes(file.bytes)).font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary).fixedSize()
            }.padding(.vertical, 2).contentShape(Rectangle())
        }.toggleStyle(.checkbox).help(file.path)
            .accessibilityLabel("\(file.path), \(SizeText.bytes(file.bytes))")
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
                    Button("Next Download (\(index + 1) of \(jobs.count))") {
                        inspected = jobs[(index + 1) % jobs.count].id
                    }.controlSize(.small).accessibilityHint("Shows the next download for this revision")
                }
            } else {
                Text(repo).font(.headline).lineLimit(2).truncationMode(.middle).help(repo)
            }
            if let sha {
                Text("Revision \(sha.prefix(12))").font(.caption.monospaced()).foregroundStyle(.secondary).help(sha)
            }
            if let destination {
                HStack(spacing: 8) {
                    Label("Files saved", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 7).padding(.vertical, 2).pillSurface()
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
                DownloadActivity.issue(error)
            }
        }
    }
}
