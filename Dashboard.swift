import SwiftUI
import UniformTypeIdentifiers

enum PanelAction { case chat(Int), selectChat(String), workspace(Int), revokeFolder(String), copy(Int), start(String), confirmStart(String), stop(String), restart(String), setPort(String, Int?), log(Int), explain(Int), modelSettings(String), addModel, addModelURL(URL), settings }

struct PanelModel: Identifiable {
    let id: String, name: String, state: String, port: Int
    var originalName: String? = nil
    var logURL: URL? = nil
    var portMode = "auto"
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
    var decision: String { String(plan.prefix { !$0.isWhitespace }) }
    var canRequestStart: Bool {
        stopped && !needsSetup && ["start", "switch", "trial", "start-anyway"].contains(decision)
    }
    var running: Bool { state == "ready" }
    // The controller verifies listener ownership and HTTP health separately
    // from weight residency. A sleeping endpoint can accept the next request.
    static func verifiedEndpointState(_ state: String) -> Bool {
        state == "ready" || state == "sleeping" || state == "checking"
    }
    var endpointVerified: Bool { Self.verifiedEndpointState(state) && (1...65535).contains(port) }
    var chatReadiness: String {
        if endpointVerified {
            if running { return "Ready" }
            if state == "sleeping" { return "Sleeping" }
        }
        if stopped || failed { return "Stopped" }
        return "Checking…"
    }
    var stopped: Bool { state == "stopped" }
    var failed: Bool { state.hasPrefix("not running") }
    var unavailable: Bool { state == "Unavailable" || state.hasPrefix("unknown") }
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
        if running { return "Serving on localhost:\(port)" }
        if state == "sleeping" { return "Sleeping · send a message to wake" }
        if state == "checking" { return "Checking model readiness" }
        if stopped {
            if needsSetup { return "Not installed" }
            let label: String
            switch decision {
            case "start": label = "Ready to start"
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
        if unavailable { return "Status unavailable · cannot verify server" }
        return "Starting or waiting for weights"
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
            guard case .catalog = item.source else { continue }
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
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    PanelSearchField(text: $hover.search) {
                        RepositorySearchInput(text: $hover.search, openRepository: { repo in
                            if let url = URL(string: "https://huggingface.co/" + repo) { act(.addModelURL(url)) }
                        }, focusRequest: hover.searchFocusRequest)
                    }
                    .onAppear { hover.searchFocusRequest += 1 }
                    .help("Filter local models or paste a Hugging Face model link to open Add model.")
                    Button { act(.settings) } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                        .buttonStyle(.bordered).keyboardShortcut(",", modifiers: .command)
                        .help("Settings")
                }.padding(.horizontal, inset).padding(.vertical, 8)

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let error = downloads.storageError {
                            Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red)
                        }
                        Button { act(.addModel) } label: {
                            HStack(spacing: 9) {
                                IconTile(symbol: "plus", color: .secondary, size: 32)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Add model").font(.headline)
                                    Text(hover.dropping
                                        ? "Drop to open this Hugging Face model in the catalog."
                                        : "Scan a folder, import a GGUF, or drop a Hugging Face link.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 6)
                                rowChevron
                            }.padding(10).rowSurface().contentShape(Rectangle())
                        }.buttonStyle(.plain).keyboardShortcut("b", modifiers: .command)
                        .help("Drop a Hugging Face model link to open it in the catalog.")
                        .accessibilityHint("Drop a Hugging Face model link to open it in the catalog.")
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
                        .overlay {
                            let outline = RoundedRectangle(cornerRadius: 10, style: .continuous)
                            outline.fill(Color.accentColor.opacity(hover.dropping ? 0.2 : hover.adding ? 0.12 : 0))
                                .overlay {
                                    outline.strokeBorder(Color.accentColor.opacity(hover.dropping ? 1 : hover.adding ? 0.65 : 0),
                                                         lineWidth: hover.dropping ? 2 : 1)
                                }
                                .allowsHitTesting(false)
                        }
                        .onHover { hover.adding = $0 }
                        .onDisappear { hover.adding = false; hover.dropping = false }
                        if !term.isEmpty && visible.isEmpty {
                            Text("No matching models").font(.callout).foregroundStyle(.secondary)
                        }
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(visible, id: \.self) { i in
                                let m = models[i]
                                VStack(spacing: 0) {
                                    if let job = matched[m.id] {
                                        DownloadActivity.nativeRow(job, title: m.name).lineLimit(1).padding(10)
                                    } else {
                                        modelRow(i, m)
                                    }
                                }.rowSurface()
                                .contextMenu {
                                    if PanelModel.registered(m.state) {
                                        Button("Stop model…") { act(.stop(m.id)) }.disabled(busy)
                                    } else {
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
                                }
                            }
                        }
                        ForEach(pending) { job in
                            secondaryCard { DownloadActivity.nativeRow(job) }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, inset).padding(.bottom, 16)
                }

            }.background(.thinMaterial)
        }
    }
    @ViewBuilder private func modelRow(_ i: Int, _ m: PanelModel) -> some View {
        let canStart = !busy && m.canRequestStart
        let showReport = m.stopped && !m.needsSetup && m.decision == "blocked"
        let row = HStack(spacing: 9) {
            statusTile(m, i)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: m.name).font(.headline).lineLimit(1).truncationMode(.middle).help(m.name)
                if m.endpointVerified || canStart || showReport {
                    HStack(spacing: 3) {
                        Text(m.endpointVerified ? "Chat · \(m.chatReadiness)" : showReport ? "Details" : m.decision == "switch" ? "Switch" : "Start")
                            .fixedSize()
                        Image(systemName: "chevron.right").imageScale(.small)
                        if m.stopped {
                            Text(verbatim: m.caption).font(.caption).lineLimit(1)
                                .padding(.leading, 3).help(m.caption)
                        }
                    }.font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                } else if m.stopped {
                    Text(verbatim: m.caption).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).help(PlanContract.detail(m.plan))
                }
                statusLine(m, i)
            }
            Spacer(minLength: 6)
        }.padding(10)
            .frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .contain)
        if m.endpointVerified || canStart || showReport {
            let outline = RoundedRectangle(cornerRadius: 10, style: .continuous)
            let highlighted = hover.modelID == m.id
            Button {
                if showReport { act(.explain(i)) }
                else { act(m.endpointVerified ? .chat(i) : .start(m.id)) }
            } label: {
                row.contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(showReport ? "Why \(m.name) can’t start" : m.endpointVerified ? "Chat with \(m.name)" : "\(m.decision == "switch" ? "Switch to" : "Start") \(m.name)")
                .accessibilityHint(m.caption)
                .background(Color.accentColor.opacity(highlighted ? 0.12 : 0), in: outline)
                .overlay { outline.strokeBorder(Color.accentColor.opacity(highlighted ? 0.65 : 0)).allowsHitTesting(false) }
                .onHover { inside in
                    if inside { hover.modelID = m.id }
                    else if hover.modelID == m.id { hover.modelID = nil }
                }
                .onDisappear { if hover.modelID == m.id { hover.modelID = nil } }
        } else {
            row
        }
    }


    @ViewBuilder private func statusTile(_ m: PanelModel, _ i: Int) -> some View {
        let lowMemory = m.stopped && (m.decision == "trial" || m.decision == "start-anyway")
        let symbol = lowMemory ? "exclamationmark" : m.state == "sleeping" ? "moon.fill" : m.running ? "play.fill" : m.stopped ? "stop.fill" : m.failed ? "exclamationmark" : m.unavailable ? "questionmark" : "clock"
        let badgeColor: Color = lowMemory ? .orange : m.tint
        let tile = IconTile(symbol: m.icon, color: m.tint, size: 32)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: symbol).font(.system(size: 8, weight: .bold))
                    .foregroundStyle(badgeColor).frame(width: 14, height: 14)
                    .background(.background, in: Circle())
                    .overlay { Circle().strokeBorder(badgeColor, lineWidth: 1) }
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
        if m.failed {
            Button("Launch failed · Show log") { act(.explain(i)) }.buttonStyle(.link).font(.caption)
                .help(m.state).accessibilityLabel("\(m.state). Show log for \(m.name)")
        }
    }

    private var rowChevron: some View {
        Image(systemName: "chevron.right").font(.body.weight(.semibold))
            .foregroundStyle(.secondary).frame(width: 32, height: 32).accessibilityHidden(true)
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
    static func decision(_ plan: String) -> String? { plan.split(separator: " ").first.map(String.init) }
    static func detail(_ plan: String) -> String {
        String(plan.drop(while: \.isWhitespace).drop(while: { !$0.isWhitespace }).dropFirst())
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
