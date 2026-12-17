import SwiftUI
import UniformTypeIdentifiers

enum PanelAction { case chat(Int), selectChat(String), workspace(Int), revokeFolder(String), copy(Int), start(String), confirmStart(String), stop(String), restart(String), setPort(String, Int?), log(Int), explain(Int), modelSettings(String), addModel, addModelURL(URL), settings, deleteModel(String), removeFolderSource(String) }

struct PanelModel: Identifiable {
    let id: String, name: String, state: String, port: Int
    var workerPID: Int = 0
    var originalName: String? = nil
    var logURL: URL? = nil
    var portMode = "auto"
    var launchPending = false
    static func aliasKey(_ id: String) -> String { "ModelDisplayAlias." + id }
    func matchesFilter(_ term: String) -> Bool {
        name.localizedCaseInsensitiveContains(term) || id.localizedCaseInsensitiveContains(term) || originalName?.localizedCaseInsensitiveContains(term) == true
            || Hub.closeModelName(term, in: name, id, originalName)
    }
    var needsSetup = false
    var plan = ""
    var sharedFolderPath: String? = nil
    var source: (label: String, url: URL)? = nil
    var weightsPath: String? = nil
    var sourceRoot: String? = nil
    var healthWarning: String? = nil
    var benchmark: ModelBenchmarkResult? = nil
    var contextTokens: Int? = nil
    var plannedContextTokens: Int? = nil
    var hasVision = false
    var isMLX = false
    var isSplash = false
    var submittedReasoningBudget: ReasoningBudget? = nil
    var roles: [ModelRole] = []
    var routerStats: LocalModelRouter.ModelStats? = nil

    private static let ggufQuantRegex = #/(?i)[._-](?:(?:AD|UD)-)?(I?Q[1-8][A-Z0-9_]*|BF16|F16|F32)(?:-\d+-of-\d+)?\.gguf$/#
    private static let mlxQuantRegex = #/(?i)(?:^|[._-])(oQ[2-8][a-z0-9]*|[2-8]bit|mxfp4|nvfp4|bf16|fp16)(?:$|[._-])/#

    var quantTag: String? {
        guard let weightsPath else { return nil }
        let file = URL(fileURLWithPath: weightsPath).lastPathComponent
        let tag: String?
        if file.lowercased().hasSuffix(".gguf") {
            tag = file.firstMatch(of: Self.ggufQuantRegex).map { String($0.1).uppercased() }
        } else if isMLX {
            tag = file.firstMatch(of: Self.mlxQuantRegex).map { String($0.1) }
        } else {
            tag = nil
        }
        guard let tag, !name.localizedCaseInsensitiveContains(tag) else { return nil }
        return tag
    }

    static func quantHelp(_ quant: String) -> String {
        let q = quant.uppercased()
        if q == "BF16" || q == "F16" || q == "F32" {
            return "Full-precision weights (\(quant)): maximum accuracy, highest memory usage and slowest speed."
        }
        if q.hasPrefix("Q8") || q == "8BIT" {
            return "8-bit quantization (\(quant)): near-lossless accuracy, uses more memory than 4-bit."
        }
        if q.hasPrefix("Q6") || q == "6BIT" {
            return "6-bit quantization (\(quant)): very high accuracy with moderate memory savings."
        }
        if q.hasPrefix("Q5") {
            return "5-bit quantization (\(quant)): strong accuracy with good memory efficiency."
        }
        if q.hasPrefix("Q4") || q.hasPrefix("IQ4") || q.hasPrefix("OQ4") || q == "4BIT" || q == "MXFP4" || q == "NVFP4" {
            return "4-bit quantization (\(quant)): best balance of speed, quality, and memory on Apple Silicon."
        }
        if q.hasPrefix("Q3") || q.hasPrefix("IQ3") || q == "3BIT" {
            return "3-bit quantization (\(quant)): compact download for tighter memory budgets, slightly lower accuracy."
        }
        if q.hasPrefix("Q2") || q.hasPrefix("IQ2") || q.hasPrefix("Q1") || q.hasPrefix("IQ1") || q == "2BIT" {
            return "Ultra-compressed quantization (\(quant)): smallest footprint with noticeable accuracy trade-offs."
        }
        return "Weight quantization (\(quant)): lower bit-width uses less memory and generates faster."
    }

