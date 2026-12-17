import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum ModelWorkload: String, CaseIterable {
    case automatic, chat, coding

    // An automatic download suggestion still targets an ordinary 8K chat.
    // A local, already usable model doesn't need a download to clear that bar.
    var tokens: Int { self == .coding ? 65_536 : 8192 }
    var contextLabel: String { ContextPreference.formatTokens(tokens) }
    var label: String { self == .automatic ? "Automatic" : "\(self == .chat ? "Chat" : "Coding") · \(contextLabel)" }
}

/// A pre-download estimate for one runnable family, not a plan for a particular context.
struct CatalogFit {
    let need: Double?
    let remaining: Double?
    let workload: ModelWorkload

    init(bytes: Int64, budget: Double?, workload: ModelWorkload) {
        self.workload = workload
        need = bytes > 0 ? ModelFootprint.baseGiB(weightBytes: Double(bytes)) : nil
        if let need, let budget { remaining = budget - need }
        else { remaining = nil }
    }

    func caption(showHeadroom: Bool = false) -> String {
        let context = "\(workload.contextLabel) fit unverified"
        guard let need else { return "Base estimate unavailable · \(context)" }
        let estimate = "Base estimate: needs about \(SizeText.gib(need))"
        guard let remaining else { return "\(estimate) · budget unknown · \(context)" }
        if !showHeadroom {
            return "\(estimate) · \(remaining >= 0 ? "within base budget" : "over budget") · \(context)"
        }
        let amount = abs(remaining)
        let headroom = amount > 0 && amount < 0.1 ? "<\(SizeText.gib(0.1))" : SizeText.gib(amount)
        let budget = "\(headroom) \(remaining >= 0 ? "left in budget" : "over budget")"
        return "\(estimate) · \(budget) · \(context)"
    }
}

enum CatalogPick: String, CaseIterable {
    case largest = "Largest in base budget"
    case smaller = "More memory headroom"
    case fast4Bit = "4-bit alternative"

    var reason: String {
        switch self {
        case .largest: return "Largest model whose base estimate fits this budget."
        case .smaller: return "Next smaller download of the same model; speed on this Mac is unmeasured."
        case .fast4Bit: return "A 4-bit alternative in the base budget. Speed and workload fit have not been verified on this Mac."
        }
    }
}

@MainActor
final class CatalogModel: ObservableObject {
    @Published var query = ""
    @Published var workload: ModelWorkload = .automatic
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

    func removeModelFolder(_ folder: URL, completion: ((String?) -> Void)? = nil) {
        updateModelFolders(.remove(folder), completion: completion)
    }

