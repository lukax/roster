import AppKit
import SwiftUI

@MainActor
final class CatalogWindow: NSWindowController {
    init(onInstall: @escaping () -> Void) {
        let browser = CatalogBrowser(model: CatalogModel(onInstall: onInstall))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 630),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Model Catalog"
        window.contentMinSize = NSSize(width: 710, height: 480)
        window.contentViewController = NSHostingController(rootView: browser)
        window.setContentSize(NSSize(width: 940, height: 630))
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("LocalModels.Catalog")
        if !window.setFrameUsingName("LocalModels.Catalog") { window.center() }
        super.init(window: window)
    }

    required init?(coder: NSCoder) { return nil }

    func show() {
        NSApp.activate()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

private func catalogSize(_ bytes: Int64) -> String {
    bytes < 0 ? "Unknown size" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

@MainActor
private final class CatalogModel: ObservableObject {
    @Published var query = ""
    @Published var filter = ""
    @Published var confirming = false
    @Published private(set) var submitted = ""
    @Published private(set) var repos: [String] = []
    @Published private(set) var repo: String?
    @Published private(set) var revision: HubRevision?
    @Published private(set) var searching = false
    @Published private(set) var loading = false
    @Published private(set) var searchError: String?
    @Published private(set) var fileError: String?
    @Published private(set) var chosen: Set<String> = []
    @Published private var totalBytes: Int64 = 0
    @Published private var unknownSizes = 0
    @Published private(set) var installing = false
    @Published private(set) var status = ""
    @Published private(set) var installError: String?
    @Published private(set) var destination: URL?
    private var searchTask: Task<Void, Never>?
    private var fileTask: Task<Void, Never>?
    private var installID: UUID?
    private let onInstall: () -> Void

    init(onInstall: @escaping () -> Void) { self.onInstall = onInstall }

    func search() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, !installing else { return }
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
                if let first = matches.first { select(first) }
            } catch {
                guard !Task.isCancelled else { return }
                searchError = error.localizedDescription
            }
            searching = false
        }
    }

    func select(_ id: String?) {
        guard !installing else { return }
        fileTask?.cancel()
        repo = id
        revision = nil
        fileError = nil
        installError = nil
        destination = nil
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
        guard let revision, !chosen.isEmpty, !installing else { return }
        let paths = revision.files.compactMap { chosen.contains($0.path) ? $0.path : nil }
        let id = UUID()
        installID = id
        installing = true
        installError = nil
        destination = nil
        status = "Preparing download…"
        Task { [self] in
            do {
                destination = try await Hub.install(revision, paths: paths) { [weak self] message in
                    Task { @MainActor [weak self] in
                        guard let self, self.installID == id else { return }
                        self.status = message
                    }
                }
                onInstall()
            } catch { installError = error.localizedDescription }
            installID = nil
            installing = false
        }
    }
}