    var benchmarkHelp: String? {
        benchmark.map {
            "Measured speed on this Mac: \($0.shortDecode) (prompt: \(Int($0.prefillTokPerSec.rounded())) tok/s). Re-run anytime in Model settings."
        }
    }
    var isDraftHelper: Bool {
        weightsPath.map(Hub.isDraftSidecar) ?? false
    }
    var decision: String { String(plan.prefix { !$0.isWhitespace }) }
    var canRequestStart: Bool {
        !isStarting && !isDraftHelper && stopped && !needsSetup && ["start", "switch", "trial", "start-anyway"].contains(decision)
    }
    var running: Bool { state == "ready" }
    // The controller verifies listener ownership and HTTP health separately
    // from weight residency. A sleeping endpoint can accept the next request.
    static func verifiedEndpointState(_ state: String) -> Bool {
        state == "ready" || state == "sleeping" || state == "checking"
    }
    var endpointVerified: Bool { Self.verifiedEndpointState(state) && (1...65535).contains(port) }
    var offersWorkerWebUI: Bool { endpointVerified && !isSplash }
    var chatReadiness: String {
        if isStarting { return "Starting…" }
        if endpointVerified {
            if running { return "Ready" }
            if state == "sleeping" { return "Sleeping" }
        }
        if stopped || failed { return "Stopped" }
        return "Checking…"
    }
    var stopped: Bool { state == "stopped" }
    var failed: Bool { state.hasPrefix("not running") }
    var loading: Bool { state.hasPrefix("queued/loading") }
    var isStarting: Bool { launchPending || loading }
    var unavailable: Bool {
        state == "Unavailable" || state.hasPrefix("unknown")
            || (!Self.verifiedEndpointState(state) && !stopped && !failed && !loading)
    }
    static func registered(_ state: String) -> Bool {
        verifiedEndpointState(state) || state.hasPrefix("queued/loading") || state.hasPrefix("not running") || state == "unknown (cannot verify endpoint)"
    }
    var icon: String {
        let family = (originalName ?? name).lowercased()
        if family.contains("deepseek") { return "water.waves" }
        if family.contains("qwen") { return "hexagon" }
        if family.contains("gemma") { return "diamond" }
        if family.contains("llama") { return "mountain.2" }
        if family.contains("mistral") { return "wind" }
        if family.contains("smollm") { return "cube" }
        if let initial = family.first(where: { $0.isASCII && ($0.isLetter || $0.isNumber) }) {
            return "\(initial).square"
        }
        return "shippingbox"
    }
    var caption: String {
        if launchPending { return "Starting model…" }
        if running { return "Serving on localhost:\(port)" }
        if state == "sleeping" { return "Sleeping · send a message to wake" }
        if state == "checking" { return "Checking model readiness" }
        if stopped {
            if needsSetup { return "Not installed" }
            let label: String
            switch decision {
            case "start":
                label = plannedContextTokens.map { "Ready to start · \(ContextPreference.formatTokens($0)) context" } ?? "Ready to start"
            case "switch": return "Other models may need to stop to free memory."
            case "trial": label = "Low-memory trial"
            case "start-anyway": label = "Low available memory"
            case "blocked": label = "Can’t start"
            default: return "Start check unavailable"
            }
            guard let reason = PlanContract.detail(plan).split(separator: ";", maxSplits: 1).first else { return label }
            return "\(label) · \(reason)"
        }
        if failed { return "Launch failed" }
        if loading { return "Starting or waiting for weights" }
        return "Status unavailable · cannot verify server"
    }
    var rowCaption: String {
        guard stopped, !needsSetup else { return caption }
        let reason = PlanContract.detail(plan).split(separator: ";", maxSplits: 1).first.map(String.init)
        switch decision {
        case "start-anyway":
            guard let reason else { return "Low memory" }
            return "Low memory · \(Self.compactMemoryReason(reason) ?? reason)"
        case "trial":
            guard let reason else { return "Low-memory trial" }
            return "Low-memory trial · \(Self.compactMemoryReason(reason) ?? reason)"
        case "blocked":
            if let short = reason.flatMap(Self.compactMemoryReason) { return "Can’t start · \(short)" }
            return caption
        default:
            return caption
        }
    }
    private static func compactMemoryReason(_ reason: String) -> String? {
        if reason.hasPrefix("needs about "),
           let onlyRange = reason.range(of: " GiB, only "),
           let liveRange = reason.range(of: " GiB live", range: onlyRange.upperBound..<reason.endIndex) {
            let need = reason[reason.index(reason.startIndex, offsetBy: 12)..<onlyRange.lowerBound]
            let live = reason[onlyRange.upperBound..<liveRange.lowerBound]
            return "needs \(need) GiB, \(live) free"
        }
        if reason.hasPrefix("needs about "),
           let budgetRange = reason.range(of: " GiB, budget is ") {
            let need = reason[reason.index(reason.startIndex, offsetBy: 12)..<budgetRange.lowerBound]
            let rawBudget = reason[budgetRange.upperBound...]
            let budget = rawBudget.hasSuffix(" GiB") ? rawBudget.dropLast(4) : rawBudget
            return "needs \(need) GiB, \(budget) budget"
        }
        if let availRange = reason.range(of: " GiB available") {
            let avail = reason[..<availRange.lowerBound]
            return "\(avail) GiB free"
        }
        return nil
    }
    var tint: Color { running ? .green : stopped ? .secondary : failed ? .red : .orange }
}

struct SettingsStatus: Equatable {
    let login: String
    let wiredMB: UInt64?
    var wiredLabel: String {
        guard let wiredMB else { return "Unavailable" }
        return wiredMB == 0 ? "Auto" : (Double(wiredMB) / 1024).formatted(.number.precision(.fractionLength(0...2))) + " GiB"
    }
}

private final class LibraryInteraction: ObservableObject {
    @Published var modelID: String?
    @Published var adding = false
    @Published var dropping = false
    @Published var search = ""
    @Published var searchFocusRequest = 0
}