    private func updateModelFolders(_ action: FolderAction, completion: ((String?) -> Void)? = nil) {
        guard !scanningFolders else { completion?("A folder scan is in progress. Wait for it to finish and retry."); return }
        scanningFolders = true
        Task {
            // Keep the native picker's URL grant alive for both registration and discovery.
            let selected: URL?
            if case .add(let folder) = action, folder.startAccessingSecurityScopedResource() { selected = folder }
            else { selected = nil }
            defer { selected?.stopAccessingSecurityScopedResource() }
            let hadFolders = !modelFolders.isEmpty
            var issue: String?
            defer {
                lastScan = .now
                scanningFolders = false
                if hadFolders || !modelFolders.isEmpty { onInstall() }
                completion?(issue)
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
                issue = message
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
    /// The reviewed build this listing offers, once this Mac is known to support it.
    @Published private(set) var splashVariant: SplashPackage.Variant?
    @Published var includeSplash = true
    var offersSplash: Bool { splashVariant.map { chosen.contains($0.path) } == true }
    var installingSplash: Bool { offersSplash && includeSplash }
    /// The pinned download that replaces this listed file when Splash is included.
    func splashBytes(_ file: HubFile) -> Int64? {
        guard installingSplash, let splashVariant, file.path == splashVariant.path else { return nil }
        return Hub.splashTargetBytes(splashVariant)
    }
    func reviewRevisions(_ revision: HubRevision) -> [String] {
        guard installingSplash, let pinned = splashVariant?.revision else { return [revision.sha] }
        if chosen.count == 1 || revision.sha == pinned { return [pinned] }
        return [pinned, revision.sha]
    }
    private let splashSupport: @Sendable (SplashPackage.Variant) -> Bool
    @Published var inspectedDownload: UUID?
    @Published private(set) var submitted = ""
    @Published private(set) var repos: [String] = []
    @Published private(set) var repo: String?
    @Published private(set) var revision: HubRevision? {
        didSet {
            modelFiles = revision.map(Hub.modelFiles) ?? []
            qualityCaptions = revision.map { CatalogQuality.captions(for: $0, files: modelFiles) } ?? [:]
            cachedBestFit = nil
            updateVisibleFiles()
        }
    }
    private(set) var modelFiles: [HubFile] = []
    private(set) var qualityCaptions: [String: String] = [:]
    private(set) var visibleFiles: [HubFile] = []
    private var cachedBestFit: (budget: Double, paths: [CatalogPick: String])?
    @Published private(set) var searching = false
    @Published private(set) var loading = false
    enum SearchIssue { case unsupportedLink, request(String) }
    @Published private(set) var searchError: SearchIssue?
    @Published private(set) var fileError: String?
    @Published private(set) var chosen: Set<String> = []
    @Published private var totalBytes: Int64 = 0
    @Published private(set) var destination: URL?
    private var searchTask: Task<Void, Never>?
    private var fileTask: Task<Void, Never>?
    private let onInstall: () -> Void
    private let searchRepositories: (String) async throws -> [String]
    private let loadRevision: (String) async throws -> HubRevision

    let requestScanFolder: () -> Void
    init(searchRepositories: @escaping (String) async throws -> [String] = Hub.search,
         loadRevision: @escaping (String) async throws -> HubRevision = Hub.files,
         splashSupport: @escaping @Sendable (SplashPackage.Variant) -> Bool = { Hub.supportsSplashInstall($0) },
         onInstall: @escaping () -> Void, requestScanFolder: @escaping () -> Void) {
        self.searchRepositories = searchRepositories
        self.loadRevision = loadRevision
        self.splashSupport = splashSupport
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
            guard !Task.isCancelled else { return }
            pendingSearch = nil
            search(openExactMatch: false)
        }
    }

    private func cancelPendingSearch() { pendingSearch?.cancel(); pendingSearch = nil }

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

    func findGGUFs(for repo: String) {
        guard let name = repo.split(separator: "/").last else { return }
        query = name.lowercased().hasSuffix("-gguf") ? String(name) : "\(name)-GGUF"
        search()
    }

    static func isMLXRepo(_ id: String) -> Bool {
        let lower = id.lowercased()
        if lower.hasPrefix("mlx-community/") { return true }
        return lower.contains("-mlx") || lower.contains("_mlx") || lower.contains("/mlx-")
    }

    static func prioritizeMLX(_ repos: [String], query: String, mlxAvailable: Bool) -> [String] {
        guard mlxAvailable, !query.localizedCaseInsensitiveContains("gguf"), !query.contains("/") else { return repos }
        let mlx = repos.filter { isMLXRepo($0) }
        guard !mlx.isEmpty else { return repos }
        let rest = repos.filter { !isMLXRepo($0) }
        return mlx + rest
    }

    func search(openExactMatch: Bool = true) {
        cancelPendingSearch()
        let direct = Hub.repositoryID(from: query, allowBareID: true)
        if openExactMatch, let direct { openRepository(direct); return }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        searchTask?.cancel()
        // Live results belong to the search list behind any repository selected in the meantime.
        if openExactMatch { select(nil) }
        submitted = direct ?? term
        searchError = nil
        repos = []
        // Direct lookup must also work for repositories absent from ranked search results.
        if let direct {
            searching = false
            repos = [direct]
            return
        }
        if Hub.looksLikeLink(term) {
            searching = false
            searchError = .unsupportedLink
            return
        }
        searching = true
        searchTask = Task {
            guard !Task.isCancelled else { return }
            do {
                let matches = try await searchRepositories(term)
                guard !Task.isCancelled else { return }
                repos = Self.prioritizeMLX(matches, query: term, mlxAvailable: StarterSetup.hasMLXWorker)
            } catch {
                guard !Task.isCancelled else { return }
                searchError = .request(error.localizedDescription)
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
        splashVariant = nil
        includeSplash = true
        inspectedDownload = nil
        filter = ""
        clearSelection()
        loading = id != nil
        guard let id else { return }
        fileTask = Task {
            guard !Task.isCancelled else { return }
            do {
                let result = try await loadRevision(id)
                if let variant = Hub.splashVariant(result) {
                    let probe = splashSupport
                    let supported = await Task.detached(priority: .utility) { probe(variant) }.value
                    guard !Task.isCancelled else { return }
                    splashVariant = supported ? variant : nil
                }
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
        visibleFiles = filter.isEmpty ? modelFiles : modelFiles.filter { $0.path.localizedCaseInsensitiveContains(filter) }
    }

    func rankedVisibleFiles(budget: Double?) -> [HubFile] {
        let picks = recommendations(budget: budget)
        var ordered = visibleFiles
        var position = 0
        for pick in CatalogPick.allCases {
            guard let path = picks[pick], let index = ordered.firstIndex(where: { $0.path == path }), index >= position else { continue }
            if position != index { ordered.insert(ordered.remove(at: index), at: position) }
            position += 1
        }
        return ordered
    }

    func badges(for path: String, budget: Double?) -> [CatalogPick] {
        let picks = recommendations(budget: budget)
        return CatalogPick.allCases.filter { picks[$0] == path }
    }

    // Only compare recognizable quant suffixes on the same model path. A repo can
    // contain unrelated weights; a cheaper file alone doesn't make it an alternative.
    private static let quantName = #/(?i)(.+?)[.-]((?:(?:AD|UD)-)?(?:I?Q[1-8][A-Z0-9_]*|BF16|F16|F32))(?:-\d+-of-\d+)?\.gguf/#

    private static func quantFamily(_ path: String) -> String? {
        guard let m = path.wholeMatch(of: quantName) else { return nil }
        // Split sets often live under a directory named for the quant itself.
        var components = m.1.split(separator: "/")
        if components.count > 1, components[components.count - 2].lowercased() == m.2.lowercased() {
            components.remove(at: components.count - 2)
        }
        return components.joined(separator: "/")
    }

    private static let fast4BitOrder = ["ud-iq4_xs", "ud-q4_k_m", "q4_k_m", "ad-q4_k_m", "ud-q4_k_xl", "iq4_xs", "ad-iq4_xs", "iq4_nl", "q4_k_s", "q4_0"]

    private static func fast4BitPriority(_ path: String) -> Int? {
        guard let m = path.wholeMatch(of: quantName) else { return nil }
        return fast4BitOrder.firstIndex(of: m.2.lowercased())
    }

    private func recommendations(budget: Double?) -> [CatalogPick: String] {
        guard let budget else { return [:] }
        if let cachedBestFit, cachedBestFit.budget == budget { return cachedBestFit.paths }
        let candidates = modelFiles.lazy.filter { !Hub.isDraftSidecar($0.path) }
        func preferred(_ file: HubFile, over other: HubFile?) -> Bool {
            guard let other else { return true }
            return file.bytes > other.bytes || (file.bytes == other.bytes && file.path < other.path)
        }
        var best: HubFile?, smaller: HubFile?, fast: HubFile?
        for file in candidates where preferred(file, over: best) {
            if let remaining = CatalogFit(bytes: file.bytes, budget: budget, workload: workload).remaining, remaining >= 0 { best = file }
        }
        if let best, let family = Self.quantFamily(best.path) {
            for file in candidates where file.bytes > 0 && file.bytes < best.bytes && preferred(file, over: smaller) {
                if Self.quantFamily(file.path) == family { smaller = file }
            }
            var bestPriority = Int.max
            for file in candidates where file.bytes > 0 && file.path != best.path && file.path != smaller?.path {
                guard Self.quantFamily(file.path) == family,
                      let p = Self.fast4BitPriority(file.path),
                      let remaining = CatalogFit(bytes: file.bytes, budget: budget, workload: workload).remaining, remaining >= 0 else { continue }
                if p < bestPriority || (p == bestPriority && (fast == nil || file.bytes < fast!.bytes || (file.bytes == fast!.bytes && file.path < fast!.path))) {
                    bestPriority = p
                    fast = file
                }
            }
        }
        var paths = [CatalogPick: String]()
        paths[.largest] = best?.path
        paths[.smaller] = smaller?.path
        paths[.fast4Bit] = fast?.path
        cachedBestFit = (budget, paths)
        return paths
    }

    func set(_ file: HubFile, selected: Bool) {
        guard let file = modelFiles.first(where: { $0.path == file.path }) else { return }
        if selected {
            guard chosen.insert(file.path).inserted else { return }
        } else {
            guard chosen.remove(file.path) != nil else { return }
        }
        totalBytes += selected ? file.bytes : -file.bytes
    }

    func clearSelection() {
        chosen.removeAll()
        totalBytes = 0
    }

    func selectAll() {
        var paths = Set<String>(minimumCapacity: modelFiles.count)
        var bytes: Int64 = 0
        for file in modelFiles {
            paths.insert(file.path)
            bytes += file.bytes
        }
        chosen = paths
        totalBytes = bytes
    }

    var summary: String {
        let count = chosen.count
        let bytes: Int64
        if confirming, let file = modelFiles.first(where: { splashBytes($0) != nil }), let pinned = splashBytes(file) {
            bytes = totalBytes - file.bytes + pinned + Hub.splashExtraBytes
        } else { bytes = totalBytes }
        return "\(count) \(count == 1 ? "file" : "files") · \(SizeText.bytes(bytes))"
    }

    func install() {
        guard let revision, !chosen.isEmpty else { return }
        confirming = false
        let paths = modelFiles.compactMap { chosen.contains($0.path) ? $0.path : nil }
        destination = nil
        let source: Downloads.Source = installingSplash ? .splash(revision, paths) : .catalog(revision, paths)
        inspectedDownload = Downloads.shared.start(source) { [weak self] url in
            if self?.revision?.sha == revision.sha && self?.revision?.repo == revision.repo { self?.destination = url }
            self?.onInstall()
        }
        clearSelection()
    }
}

private final class CatalogInteraction: ObservableObject {
    @Published var targeted = false
    @Published var searchFocusRequest = 0
    @Published var optionsExpanded = false
}

// A field editor receives actual paste commands (keyboard and contextual menu).
// Ordinary edits, including IME input and undo, stay on AppKit's normal path.
private final class CatalogSearchEditor: NSTextView {
    var openRepository: ((String) -> Void)?

    private func openLink(on board: NSPasteboard) -> Bool {
        guard let openRepository, let items = board.pasteboardItems, items.count == 1,
              let item = items.first, !item.types.contains(.fileURL) else { return false }
        // A link's destination is authoritative; don't follow a different repository in its label.
        let hasURL = item.types.contains(.URL)
        guard let text = item.string(forType: hasURL ? .URL : .string),
              let repo = Hub.repositoryID(from: text, allowBareID: !hasURL) else { return false }
        openRepository(repo)
        return true
    }

    override func paste(_ sender: Any?) {
        if !openLink(on: .general) { super.paste(sender) }
    }

    override func pasteAsPlainText(_ sender: Any?) {
        if !openLink(on: .general) { super.pasteAsPlainText(sender) }
    }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if openLink(on: pboard) { return true }
        return super.readSelection(from: pboard, type: type)
    }
}

private final class CatalogSearchCell: NSTextFieldCell {
    let editor = CatalogSearchEditor()
    override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
}

struct RepositorySearchInput: NSViewRepresentable {
    @Binding var text: String
    let openRepository: (String) -> Void
    var submit: (() -> Void)? = nil
    let focusRequest: Int

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var input: RepositorySearchInput
        var focusRequest = 0
        init(_ input: RepositorySearchInput) { self.input = input }

        func controlTextDidChange(_ note: Notification) {
            if let field = note.object as? NSTextField { input.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)), !textView.hasMarkedText() else { return false }
            if let submit = input.submit { submit(); return true }
            guard let repo = Hub.repositoryID(from: textView.string, allowBareID: true) else { return false }
            input.openRepository(repo)
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        let cell = CatalogSearchCell(textCell: "")
        cell.editor.isFieldEditor = true
        cell.editor.isRichText = false
        cell.editor.allowsUndo = true
        field.cell = cell
        field.isEditable = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        cell.isScrollable = true
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.placeholderString = "Search models or paste a link"
        field.setAccessibilityLabel("Search")
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.input = self
        (field.cell as? CatalogSearchCell)?.editor.openRepository = openRepository
        if field.stringValue != text { field.stringValue = text }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            Task { @MainActor [weak field] in
                if let field { field.window?.makeFirstResponder(field) }
            }
        }
    }
}

@MainActor
struct CatalogBrowser: View {
    @ObservedObject var model: CatalogModel
    @StateObject private var interaction = CatalogInteraction()

    private let budget: () -> Double?
    let recommendations: RecommendedModels
    init(model: CatalogModel, budget: @escaping () -> Double?, recommendations: RecommendedModels) {
        self.model = model
        self.budget = budget
        self.recommendations = recommendations
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.showingLocalImport { localImport }
            else if model.confirming, let revision = model.revision { confirmation(revision) }
            else if let repo = model.repo { repository(repo) }
            else { search }
        }.panelColumn().frame(maxHeight: .infinity, alignment: .top)
        .onDrop(of: [.url, .plainText], isTargeted: $interaction.targeted) { providers in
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
            if interaction.targeted {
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
            if interaction.targeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
    }

    private var workloadPicker: some View {
        Picker("Plan for", selection: $model.workload) {
            ForEach(ModelWorkload.allCases, id: \.self) { workload in
                Text(workload.label).tag(workload)
            }
        }.pickerStyle(.segmented).labelsHidden().controlSize(.small)
            .help("Automatic reuses a local model, including short-window models. Chat and Coding require the selected window per chat. None of these options change settings or download files.")
    }

    private var optionsButton: some View {
        Button { interaction.optionsExpanded.toggle() } label: {
            HStack(spacing: 4) {
                Label("Filters", systemImage: "line.3.horizontal.decrease")
                if model.workload != .automatic { Text(verbatim: model.workload.label) }
                if model.repo != nil, !model.filter.isEmpty {
                    Text(verbatim: "· \(model.filter)").lineLimit(1).truncationMode(.middle)
                }
                Image(systemName: interaction.optionsExpanded ? "chevron.up" : "chevron.down")
                    .imageScale(.small).accessibilityHidden(true)
            }
        }.controlSize(.small)
            .accessibilityValue(interaction.optionsExpanded ? "Expanded" : "Collapsed")
    }

    private var localImport: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                IconTile(symbol: "folder.badge.plus", color: .accentColor, size: 36, corner: 9)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Add from Mac").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Text("Add a model folder to use its GGUFs in place. It is scanned at launch and about once a minute. To copy an individual model instead, drop its file or paste a path.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let directory = model.directory {
                Text(verbatim: directory.path).font(.caption.monospaced()).lineLimit(1).truncationMode(.head)
                HStack {
                    Button("Up") { model.choose(in: directory.deletingLastPathComponent()) }.disabled(directory.path == "/")
                    Button("Add model folder") { model.addModelFolder(directory) }
                        .buttonStyle(.borderedProminent).disabled(model.scanningFolders)
                    Button("Detect files") { model.localPath = directory.path; model.scanLocal() }
                }.disabled(model.localBusy)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(model.children, id: \.self) { url in
                            Button {
                                if url.hasDirectoryPath { model.choose(in: url) }
                                else { model.localPath = url.path; model.scanLocal() }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: url.hasDirectoryPath ? "folder" : "doc")
                                        .foregroundStyle(url.hasDirectoryPath ? Color.accentColor : Color.secondary)
                                        .accessibilityHidden(true)
                                    Text(verbatim: url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    if url.hasDirectoryPath {
                                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                                    }
                                }.padding(.horizontal, 10).padding(.vertical, 7).frame(maxWidth: .infinity, alignment: .leading)
                                    .rowSurface().hoverSurface(cornerRadius: 10).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
                if let message = model.localMessage { Text(verbatim: message).font(.caption) }
            } else {
            HStack {
                TextField("~/path/to/model or folder", text: $model.localPath)
                    .textFieldStyle(.roundedBorder)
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
            Button(action: model.requestScanFolder) {
                Label("Scan folder…", systemImage: "doc.text.magnifyingglass")
            }.disabled(model.scanningFolders)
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
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(model.modelFolders, id: \.self) { folder in
                        HStack(spacing: 8) {
                            Image(systemName: "folder").foregroundStyle(.secondary).accessibilityHidden(true)
                            Text(verbatim: folder.path).font(.callout).lineLimit(1).truncationMode(.middle).help(folder.path)
                            Spacer()
                            Button("Remove") { model.removeModelFolder(folder) }.controlSize(.small).disabled(model.scanningFolders)
                                .help("Stop scanning this folder. Files are not deleted.")
                        }.padding(.horizontal, 10).padding(.vertical, 8).rowSurface()
                    }
                    ForEach(model.localEntries, id: \.self) { entry in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: entry.lastPathComponent).font(.callout.weight(.medium))
                                Text(verbatim: entry.deletingLastPathComponent().path).font(.caption).foregroundStyle(.secondary)
                            }.lineLimit(1).truncationMode(.middle).help(entry.path)
                            Spacer()
                            Button("Copy to library", action: { model.addLocal(entry) }).controlSize(.small).disabled(model.localBusy)
                        }.padding(.horizontal, 10).padding(.vertical, 8).rowSurface()
                    }
                }
            }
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
            let query = Binding(get: { model.query }, set: { model.updateQuery($0) })
            PanelSearchField(text: query) {
                RepositorySearchInput(text: query, openRepository: model.openRepository,
                                      submit: { model.search() }, focusRequest: interaction.searchFocusRequest)
            }
            .help("Search by name, or paste a Hugging Face model link or owner/repository ID to open it.")
            .onAppear { interaction.searchFocusRequest += 1 }
            .background {
                Button("") { interaction.searchFocusRequest += 1 }
                    .keyboardShortcut("k", modifiers: .command)
                    .hidden()
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .panelColumn()
            HStack(spacing: 8) {
                optionsButton
                Spacer(minLength: 4)
                Button { model.showingLocalImport = true } label: {
                    Label("Add from Mac…", systemImage: "folder.badge.plus")
                }.help("Import a GGUF file or manage your model folders.")
            }.buttonStyle(.bordered).controlSize(.small)
                .padding(.horizontal, 14).padding(.bottom, 10)
                .panelColumn()
            if interaction.optionsExpanded {
                workloadPicker.padding(.horizontal, 14).padding(.bottom, 8)
            }
            Divider()
            if model.searching {
                loading("Searching for “\(model.submitted)”…").padding()
            } else if let error = model.searchError {
                ScrollView {
                    switch error {
                    case .unsupportedLink:
                        message("link", "Unsupported model link", "Use an HTTPS Hugging Face model link or search by model name.") {
                            Button("Edit Search") { interaction.searchFocusRequest += 1 }
                        }.padding()
                    case .request(let detail):
                        message("exclamationmark.triangle", "Search unavailable", detail) {
                            Button("Retry Search") { model.search() }
                        }.padding()
                    }
                }
            } else if !model.repos.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text("Repositories").font(.headline).fixedSize()
                    Text("· \(model.submitted)").font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text("\(model.repos.count)").monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityLabel("\(model.repos.count) results")
                }.padding(.horizontal, 14).padding(.top, 10)
                catalogRows {
                    ForEach(model.repos, id: \.self) { id in
                        CatalogResultRow(id: id, open: model.select)
                    }
                }
            } else if model.submitted.isEmpty {
                ScrollView {
                    recommendations.panelColumn().padding()
                }
            } else {
                ScrollView {
                    message("magnifyingglass", "No matching repositories",
                            "No results for “\(model.submitted)”. Try a shorter name or an exact owner/repository ID.") {
                        Button("Edit Search") { interaction.searchFocusRequest += 1 }
                    }.padding()
                }
            }
        }
    }

    private func catalogRows<Rows: View>(@ViewBuilder _ rows: () -> Rows) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8, content: rows)
                .panelColumn()
                .padding(.horizontal, 14).padding(.vertical, 10)
        }
    }

    private func repository(_ repo: String) -> some View {
        let budget = self.budget()
        return VStack(alignment: .leading, spacing: 0) {
            // The header can contain a queue error or several download controls.
            // Let it scroll with the files, leaving Review reachable at any panel height.
            catalogRows {
                CatalogRepoHeader(repo: model.revision?.repo ?? repo, sha: model.revision?.sha,
                                  destination: model.destination, inspected: $model.inspectedDownload)
                    .padding(.vertical, 4)
                if model.loading {
                    loading("Looking for model files…")
                } else if let error = model.fileError {
                    message("exclamationmark.triangle", "Couldn’t open repository", error) {
                        Button("Retry Loading Files") { model.select(repo) }
                        Button("Find similar GGUF models") { model.findGGUFs(for: repo) }
                    }
                } else if model.revision != nil {
                    if model.modelFiles.isEmpty {
                        message("shippingbox", "No GGUF models",
                                "Look for GGUF conversions with a similar model name.") {
                            Button("Find similar GGUF models") { model.findGGUFs(for: repo) }
                        }
                    } else {
                        fileControls(model.modelFiles.count)
                        if model.visibleFiles.isEmpty {
                            message("line.3.horizontal.decrease.circle", "No matching files",
                                    "No paths match this filter. Filtering doesn’t change your selection.") {
                                Button("Clear Filter") { model.filter = "" }
                            }
                        } else {
                            ForEach(model.rankedVisibleFiles(budget: budget), id: \.path) { file in
                                CatalogFileRow(file: file, fit: CatalogFit(bytes: file.bytes, budget: budget, workload: model.workload),
                                               badges: model.badges(for: file.path, budget: budget),
                                               projector: model.revision.flatMap { Hub.pairedProjector(for: file.path, in: $0) },
                                               quality: model.qualityCaptions[file.path],
                                               splash: file.path == model.splashVariant?.path,
                                               selected: model.chosen.contains(file.path)) {
                                    model.set(file, selected: $0)
                                }
                            }
                        }
                    }
                }
            }.buttonStyle(.bordered)
            if !model.modelFiles.isEmpty {
                Divider()
                HStack {
                    Text(model.chosen.isEmpty ? "Choose model files to review" : model.summary)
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
                Text("Model files").font(.headline)
                Spacer(minLength: 2)
                if !model.chosen.isEmpty {
                    Button("Clear selection") { model.clearSelection() }
                }
                optionsButton
            }.controlSize(.small)
            if interaction.optionsExpanded {
                workloadPicker
                PanelSearchField(text: $model.filter).help("Filter model files by path")
            }
            if !model.filter.isEmpty {
                Text("Showing \(model.visibleFiles.count) of \(count) files.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 3)
    }

    private func confirmation(_ revision: HubRevision) -> some View {
        let budget = self.budget()
        return VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 12) {
                        IconTile(symbol: "shippingbox", color: .accentColor, size: 38, corner: 9)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Review installation").font(.title3.weight(.semibold))
                                .accessibilityAddTraits(.isHeader)
                            Text(revision.repo).font(.callout).foregroundStyle(.secondary)
                                .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                                .help(revision.repo)
                        }
                    }
                    Text("Files download to your Mac. Nothing is run. Download sizes include all required shards and paired vision projectors.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.offersSplash, let variant = model.splashVariant {
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("Include Splash acceleration", isOn: $model.includeSplash)
                            Text("Uses the verified IQ4_XS revision \(variant.revision.prefix(8)) and a \(SizeText.bytes(Hub.splashExtraBytes)) draft. Text only · \(ParallelSlotsPreference.splashDefault) slots. Automatic context picks the largest window up to 64K that fits the model memory budget; you can select up to 512K in Model settings. Turn off to install the listed revision for llama.cpp.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }.padding(9).rowSurface()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Label("Save to", systemImage: "folder").font(.caption.weight(.semibold))
                        ForEach(model.reviewRevisions(revision), id: \.self) { sha in
                            Text(verbatim: "~/Models/Hub/\(revision.repo)/\(sha)/")
                                .font(.caption.monospaced()).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(9).rowSurface()
                    Text("Selected files").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 2).padding(.leading, 4)
                    let selectedFiles = model.modelFiles.filter { model.chosen.contains($0.path) }
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(selectedFiles.indices, id: \.self) { i in
                            let file = selectedFiles[i]
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(verbatim: file.path).font(.callout).textSelection(.enabled)
                                    Spacer(minLength: 0)
                                    Text(SizeText.bytes(model.splashBytes(file) ?? file.bytes)).font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary).fixedSize()
                                }
                                if model.splashBytes(file) != nil {
                                    Text("Splash reserves \(SplashContextPreference.reservationMiB(for: SplashContextPreference.options.first!, lanes: ParallelSlotsPreference.splashDefault) / 1024) to \(SplashContextPreference.reservationMiB(for: SplashContextPreference.options.last!, lanes: ParallelSlotsPreference.splashDefault) / 1024) GiB, by context window.")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else {
                                    let fit = CatalogFit(bytes: file.bytes, budget: budget, workload: model.workload)
                                    if let remaining = fit.remaining, remaining < 0 {
                                        Label("Over budget for this Mac. You can install these files, but the model may not start.", systemImage: "exclamationmark.triangle")
                                            .font(.caption.weight(.medium)).foregroundStyle(.orange)
                                    }
                                    Text(fit.caption(showHeadroom: true)).font(.caption).foregroundStyle(.secondary)
                                    if let quality = model.qualityCaptions[file.path] {
                                        Text(quality).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                if let projector = Hub.pairedProjector(for: file.path, in: revision) {
                                    Label("Includes vision projector: \(projector.path) (\(SizeText.bytes(projector.bytes)))", systemImage: "eye")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }.padding(.vertical, 8).accessibilityElement(children: .combine)
                            if i + 1 < selectedFiles.count { Divider() }
                        }
                    }.padding(.horizontal, 12).rowSurface()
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
        guard let (revision, _) = source.catalogSelection else { return false }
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
                if CatalogModel.isMLXRepo(id) && StarterSetup.hasMLXWorker {
                    Text("Native MLX")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .tintedPill(.green)
                }
                if let job = downloads.items.first(where: { $0.belongs(to: id) }) {
                    Label(job.catalogStatus, systemImage: job.state.symbol).font(.caption)
                        .padding(.horizontal, 7).padding(.vertical, 2).pillSurface()
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }.padding(9).rowSurface().contentShape(Rectangle())
                .hoverSurface(cornerRadius: 10, accent: true)
        }.buttonStyle(.plain).help(id).accessibilityHint("Browse repository files")
    }
}

@MainActor private struct CatalogFileRow: View {
    let file: HubFile
    let fit: CatalogFit
    let badges: [CatalogPick]
    let projector: HubFile?
    let quality: String?
    let splash: Bool
    let selected: Bool
    let setSelected: (Bool) -> Void
    @StateObject private var hover = RowHover()

    private func badgeColor(_ pick: CatalogPick) -> Color {
        switch pick {
        case .largest: return .accentColor
        case .smaller: return .blue
        case .fast4Bit: return .green
        }
    }

    var body: some View {
        let size = SizeText.bytes(file.bytes)
        let caption = fit.caption()
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Toggle(isOn: Binding(get: { selected }, set: { setSelected($0) })) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(verbatim: file.path == "config.json" ? "MLX model (config.json + safetensors)" : file.path)
                        .lineLimit(2).truncationMode(.middle)
                    if file.path == "config.json" {
                        Text("MLX")
                            .font(.caption2.weight(.semibold)).foregroundStyle(.teal)
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Color.teal.opacity(0.12), in: Capsule())
                            .fixedSize()
                            .help("Native Apple Silicon MLX model")
                    }
                    if Hub.isDraftSidecar(file.path) {
                        Text("Draft")
                            .font(.caption2.weight(.semibold)).foregroundStyle(.indigo)
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .tintedPill(.indigo)
                            .fixedSize()
                            .help("Speculative draft model — pair it under a target model’s settings")
                    }
                    if let projector {
                        HStack(spacing: 3) {
                            Image(systemName: "eye")
                            Text("Vision")
                        }
                        .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 1.5).pillSurface()
                        .fixedSize()
                        .help("Includes vision projector: \(projector.path) (\(SizeText.bytes(projector.bytes)))")
                    }
                    Spacer(minLength: 0)
                    Text(size).font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                }
                Text(caption).font(.caption).foregroundStyle((fit.remaining ?? 0) < 0 ? Color.orange : Color.secondary)
                if splash { Label("Automatic Splash available", systemImage: "bolt").font(.caption).foregroundStyle(.secondary) }
                if let quality { Text(quality).font(.caption).foregroundStyle(.secondary) }
                if !badges.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(badges, id: \.self) { badge in
                            let tint = badgeColor(badge)
                            Text(badge.rawValue).font(.caption2.weight(.semibold))
                                .foregroundStyle(tint)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .tintedPill(tint)
                        }
                    }
                    ForEach(badges, id: \.self) { badge in
                        Text(badge.reason).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.padding(.vertical, 2).contentShape(Rectangle())
        }.toggleStyle(.checkbox).padding(9).rowSurface()
            .background(selected ? Color.accentColor.opacity(0.11) : hover.over ? Color.primary.opacity(0.04) : .clear, in: shape)
            .overlay {
                if selected {
                    shape.strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1).allowsHitTesting(false)
                }
            }
            .animation(.easeOut(duration: 0.12), value: selected)
            .onHover { hover.over = $0 }
            .onDisappear { hover.over = false }
            .help(file.path)
            .accessibilityLabel("\(file.path), \(size), \(caption)\(quality.map { ". \($0)" } ?? "")\(badges.map { ", \($0.rawValue). \($0.reason)" }.joined())")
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
