import SwiftUI

enum PanelAction { case chat(Int), selectChat(String), workspace(Int), revokeFolder(String), copy(Int), start(String), stop(String), restart(String), log(Int), explain(Int), addModel, settings }

struct PanelModel: Identifiable {
    let id: String, name: String, state: String, port: Int
    var needsSetup = false
    var plan = ""
    var sharedFolderPath: String? = nil
    var source: (label: String, url: URL)? = nil
    var decision: String { String(plan.prefix { !$0.isWhitespace }) }
    var running: Bool { state == "ready" }
    var stopped: Bool { state == "stopped" }
    var failed: Bool { state.hasPrefix("not running") }
    var unavailable: Bool { state == "Unavailable" || state.hasPrefix("unknown") }
    static func registered(_ state: String) -> Bool {
        state == "ready" || state.hasPrefix("queued/loading") || state.hasPrefix("not running") || state == "unknown (cannot verify endpoint)"
    }
    var caption: String {
        if running { return "Serving on localhost:\(port)" }
        if stopped && needsSetup { return "Not installed" }
        if stopped && decision == "blocked" { return "Cannot start · see memory estimate" }
        if stopped && decision == "trial" {
            return String(plan.dropFirst("trial ".count).prefix { $0 != ";" })
        }
        if stopped { return "Stopped" }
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

private final class LibraryHover: ObservableObject {
    @Published var modelID: String?
    @Published var adding = false
}

struct Dashboard: View {
    @ObservedObject private var downloads = Downloads.shared
    @ObservedObject private var inventory = ToolInventory.shared
    @StateObject private var hover = LibraryHover()
    let models: [PanelModel], busy: Bool
    let act: (PanelAction) -> Void
    private static let mark = Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap { NSImage(contentsOf: $0) }
    private var setupHint: String? {
        guard !inventory.checking, !inventory.report.isEmpty else { return nil }
        if !inventory.healthy { return "Open Settings → Dependencies to repair the installation." }
        if !inventory.hasKit { return "Open Settings → Dependencies to check offline recovery." }
        if models.isEmpty || models.allSatisfy(\.needsSetup) { return "Use Add model to install or import your first model." }
        return nil
    }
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
            let ra = models[a].running ? 0 : 1, rb = models[b].running ? 0 : 1
            return ra == rb ? a < b : ra < rb
        }
        GeometryReader { geometry in
            let inset: CGFloat = geometry.size.width >= 650 ? 24 : 16
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    if let mark = Self.mark {
                        Image(nsImage: mark).resizable().interpolation(.high)
                            .frame(width: 26, height: 26)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Model library").font(.title2.weight(.semibold))
                        Text("\(models.count) in library · \(models.filter(\.running).count) serving").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { act(.settings) } label: {
                        HStack(spacing: 5) {
                            Label("Settings", systemImage: "gearshape")
                            if setupHint != nil { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                        }
                    }
                        .buttonStyle(.bordered).keyboardShortcut(",", modifiers: .command)
                        .help(setupHint ?? "Settings")
                        .accessibilityLabel(setupHint.map { "Settings. Setup needed: \($0)" } ?? "Settings")
                }.padding(.horizontal, inset).padding(.vertical, 14)

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let error = downloads.storageError {
                            Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red)
                        }
                        if !models.isEmpty {
                            ForEach(ordered, id: \.self) { i in
                                let m = models[i]
                                VStack(spacing: 0) {
                                    modelRow(i, m)
                                    if let job = matched[m.id] {
                                        Divider()
                                        DownloadActivity.nativeRow(job, title: "Installation").padding(10)
                                    }
                                }.rowSurface()
                            }
                        }
                        ForEach(pending) { job in
                            secondaryCard { DownloadActivity.nativeRow(job) }
                        }
                        Button { act(.addModel) } label: {
                            HStack(spacing: 9) {
                                IconTile(symbol: "plus", color: .secondary, size: 32)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Add model").font(.headline)
                                    Text("Scan a folder, import a GGUF, or search the catalog.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 6)
                                rowChevron
                            }.padding(10).rowSurface().contentShape(Rectangle())
                        }.buttonStyle(.plain).keyboardShortcut("b", modifiers: .command)
                        .overlay {
                            let outline = RoundedRectangle(cornerRadius: 10, style: .continuous)
                            outline.fill(Color.accentColor.opacity(hover.adding ? 0.12 : 0))
                                .overlay { outline.strokeBorder(Color.accentColor.opacity(hover.adding ? 0.65 : 0)) }
                                .allowsHitTesting(false)
                        }
                        .onHover { hover.adding = $0 }
                        .onDisappear { hover.adding = false }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, inset).padding(.bottom, 16)
                }

            }.background(.thinMaterial)
        }
    }
    @ViewBuilder private func modelRow(_ i: Int, _ m: PanelModel) -> some View {
        let canStart = m.stopped && !busy && ["start", "trial", "switch"].contains(m.decision)
        let row = HStack(spacing: 9) {
            statusTile(m, i)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: m.name).font(.headline).lineLimit(2).truncationMode(.middle).help(m.name)
                statusLine(m, i)
                if let source = m.source {
                    Text(verbatim: source.label).font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(source.label)
                        .contextMenu { Button("Copy model source URL") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(source.url.absoluteString, forType: .string)
                        } }
                }
            }
            Spacer(minLength: 6)
            actions(m, i)
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
        if canStart {
            let outline = RoundedRectangle(cornerRadius: 10, style: .continuous)
            let highlighted = hover.modelID == m.id
            Button { act(.start(m.id)) } label: {
                row.contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel("\(m.decision == "switch" ? "Switch to" : "Start") \(m.name)")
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
        let lowMemory = m.stopped && m.decision == "trial"
        let symbol = lowMemory ? "exclamationmark" : m.running ? "play.fill" : m.stopped ? "stop.fill" : m.failed ? "exclamationmark" : m.unavailable ? "questionmark" : "clock"
        let badgeColor: Color = lowMemory ? .orange : m.tint
        let tile = IconTile(symbol: "shippingbox", color: m.tint, size: 32)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: symbol).font(.system(size: 8, weight: .bold))
                    .foregroundStyle(badgeColor).frame(width: 14, height: 14)
                    .background(.background, in: Circle())
                    .overlay { Circle().strokeBorder(badgeColor, lineWidth: 1) }
            }
            .contentShape(Rectangle())
        if m.running {
            Button { act(.copy(i)) } label: { tile }.buttonStyle(.plain)
                .accessibilityLabel("\(m.caption). Copy API URL for \(m.name)")
                .help("Serving · Click to copy http://127.0.0.1:\(m.port)/v1")
        } else if !m.stopped && !m.unavailable {
            Button { act(.log(i)) } label: { tile }.buttonStyle(.plain)
                .accessibilityLabel("\(m.caption). Show log for \(m.name)").help("\(m.caption) · Show log")
        } else {
            let detail = lowMemory ? "Stopped · \(m.caption). Starting may cause swapping." : m.caption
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
                Text("· Read-only").fixedSize()
                Button("Revoke") { act(.revokeFolder(m.id)) }
                    .buttonStyle(.link).fixedSize()
                    .accessibilityLabel("Revoke folder access for \(m.name)")
            }.font(.caption).foregroundStyle(.secondary).help("Read-only Workspace folder: \(path)")
        }
        if m.failed {
            Button("Launch failed · Show log") { act(.log(i)) }.buttonStyle(.link).font(.caption)
                .accessibilityLabel("Launch failed. Show log for \(m.name)")
        }
    }

    @ViewBuilder private func actions(_ m: PanelModel, _ i: Int) -> some View {
        if m.running {
            Button { act(.chat(i)) } label: { Label("Chat", systemImage: "bubble.left.fill") }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .accessibilityLabel("Chat with \(m.name)")
                .help("Open a conversation without folder access")
        }
        if PanelModel.registered(m.state) {
            Menu {
                if !m.needsSetup {
                    Button { act(.restart(m.id)) } label: { Label("Restart", systemImage: "arrow.clockwise") }
                }
                Button { act(.stop(m.id)) } label: { Label("Stop", systemImage: "stop.fill") }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .frame(width: 26, height: 24).contentShape(Rectangle()).disabled(busy)
                .accessibilityLabel("More actions for \(m.name)").help("Model actions")
        } else if m.stopped && m.decision == "blocked" {
            Button { act(.explain(i)) } label: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .frame(width: 26, height: 24).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Why \(m.name) cannot start")
                .help(PlanContract.detail(m.plan))
        } else if m.stopped && m.decision == "switch" {
            Text("Switch…").font(.callout).foregroundStyle(.secondary)
        } else if m.stopped && (m.decision == "start" || m.decision == "trial") {
            rowChevron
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