struct Dashboard: View {
    @ObservedObject private var downloads = Downloads.shared
    @StateObject private var hover = LibraryInteraction()
    let models: [PanelModel], busy: Bool
    let act: (PanelAction) -> Void
    private func transferRows() -> (matched: [String: Downloads.Item], pending: [Downloads.Item]) {
        var matched = [String: Downloads.Item](), pending = [Downloads.Item]()
        for item in downloads.items {
            guard item.source.catalogSelection != nil else { continue }
            let entries = downloads.entryIDs(for: item)
            if let model = models.first(where: { entries.contains($0.id) && matched[$0.id] == nil }) {
                matched[model.id] = item
            } else { pending.append(item) }
        }
        return (matched, pending)
    }
    var body: some View {
        let (matched, pending) = transferRows()
        let ordered = models.indices.sorted { a, b in
            let ra = models[a].endpointVerified ? 0 : 1, rb = models[b].endpointVerified ? 0 : 1
            return ra == rb ? a < b : ra < rb
        }
        let term = hover.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = term.isEmpty ? ordered : ordered.filter { models[$0].matchesFilter(term) }
        GeometryReader { geometry in
            let inset: CGFloat = geometry.size.width >= 650 ? 24 : 16
            // Below ~430pt the labelled toolbar would squeeze the search field to
            // a few characters; keep the same shortcuts with icon-only controls.
            let compactToolbar = geometry.size.width < 430
            let compactRows = geometry.size.width < 430
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    PanelSearchField(text: $hover.search) {
                        RepositorySearchInput(text: $hover.search, openRepository: { repo in
                            if let url = URL(string: "https://huggingface.co/" + repo) { act(.addModelURL(url)) }
                        }, focusRequest: hover.searchFocusRequest)
                    }
                    .onAppear { hover.searchFocusRequest += 1 }
                    .help("Filter local models or paste a Hugging Face model link to open Add model.")
                    Button { act(.addModel) } label: {
                        if compactToolbar {
                            Image(systemName: "plus").frame(width: 16, height: 16)
                        } else {
                            Label("Add model", systemImage: "plus")
                        }
                    }
                        .buttonStyle(.bordered).keyboardShortcut("b", modifiers: .command)
                        .help("Add a model from Hugging Face or your Mac (⌘B)")
                        .accessibilityLabel("Add model")
                }.panelColumn().padding(.horizontal, inset).padding(.vertical, 9)

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let error = downloads.storageError {
                            Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red)
                        }
                        if term.isEmpty && !models.isEmpty {
                            AutopilotDashboardCard(compact: compactRows)
                            AgentQuickConnectCard()
                        }
                        if models.isEmpty {
                            Button { act(.addModel) } label: {
                                PanelEmptyState(symbol: hover.dropping ? "arrow.down.doc" : "plus",
                                                title: "Add your first model",
                                                detail: hover.dropping
                                                    ? "Drop to open this Hugging Face model in the catalog."
                                                    : "Choose a model for chat or coding, or add one you already have. Roster checks what fits before it starts.",
                                                tint: .accentColor)
                                    .rowSurface()
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            .help("See model recommendations, import local weights, or drop a Hugging Face link here.")
                            .accessibilityHint("Opens model recommendations and import options. Nothing downloads automatically.")
                            .overlay {
                                let outline = RoundedRectangle(cornerRadius: 10, style: .continuous)
                                outline.fill(Color.accentColor.opacity(hover.adding ? 0.12 : 0))
                                    .overlay {
                                        outline.strokeBorder(Color.accentColor.opacity(hover.adding ? 0.65 : 0), lineWidth: 1)
                                    }
                                    .allowsHitTesting(false)
                            }
                            .onHover { hover.adding = $0 }
                            .onDisappear { hover.adding = false }
                        }
                        if !term.isEmpty && visible.isEmpty {
                            PanelEmptyState(symbol: "magnifyingglass", title: "No matching models",
                                            detail: "Nothing in your library matches “\(term)”.") {
                                Button("Clear search") { hover.search = "" }
                                    .buttonStyle(.bordered).controlSize(.small)
                            }.rowSurface()
                        }
                        let activeVisible = visible.filter { models[$0].endpointVerified }
                        let inactiveVisible = visible.filter { !models[$0].endpointVerified }
                        if term.isEmpty && !activeVisible.isEmpty && !inactiveVisible.isEmpty {
                            VStack(alignment: .leading, spacing: 16) {
                                PanelSection("Serving", symbol: "bolt.fill", trailing: {
                                    countLabel(activeVisible.count)
                                }) {
                                    modelList(activeVisible, matched: matched, compact: compactRows, grouped: false)
                                }
                                PanelSection("Library", symbol: "square.stack", trailing: {
                                    countLabel(inactiveVisible.count)
                                }) {
                                    modelList(inactiveVisible, matched: matched, compact: compactRows, grouped: true)
                                }
                            }
                        } else {
                            let allStopped = visible.allSatisfy { !models[$0].endpointVerified }
                            modelList(visible, matched: matched, compact: compactRows, grouped: allStopped && visible.count > 1)
                        }
                        if !pending.isEmpty {
                            PanelSection("Downloads", symbol: "arrow.down.circle", trailing: {
                                countLabel(pending.count)
                            }) {
                                VStack(alignment: .leading, spacing: 8) {
                                    ForEach(pending) { job in
                                        secondaryCard { DownloadActivity.nativeRow(job) }
                                    }
                                }
                            }
                        }
                    }.panelColumn()
                        .padding(.horizontal, inset).padding(.bottom, 16)
                }

            }
            .onDrop(of: [.url, .plainText], isTargeted: $hover.dropping) { providers in
                guard let provider = providers.first,
                      provider.hasItemConformingToTypeIdentifier(UTType.url.identifier)
                        || provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
                else { return false }
                Task { @MainActor in
                    if let url = await provider.droppedWebLink() { act(.addModelURL(url)) }
                }
                return true
            }
            .overlay(alignment: .top) {
                if hover.dropping {
                    Label("Drop to open this Hugging Face model", systemImage: "link")
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.regularMaterial, in: Capsule())
                        .overlay { Capsule().strokeBorder(Color.accentColor, lineWidth: 1) }
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            .onDisappear { hover.dropping = false }
            .background {
                Group {
                    Button("") { hover.searchFocusRequest += 1 }
                        .keyboardShortcut("k", modifiers: .command)
                    ForEach(Array(visible.prefix(9).enumerated()), id: \.offset) { offset, idx in
                        let model = models[idx]
                        Button("") {
                            if model.endpointVerified { act(.chat(idx)) }
                            else if !busy && model.canRequestStart { act(.start(model.id)) }
                        }.keyboardShortcut(KeyEquivalent(Character("\(offset + 1)")), modifiers: .command)
                    }
                }.hidden()
            }
        }
    }

    @ViewBuilder private func rowMenuItems(_ m: PanelModel) -> some View {
        if PanelModel.registered(m.state) {
            Button("Stop model…") { act(.stop(m.id)) }.disabled(busy)
        } else if !m.isDraftHelper {
            Button("Start model…") { act(.confirmStart(m.id)) }
                .disabled(busy || !m.canRequestStart)
        }
        Divider()
        Button("Model settings…") { act(.modelSettings(m.id)) }
        if let source = m.source {
            Button("Copy model source URL") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(source.url.absoluteString, forType: .string)
            }
        }
        Divider()
        if m.sourceRoot != nil {
            Button("Remove folder source…") { act(.removeFolderSource(m.id)) }.disabled(busy)
        } else {
            Button("Move to Trash…", role: .destructive) { act(.deleteModel(m.id)) }.disabled(busy)
        }
    }

    @ViewBuilder private func modelList(_ indices: [Int], matched: [String: Downloads.Item], compact: Bool, grouped: Bool = false) -> some View {
        if grouped {
            VStack(spacing: 0) {
                ForEach(Array(indices.enumerated()), id: \.element) { offset, i in
                    let m = models[i]
                    if offset > 0 { Divider().padding(.leading, 54) }
                    Group {
                        if let job = matched[m.id] {
                            DownloadActivity.nativeRow(job, title: m.name).lineLimit(1).padding(10)
                        } else {
                            modelRow(i, m, compact: compact)
                        }
                    }
                    .contextMenu { rowMenuItems(m) }
                }
            }.groupedListSurface()
        } else {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(indices, id: \.self) { i in
                    let m = models[i]
                    VStack(spacing: 0) {
                        if let job = matched[m.id] {
                            DownloadActivity.nativeRow(job, title: m.name).lineLimit(1).padding(10)
                        } else {
                            modelRow(i, m, compact: compact)
                        }
                    }
                    .modifier(RowCardStyle(serving: m.endpointVerified))
                    .contextMenu {
                        rowMenuItems(m)
                    }
                }
            }
        }
    }

    @ViewBuilder private func modelRow(_ i: Int, _ m: PanelModel, compact: Bool) -> some View {
        let canStart = !busy && m.canRequestStart
        let showReport = m.stopped && !m.needsSetup && m.decision == "blocked"
        let transitioning = m.isStarting || (m.state == "checking" && !m.endpointVerified)
        let lowMemory = m.stopped && (m.decision == "trial" || m.decision == "start-anyway")
        let ctxTag = m.contextTokens.map { ContextPreference.formatTokens($0) }
        let compactBench = m.benchmark?.compactDecode
        let highlighted = hover.modelID == m.id
        let rowContent = HStack(spacing: 10) {
            statusTile(m, i)
            VStack(alignment: .leading, spacing: 3) {
                // The name keeps its line; at most high-signal pills follow it while specs live quietly below.
                FlowLayout(spacing: 5, lineSpacing: 3) {
                    Text(verbatim: m.name).font(.headline).tracking(-0.01)
                        .lineLimit(compact ? 2 : 1).truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: compact)
                        .help(m.name)
                    if m.isDraftHelper {
                        Text("Draft")
                            .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, 5.5).padding(.vertical, 1.5).pillSurface()
                            .contentShape(Capsule())
                            .fixedSize()
                            .help("Speculative draft helper — cannot run chat alone. Pair it under a target model’s settings → Draft model to speed up generation.")
                    }
                    if m.isMLX || m.isSplash {
                        Text(m.isSplash ? "Splash" : "MLX")
                            .font(.caption2.weight(.semibold)).foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .tintedPill(.accentColor)
                            .contentShape(Capsule())
                            .fixedSize()
                            .help(m.isSplash
                                  ? "Splash accelerated backend — runs a prepared high-speed Metal package for this model."
                                  : "Native Apple Silicon MLX backend — runs directly on unified memory with Apple’s MLX framework.")
                    }
                    ForEach(m.roles) { role in
                        Text(role.rawValue)
                            .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 1.5).pillSurface()
                            .contentShape(Capsule())
                            .fixedSize()
                            .help("Assigned as your default \(role.rawValue.lowercased()) model (\(role.aliasID)) for connected tools and API clients.")
                    }
                    if !compact, let readiness = m.benchmark?.agentReadiness, readiness.rating == "Agent Ready" {
                        HStack(spacing: 2.5) {
                            Image(systemName: "checkmark.seal.fill").imageScale(.small)
                            Text("Agent Ready")
                        }
                        .font(.caption2.weight(.semibold)).foregroundStyle(.green)
                        .padding(.horizontal, 5.5).padding(.vertical, 1.5).tintedPill(.green)
                        .contentShape(Capsule())
                        .fixedSize()
                        .help("Passed tool-call schema and code-edit readiness checks (\(readiness.passedCount)/\(readiness.totalCount)).")
                    }
                }
                if m.endpointVerified {
                    let parts: [String] = [
                        m.chatReadiness,
                        ctxTag.map { "\($0) ctx" },
                        m.quantTag,
                        compactBench,
                        m.hasVision ? "Vision" : nil,
                        m.routerStats?.cacheHitPercent.map { "cache \($0)%" }
                    ].compactMap { $0 }
                    let statsHelp: String = {
                        let base = "localhost:\(m.port)"
                        guard let stats = m.routerStats, stats.requests > 0 else { return base }
                        let cachePart = stats.cacheHitPercent.map { " · \($0)% prompt cache hit" } ?? ""
                        let repairPart = stats.toolRepairs > 0 ? " · \(stats.toolRepairs) tool repair\(stats.toolRepairs == 1 ? "" : "s")" : ""
                        return "\(base) · \(stats.requests) routed request\(stats.requests == 1 ? "" : "s")\(cachePart)\(repairPart)"
                    }()
                    Text(verbatim: parts.joined(separator: " · "))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                        .help(statsHelp)
                        .accessibilityHidden(true)
                } else if transitioning {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini).accessibilityHidden(true)
                        Text(verbatim: m.caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                } else if m.stopped {
                    if m.isDraftHelper {
                        Text("Draft helper · pair in Model settings")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        let base = m.rowCaption
                        let extras = [m.quantTag, compactBench, m.hasVision ? "Vision" : nil].compactMap { $0 }
                        let detail = ([base] + extras).joined(separator: " · ")
                        Text(verbatim: detail).font(.caption).monospacedDigit()
                            .foregroundStyle(lowMemory ? Color.orange : Color.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(lowMemory ? "\(m.caption). Starting may slow down your Mac or cause swapping." : PlanContract.detail(m.plan))
                    }
                } else if m.unavailable {
                    Text(verbatim: m.caption).font(.caption).foregroundStyle(.orange).lineLimit(1)
                }
                statusLine(m, i)
            }
            Spacer(minLength: 6)
            if m.endpointVerified || canStart || showReport {
                let actionLabel = m.endpointVerified ? "Chat" : showReport ? "Details" : m.decision == "switch" ? "Switch" : "Start"
                let actionSymbol = m.endpointVerified ? "bubble.left.fill" : showReport ? "info.circle" : m.decision == "switch" ? "arrow.left.arrow.right" : "play.fill"
                HStack(spacing: 4) {
                    Image(systemName: actionSymbol).imageScale(.small)
                    if !compact { Text(actionLabel).fixedSize() }
                    Image(systemName: "chevron.right").imageScale(.small)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(highlighted ? Color.accentColor : Color.secondary)
                .padding(.horizontal, m.endpointVerified ? (compact ? 5 : 8) : 0)
                .padding(.vertical, m.endpointVerified ? 3 : 0)
                .background {
                    if m.endpointVerified {
                        Capsule().fill(highlighted ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                    }
                }
                .help(m.endpointVerified ? "Open chat with \(m.name)"
                      : showReport ? "Why \(m.name) can’t start"
                      : m.decision == "switch" ? "Switch to \(m.name)" : "Start \(m.name)")
                .accessibilityHidden(true)
            }
        }.padding(.leading, 10).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        let trailingMenu = Menu {
            rowMenuItems(m)
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .frame(width: 26, height: 24).contentShape(Rectangle())
        .hoverSurface(cornerRadius: 6)
        .padding(.trailing, 8)
        .help("Model actions for \(m.name)")
        .accessibilityLabel("Actions for \(m.name)")
        if m.endpointVerified || canStart || showReport || m.isDraftHelper {
            let outline = RoundedRectangle(cornerRadius: 10, style: .continuous)
            HStack(spacing: 4) {
                Button {
                    if m.isDraftHelper && !m.endpointVerified { act(.modelSettings(m.id)) }
                    else if showReport { act(.explain(i)) }
                    else { act(m.endpointVerified ? .chat(i) : .start(m.id)) }
                } label: {
                    rowContent.contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(m.isDraftHelper && !m.endpointVerified ? "Settings for \(m.name)" : showReport ? "Why \(m.name) can’t start" : m.endpointVerified ? "Chat with \(m.name)" : "\(m.decision == "switch" ? "Switch to" : "Start") \(m.name)")
                    .accessibilityHint(m.isDraftHelper ? "Draft helper · pair in Model settings" : m.caption)
                trailingMenu
            }
                .accessibilityElement(children: .contain)
                .background(Color.accentColor.opacity(highlighted ? 0.07 : 0), in: outline)
                .overlay { outline.strokeBorder(Color.accentColor.opacity(highlighted ? 0.32 : 0), lineWidth: 1).allowsHitTesting(false) }
                .animation(.easeOut(duration: 0.12), value: highlighted)
                .onHover { inside in
                    if inside { hover.modelID = m.id }
                    else if hover.modelID == m.id { hover.modelID = nil }
                }
                .onDisappear { if hover.modelID == m.id { hover.modelID = nil } }
        } else {
            HStack(spacing: 4) {
                rowContent
                trailingMenu
            }.accessibilityElement(children: .contain)
        }
    }


    @ViewBuilder private func statusTile(_ m: PanelModel, _ i: Int) -> some View {
        let lowMemory = m.stopped && (m.decision == "trial" || m.decision == "start-anyway")
        let alertBadge = lowMemory || m.failed
        let badgeColor: Color = lowMemory ? .orange : m.tint
        let tile = IconTile(symbol: m.icon, color: m.tint, size: 34, corner: 8)
            .overlay(alignment: .bottomTrailing) {
                if alertBadge {
                    Image(systemName: "exclamationmark").font(.system(size: 8, weight: .bold))
                        .foregroundStyle(badgeColor).frame(width: 14, height: 14)
                        .background(.background, in: Circle())
                        .overlay { Circle().strokeBorder(badgeColor, lineWidth: 1) }
                        .offset(x: 2, y: 2)
                } else {
                    Circle().fill(badgeColor).frame(width: 10, height: 10)
                        .overlay { Circle().strokeBorder(.background, lineWidth: 1.5) }
                        .offset(x: 1, y: 1)
                }
            }
            .contentShape(Rectangle())
        if m.endpointVerified {
            tile.help(m.caption)
        } else if !m.stopped && !m.unavailable {
            Button { act(.log(i)) } label: { tile }.buttonStyle(.plain)
                .accessibilityLabel("\(m.caption). Show log for \(m.name)").help("\(m.caption) · Show log")
        } else {
            let detail = lowMemory ? "\(m.caption). Starting may cause swapping." : m.caption
            tile.accessibilityElement(children: .ignore)
                .accessibilityLabel("\(m.name): \(detail)")
                .help(detail)
        }
    }

    @ViewBuilder private func statusLine(_ m: PanelModel, _ i: Int) -> some View {
        if let path = m.sharedFolderPath {
            let name = URL(fileURLWithPath: path).lastPathComponent
            HStack(spacing: 5) {
                Image(systemName: "folder.fill").accessibilityHidden(true)
                Text(verbatim: name.isEmpty ? path : name).lineLimit(1).truncationMode(.middle)
                    .accessibilityLabel("Workspace folder: \(path)")
                Text(WorkspaceFolder.accessEnabled ? "· Workspace" : "· Access off").fixedSize()
            }.font(.caption).foregroundStyle(.secondary).help("Configured Workspace folder: \(path)")
        }
        if let warning = m.healthWarning {
            Button { act(.modelSettings(m.id)) } label: {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
            }.buttonStyle(.link).font(.caption).foregroundStyle(.orange)
                .help("Open Model settings to review context and thinking budget")
        }
        if m.failed {
            Button("Launch failed · Show log") { act(.explain(i)) }.buttonStyle(.link).font(.caption)
                .help(m.state).accessibilityLabel("\(m.state). Show log for \(m.name)")
        }
    }

    private var rowChevron: some View {
        Image(systemName: "chevron.right").font(.body.weight(.semibold))
            .foregroundStyle(.secondary).frame(width: 32, height: 32).accessibilityHidden(true)
    }

    private func countLabel(_ count: Int) -> some View {
        Text("\(count)")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.tertiary)
    }

    private func secondaryCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7, content: content)
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .rowSurface()
            .accessibilityElement(children: .contain)
    }
}


