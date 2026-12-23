import SwiftUI

@MainActor
final class RepositorySearch: ObservableObject {
    enum Order: String, CaseIterable {
        case best = "Best match", downloads = "Most downloads", recent = "Recently updated"
    }
    enum Issue { case unsupportedLink, request(String) }
    typealias Lookup = (String) async throws -> [HubHit]
    typealias FileLookup = @Sendable (String) async throws -> HubRevision
    private enum Estimate: Sendable {
        case minimum(Double), unavailable, failed
    }

    @Published var fitsOnly = false
    @Published private(set) var fitPass = 0
    @Published private var estimates: [String: Estimate] = [:]
    private let loadFiles: FileLookup
    private let mlxAvailable: Bool

    @Published private(set) var query = ""
    @Published private(set) var searching = false
    @Published private(set) var issue: Issue?
    @Published private(set) var results: [HubHit] = []
    @Published var order = Order.best {
        didSet { sortResults() }
    }
    private var best: [HubHit] = []
    private var task: Task<Void, Never>?
    private let lookup: Lookup

    init(lookup: @escaping Lookup = Hub.search, loadFiles: @escaping FileLookup = { try await Hub.files($0) },
         mlxAvailable: Bool = StarterSetup.hasMLXWorker) {
        self.lookup = lookup
        self.loadFiles = loadFiles
        self.mlxAvailable = mlxAvailable
    }
    deinit { task?.cancel() }

    var text: Binding<String> { Binding(get: { self.query }, set: { self.update($0) }) }

    func update(_ text: String, immediately: Bool = false) {
        task?.cancel()
        fitPass += 1
        estimates.removeAll()
        query = text
        issue = nil
        searching = false
        best = []
        results = []
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        if let id = Hub.repositoryID(from: term, allowBareID: true) {
            best = [HubHit(id: id)]
            results = best
            return
        }
        guard !Hub.looksLikeLink(term) else { issue = .unsupportedLink; return }
        searching = true
        task = Task { [weak self, lookup] in
            do {
                if !immediately { try await Task.sleep(for: .milliseconds(350)) }
                try Task.checkCancellation()
                let hits = try await lookup(term)
                guard !Task.isCancelled, let self else { return }
                best = Hub.bestMatches(hits, query: term, mlxAvailable: mlxAvailable)
                sortResults()
            } catch {
                guard !Task.isCancelled, let self else { return }
                issue = .request(error.localizedDescription)
                ModelActivity.shared.record("Catalog search failed.", error: true)
            }
            self?.searching = false
        }
    }

    func supportsMLX(_ id: String) -> Bool {
        mlxAvailable && (results.first { $0.id == id } ?? HubHit(id: id)).isMLX
    }

    func visibleResults(budget: Double?) -> [HubHit] {
        guard fitsOnly else { return results }
        guard let budget else { return [] }
        return results.filter { hit in
            guard case .minimum(let need) = estimates[hit.id] else { return false }
            return need <= budget
        }
    }

    var checkingFits: Bool { estimates.count < results.count }
    var failedChecks: Int { estimates.values.count { if case .failed = $0 { return true }; return false } }

    func retryFailedChecks() {
        estimates = estimates.filter { if case .failed = $0.value { return false }; return true }
        fitPass += 1
    }

    // Keep just the cheapest complete choice per repository. Reordering, a new
    // budget, or Back from file review can reuse the same metadata.
    func checkFits() async {
        let pass = fitPass
        let direct = Hub.repositoryID(from: query, allowBareID: true)
        await withTaskGroup(of: (String, Estimate).self) { group in
            var active = 0
            for hit in results where estimates[hit.id] == nil {
                guard !Task.isCancelled, pass == fitPass, fitsOnly else { return }
                let allowMLX = mlxAvailable && hit.isMLX
                guard hit.gguf || allowMLX || direct == hit.id || hit.id.localizedCaseInsensitiveContains("gguf") else {
                    estimates[hit.id] = .unavailable
                    continue
                }
                group.addTask { [loadFiles] in
                    do {
                        let revision = try await loadFiles(hit.id)
                        let minimum = Hub.modelFiles(revision).lazy.compactMap {
                            CatalogFit.baseNeed(for: $0, allowMLX: allowMLX)
                        }.min()
                        return (hit.id, minimum.map(Estimate.minimum) ?? .unavailable)
                    } catch { return (hit.id, .failed) }
                }
                active += 1
                if active == 4, let (id, estimate) = await group.next() {
                    guard !Task.isCancelled, pass == fitPass else { return }
                    estimates[id] = estimate
                    active -= 1
                }
            }
            for await (id, estimate) in group {
                guard !Task.isCancelled, pass == fitPass else { return }
                estimates[id] = estimate
            }
        }
    }