@MainActor
private struct CatalogBrowser: View {
    @ObservedObject var model: CatalogModel
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search Hugging Face models or enter owner/repository", text: $model.query)
                    .textFieldStyle(.plain).focused($searchFocused).onSubmit { model.search() }
                    .accessibilityLabel("Search Hugging Face models or open a repository ID")
                Button("Search") { model.search() }
                    .disabled(model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding().disabled(model.installing)
            Divider()
            HSplitView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("REPOSITORIES").font(.caption.bold()).foregroundStyle(.secondary).padding()
                    if model.searching { loading("Searching Hugging Face…") }
                    else if let error = model.searchError {
                        notice("wifi.exclamationmark", "Search unavailable", error) { model.search() }
                    } else if !model.repos.isEmpty {
                        List(model.repos, id: \.self, selection: Binding(get: { model.repo }, set: { id in
                            if let id, id != model.repo { model.select(id) }
                        })) { id in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(id.components(separatedBy: "/").last ?? id).fontWeight(.medium)
                                Text(id).font(.caption).foregroundStyle(.secondary)
                            }.lineLimit(1).truncationMode(.middle).padding(.vertical, 3).help(id).tag(id)
                        }.listStyle(.sidebar)
                    } else if model.submitted.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Try a search").font(.headline)
                            ForEach(["GGUF", "MLX", "Qwen", "Gemma"], id: \.self) { term in
                                Button { model.query = term; model.search() } label: {
                                    Label(term, systemImage: "magnifyingglass")
                                }.buttonStyle(.link)
                            }
                        }.padding(.horizontal)
                    } else { notice("magnifyingglass", "No matches", "Try a shorter name or paste the exact repository ID.") }
                    Spacer(minLength: 0)
                }.frame(minWidth: 200, idealWidth: 250, maxWidth: 370, maxHeight: .infinity, alignment: .topLeading)
                    .background(Color(nsColor: .controlBackgroundColor)).disabled(model.installing)
                detail.frame(minWidth: 410, maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer.padding(.horizontal, 16).padding(.vertical, 12)
        }
        .onAppear { searchFocused = true }
        .onChange(of: model.repo) { model.filter = "" }
        .alert("Install selected files?", isPresented: $model.confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Install") { model.install() }
        } message: {
            if let r = model.revision {
                Text("\(r.repo)\n\(model.summary) selected. Related shards may add to this size.\n\nSave to ~/Models/Hub/\(r.repo)/\(r.sha)/. Files are downloaded, not run.")
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if model.loading { loading("Loading repository files…") }
        else if let error = model.fileError {
            notice("exclamationmark.triangle", "Couldn’t open repository", error) { model.select(model.repo) }
        } else if let revision = model.revision {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(revision.repo).font(.title2.bold()).lineLimit(2).textSelection(.enabled)
                    Label("Revision \(revision.sha.prefix(12))", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        .font(.caption.monospaced()).foregroundStyle(.secondary).help(revision.sha)
                }.padding()
                if revision.files.isEmpty { notice("doc", "No files", "This revision doesn’t contain downloadable files.") }
                else {
                    HStack {
                        TextField("Filter \(revision.files.count) files", text: $model.filter).textFieldStyle(.roundedBorder)
                        Button("Select All") { model.selectAll() }.help("Select the entire repository, including files hidden by the filter")
                            .disabled(model.chosen.count == revision.files.count)
                        Button("Clear") { model.clearSelection() }.disabled(model.chosen.isEmpty)
                    }.padding(.horizontal).padding(.bottom, 10)
                    Divider()
                    let files = model.filter.isEmpty ? revision.files : revision.files.filter { $0.path.localizedCaseInsensitiveContains(model.filter) }
                    if files.isEmpty { notice("line.3.horizontal.decrease.circle", "No matching files", "Change the file filter. Your selections are kept.") }
                    else {
                        List(files, id: \.path) { file in
                            Toggle(isOn: Binding(get: { model.chosen.contains(file.path) }, set: { model.set(file, selected: $0) })) {
                                HStack {
                                    Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path)
                                    Spacer()
                                    Text(catalogSize(file.bytes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }.toggleStyle(.checkbox).padding(.vertical, 2)
                        }.listStyle(.inset)
                    }
                }
                Spacer(minLength: 0)
            }.disabled(model.installing)
        } else { notice("square.and.arrow.down", "Browse Hugging Face", "Search by model name or paste an owner/repository ID. Choose individual files or install a whole revision.") }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = model.installError {
                Label("Installation failed: \(error)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).font(.callout).textSelection(.enabled)
            }
            if let url = model.destination {
                HStack {
                    Label("Installed on this Mac", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }.buttonStyle(.link)
                }.font(.callout)
            }
            HStack(spacing: 10) {
                if model.installing {
                    ProgressView().controlSize(.small)
                    Text(model.status).lineLimit(2).truncationMode(.middle).help(model.status)
                } else if model.chosen.isEmpty { Text("Select files to install").foregroundStyle(.secondary) }
                else { Text(model.summary).fontWeight(.medium) }
                Spacer()
                Button(model.installing ? "Installing…" : "Install…") { model.confirming = true }
                    .buttonStyle(.borderedProminent).disabled(model.installing || model.chosen.isEmpty)
            }
        }
    }

    private func loading(_ text: String) -> some View {
        VStack(spacing: 10) { ProgressView().controlSize(.small); Text(text).foregroundStyle(.secondary) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func notice(_ icon: String, _ title: String, _ message: String, retry: (() -> Void)? = nil) -> some View {
        VStack(spacing: 9) {
            Image(systemName: icon).font(.title).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            if let retry { Button("Try Again", action: retry) }
        }.multilineTextAlignment(.center).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