extension NSItemProvider {
    // Browser link drags arrive as public.url; text drags can carry the same link.
    func droppedWebLink() async -> URL? {
        func web(_ url: URL?) -> URL? {
            guard let url, ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            return url
        }
        if hasItemConformingToTypeIdentifier(UTType.url.identifier),
           let url = web(await loadDroppedURL(self)) { return url }
        if hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
           let text = await loadDroppedText(self) {
            let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = web(URL(string: term)) { return url }
            if let repo = Hub.repositoryID(from: term) { return URL(string: "https://huggingface.co/" + repo) }
        }
        return nil
    }
}

private func loadDroppedURL(_ provider: NSItemProvider) async -> URL? {
    await withCheckedContinuation { continuation in
        _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
    }
}

private func loadDroppedText(_ provider: NSItemProvider) async -> String? {
    await withCheckedContinuation { continuation in
        _ = provider.loadObject(ofClass: String.self) { text, _ in continuation.resume(returning: text) }
    }
}

// The plan line is a contract with model-admission/models.sh: "<decision> <detail>".
enum PlanContract {
    private static let servicePattern = try! NSRegularExpression(pattern: #"(?:local\.(?:roster|models)\.)?(deepseek-flash|deepseek41-coder|qwen|hub-[0-9a-fA-F]{4,})"#)

    static func decision(_ plan: String) -> String? { plan.split(separator: " ").first.map(String.init) }
    static func detail(_ plan: String) -> String {
        String(plan.drop(while: \.isWhitespace).drop(while: { !$0.isWhitespace }).dropFirst())
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func serviceModelID(_ token: String) -> String? {
        var stripped = token
        if stripped.hasPrefix("local.roster.") { stripped.removeFirst("local.roster.".count) }
        else if stripped.hasPrefix("local.models.") { stripped.removeFirst("local.models.".count) }
        if stripped == "deepseek-flash" { return "deepseek" }
        if stripped == "qwen" || stripped == "deepseek" || stripped == "deepseek41-coder" || stripped.hasPrefix("hub-") {
            return stripped
        }
        return nil
    }

    static func referencedModelID(in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = servicePattern.firstMatch(in: text, range: range),
              let tokenRange = Range(match.range, in: text) else { return nil }
        return serviceModelID(String(text[tokenRange]))
    }

    static func humanize(_ text: String, resolve: (String) -> String?) -> String {
        let range = NSRange(text.startIndex..., in: text)
        let matches = servicePattern.matches(in: text, range: range)
        var resolved = text
        for match in matches.reversed() {
            guard let tokenRange = Range(match.range, in: resolved) else { continue }
            let token = String(resolved[tokenRange])
            let name = serviceModelID(token).flatMap(resolve) ?? "another running model"
            resolved.replaceSubrange(tokenRange, with: name)
        }
        if resolved.hasPrefix("Cannot verify the memory reserved by "),
           let dot = resolved.range(of: ". Stop that model before starting another.") {
            let name = String(resolved["Cannot verify the memory reserved by ".endIndex..<dot.lowerBound])
            return "Stop \(name) first; it was started without memory tracking, so Roster can’t verify its memory usage."
        }
        if resolved.hasPrefix("Cannot verify the endpoint for "), resolved.hasSuffix(".") {
            let name = String(resolved.dropFirst("Cannot verify the endpoint for ".count).dropLast())
            return "Could not check the port used by \(name). Stop or restart \(name), then try again."
        }
        switch resolved {
        case "Cannot verify the registered endpoint.":
            return "Could not check this model’s running server. Stop or restart it, then try again."
        case "Already registered; no change needed.":
            return "Already running."
        case "Cannot inspect managed jobs.":
            return "Could not check running models."
        case "The model launch profile changed during the operation. Review the new settings and retry.":
            return "Model settings changed while starting. Review settings and try again."
        case "Invalid response from launch profile helper.", "Invalid response from memory admission helper.":
            return "Could not check memory requirements. Try again."
        default:
            return resolved
        }
    }
}

// Self-describing line-delimited key=value responses from models.sh
// (`inspect-library-kv`, `plan-library-kv`). Unknown keys are ignored so
// future fields stay additive across in-place updates.
enum LibraryContract {
    struct Inspection: Equatable {
        let workerPID: Int
        let port: Int
        let portMode: String
        let slotContext: Int
        let backend: String
        let budget: String
        let state: String
    }

    struct Plan: Equatable {
        let slotContext: Int
        let backend: String
        let plan: String
    }

    static func parseKV(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            result[key] = String(line[line.index(after: eq)...])
        }
        return result
    }

    static func parseInspection(_ text: String) -> Inspection? {
        let fields = parseKV(text)
        guard let portText = fields["port"], let port = Int(portText),
              let contextText = fields["context"], let context = Int(contextText),
              let mode = fields["mode"], !mode.isEmpty,
              let state = fields["state"], !state.isEmpty else { return nil }
        return Inspection(
            workerPID: fields["worker"].flatMap(Int.init) ?? 0,
            port: port,
            portMode: mode,
            slotContext: context,
            backend: fields["backend"] ?? "default",
            budget: fields["budget"] ?? "-",
            state: state
        )
    }

    static func parsePlan(_ text: String) -> Plan? {
        let fields = parseKV(text)
        guard let contextText = fields["context"], let context = Int(contextText),
              let plan = fields["plan"], !plan.isEmpty else { return nil }
        return Plan(
            slotContext: context,
            backend: fields["backend"] ?? "default",
            plan: plan
        )
    }
}

@MainActor private struct RowCardStyle: ViewModifier {
    let serving: Bool
    func body(content: Content) -> some View {
        if serving { content.cardSurface() }
        else { content.rowSurface() }
    }
}

@MainActor private struct AutopilotDashboardCard: View {
    @ObservedObject private var router = LocalModelRouter.shared
    let compact: Bool