    private func sortResults() {
        switch order {
        case .best: results = best
        case .downloads: results = best.sorted { ($0.downloads ?? -1) > ($1.downloads ?? -1) }
        case .recent: results = best.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
        }
    }
}

struct MacFitToggle: View {
    @ObservedObject var search: RepositorySearch
    let budget: Double?

    var body: some View {
        HStack(spacing: 6) {
            Toggle("Fits my Mac", isOn: $search.fitsOnly).toggleStyle(.checkbox)
                .disabled(budget == nil && !search.fitsOnly)
            Text(budget.map { "\(SizeText.gib($0)) base budget" } ?? "Memory budget unavailable")
                .font(.caption).foregroundStyle(.secondary)
        }.controlSize(.small)
            .help("Estimates memory for complete GGUF or native MLX files, before optional vision projectors. Context and live memory are checked at launch.")
    }
}

struct RepositoryResults: View {
    @ObservedObject var search: RepositorySearch
    let budget: Double?
    let transfers: [Downloads.Item]
    let open: (String) -> Void
    let edit: () -> Void

    var body: some View {
        let visible = search.visibleResults(budget: budget)
        let check = search.fitsOnly && budget != nil && !search.results.isEmpty
        LazyVStack(alignment: .leading, spacing: 8) {
            // Keep unmatched transfers reachable while results load or filters change.
            DownloadActivity.cards(transfers.filter { job in
                search.searching || search.issue != nil || !visible.contains { job.source.belongs(to: $0.id) }
            })
            HStack {
                Text("Hugging Face").font(.headline)
                if !search.results.isEmpty {
                    Text("\(visible.count)").monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityLabel("\(visible.count) results")
                }
                Spacer(minLength: 4)
                if search.results.count > 1 {
                    Picker("Sort repositories", selection: $search.order) {
                        ForEach(RepositorySearch.Order.allCases, id: \.self) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }.labelsHidden().pickerStyle(.menu).controlSize(.small).fixedSize()
                        .help("Best match weighs model name, GGUF or native MLX format, downloads, likes and recent updates.")
                }
            }
            MacFitToggle(search: search, budget: budget)
            if search.searching {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Searching Hugging Face…").foregroundStyle(.secondary)
                }
            } else if let issue = search.issue {
                switch issue {
                case .unsupportedLink:
                    PanelEmptyState(symbol: "link", title: "Unsupported model link",
                                    detail: "Use an HTTPS Hugging Face model link or search by model name.") {
                        Button("Edit Search", action: edit)
                    }
                case .request(let detail):
                    PanelEmptyState(symbol: "exclamationmark.triangle", title: "Search unavailable", detail: detail) {
                        Button("Retry Search") { search.update(search.query, immediately: true) }
                    }
                }
            } else if search.results.isEmpty {
                PanelEmptyState(symbol: "magnifyingglass", title: "No matching repositories",
                                detail: "Try a shorter name or an exact owner/repository ID.") {
                    Button("Edit Search", action: edit)
                }
            } else {
                if check && search.checkingFits {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Checking model sizes…").foregroundStyle(.secondary)
                    }
                } else if search.fitsOnly && visible.isEmpty {
                    Text("No model confirmed within the base budget. Turn off Fits my Mac to see all results.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if check && !search.checkingFits && search.failedChecks > 0 {
                    Button("Retry \(search.failedChecks) failed size checks") { search.retryFailedChecks() }
                        .controlSize(.small)
                }
                ForEach(visible) { hit in
                    CatalogResultRow(hit: hit, transfers: transfers.filter { $0.source.belongs(to: hit.id) }, open: open)
                }
            }
        }
        .task(id: check ? search.fitPass : nil) {
            if check { await search.checkFits() }
        }
    }
}