    private var modeTint: Color {
        switch router.autopilotMode {
        case .localOnly: return .green
        case .localFirst: return .orange
        case .shield: return .accentColor
        }
    }

    var body: some View {
        let ledger = router.ledger
        let isMinimal = router.autopilotMode == .localOnly && ledger.totalRequests == 0 && router.recentEvents.isEmpty && router.lastCacheBust == nil
        if isMinimal {
            HStack(spacing: 8) {
                Image(systemName: router.autopilotMode.symbol)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                Text("Autopilot").font(.callout.weight(.medium))
                if !compact {
                    Text("· Air-gapped").font(.caption).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 4)
                AutopilotModePicker(selection: router.autopilotMode) { mode in
                    router.setAutopilotMode(mode)
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 7)
            .rowSurface()
        } else {
            let showMetrics = ledger.totalRequests > 0 || router.autopilotMode != .localOnly
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    IconTile(symbol: router.autopilotMode.symbol, color: modeTint, size: 28, corner: 7)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Autopilot")
                            .font(.callout.weight(.semibold)).tracking(-0.01)
                        if !compact {
                            Text(router.autopilotMode == .localOnly ? "Air-gapped · 100% local"
                                 : router.autopilotMode == .shield ? "Cloud primary · local subagents"
                                 : "Local primary · auto-escalate")
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    AutopilotModePicker(selection: router.autopilotMode) { mode in
                        router.setAutopilotMode(mode)
                    }
                }
                if router.autopilotMode == .localFirst {
                    HStack(spacing: 8) {
                        Toggle(isOn: $router.escalateNextTurn) {
                            Text("Escalate next turn to frontier")
                                .font(.caption).foregroundStyle(router.escalateNextTurn ? Color.orange : Color.secondary)
                        }
                        .toggleStyle(.switch).controlSize(.mini)
                        Spacer(minLength: 4)
                        Text("or prefix @frontier").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                if showMetrics {
                    let shareText = ledger.localSharePercent.map { "\($0)%" } ?? "—"
                    let tokensText = ledger.localTokens > 0 ? AutopilotLedger.formatTokenCount(ledger.localTokens) : "\(ledger.localRequests) req"
                    let savedText = String(format: "$%.2f", ledger.estimatedSavedUSD)
                    let rescuedValue = router.autopilotMode == .shield ? "\(ledger.subagentsOffloaded)" : "\(ledger.loopsRescued)"
                    let rescuedLabel = router.autopilotMode == .shield ? "Subagents" : "Loops rescued"
                    HStack(spacing: 10) {
                        MetricTile(label: "Kept local", value: shareText, tint: .green)
                        MetricTile(label: "On-Mac", value: tokensText)
                        MetricTile(label: rescuedLabel, value: rescuedValue, tint: ledger.loopsRescued > 0 ? .orange : .primary)
                        MetricTile(label: "Est. saved", value: savedText, tint: .primary)
                    }
                    if let share = ledger.localSharePercent {
                        SegmentedMemoryBar(primary: Double(share) / 100.0, secondary: Double(100 - share) / 100.0,
                                           primaryTint: .green, secondaryTint: .orange, height: 4)
                    }
                }
                if let latest = router.recentEvents.first {
                    HStack(spacing: 6) {
                        StatusDot(color: latest.destination == "Cloud" ? .secondary : latest.destination == "Escalated" ? .orange : .green, size: 5.5)
                        Text(verbatim: "\(latest.client) · \(latest.destination) · \(latest.modelName)")
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        if let tps = latest.decodeTPS {
                            Text(String(format: "%.0f tok/s", tps))
                                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                .contentTransition(.numericText())
                        }
                        if let hit = latest.cacheHitPercent {
                            Text("cache \(hit)%")
                                .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                                .contentTransition(.numericText())
                        }
                    }
                }
                if let bust = router.lastCacheBust {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange)
                        Text(verbatim: "\(bust.model): \(bust.detail)")
                            .font(.caption2).foregroundStyle(.orange).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Button { router.clearCacheBustAlert() } label: {
                            Image(systemName: "xmark").font(.caption2).foregroundStyle(.secondary)
                        }.buttonStyle(.borderless).accessibilityLabel("Dismiss cache alert")
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
            .padding(11)
            .cardSurface(tint: router.autopilotMode == .localOnly ? nil : modeTint)
        }
    }
}

@MainActor private struct AgentQuickConnectCard: View {
    private final class State: ObservableObject {
        @Published var status: RosterCLISetup.Status = .unavailable
        @Published var detected: [String] = []
        @Published var feedback = ""
    }
    @StateObject private var state = State()
    @AppStorage("dismissedAgentQuickConnect") private var dismissed = false

    private func refresh() {
        state.status = RosterCLISetup.inspect()
        state.detected = RosterCLISetup.detectAgents().filter { $0.path != nil }.map(\.name)
    }

    var body: some View {
        Group {
            if !dismissed, case .notInstalled = state.status, !state.detected.isEmpty {
                HStack(spacing: 10) {
                    IconTile(symbol: "terminal", color: .accentColor, size: 28, corner: 7)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Connect \(state.detected.prefix(2).joined(separator: " & "))")
                            .font(.callout.weight(.semibold))
                        Text("Install the roster CLI to launch agents with `roster start claude` or `--shield`.")
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        if !state.feedback.isEmpty {
                            Text(state.feedback).font(.caption2).foregroundStyle(.orange)
                        }
                    }
                    Spacer(minLength: 4)
                    Button("Install CLI") {
                        guard let target = RosterCLISetup.bundledScriptURL() else {
                            state.feedback = "Open from ~/Applications/Roster.app to link."
                            return
                        }
                        do {
                            try RosterCLISetup.installLink(targetURL: target)
                            refresh()
                        } catch {
                            state.feedback = error.localizedDescription
                        }
                    }.buttonStyle(.borderedProminent).controlSize(.small)
                    Button { dismissed = true } label: {
                        Image(systemName: "xmark").font(.caption2).foregroundStyle(.secondary)
                    }.buttonStyle(.borderless).accessibilityLabel("Dismiss quick connect")
                }
                .padding(10)
                .cardSurface(tint: .accentColor)
            }
        }
        .onAppear(perform: refresh)
    }
}
