import SwiftUI

enum PanelAction { case chat(Int), selectChat(String), workspace(Int), revokeFolder(String), copy(Int), toggle(Int), log(Int), explain(Int), browse, settings, memory }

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
    var caption: String {
        if running { return "Serving on localhost:\(port)" }
        if stopped && needsSetup { return "Not installed" }
        if stopped && decision == "blocked" { return "Cannot start · see memory estimate" }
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

struct Dashboard: View {
    @ObservedObject private var downloads = Downloads.shared
    let models: [PanelModel], busy: Bool
    let settings: SettingsStatus
    let act: (PanelAction) -> Void
    private static let mark = Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap { NSImage(contentsOf: $0) }
    private func transferRows() -> (matched: [String: Downloads.Item], pending: [Downloads.Item]) {
        var matched = [String: Downloads.Item](), pending = [Downloads.Item]()
        for item in downloads.items {
            guard case .catalog(let rev, let paths) = item.source else { continue }
            let prefix = rev.repo + " · ", suffix = " (\(rev.sha.prefix(8)))"
            if let m = models.first(where: { model in
                guard model.stopped, matched[model.id] == nil, model.name.hasPrefix(prefix), model.name.hasSuffix(suffix) else { return false }
                let file = model.name.dropFirst(prefix.count).dropLast(suffix.count)
                return paths.contains { $0 == file }
            }) { matched[m.id] = item } else { pending.append(item) }
        }
        return (matched, pending)
    }
    var body: some View {
        let (matched, pending) = transferRows()
        let count = models.count + pending.count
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
                        Text("\(count) in library").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { act(.browse) } label: { Image(systemName: "plus.magnifyingglass") }
                        .buttonStyle(.bordered).keyboardShortcut("b", modifiers: .command)
                        .accessibilityLabel("Browse models")
                        .help("Browse models (⌘B)")
                }.padding(.horizontal, inset).padding(.vertical, 14)

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let error = downloads.storageError {
                            Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red)
                        }
                        if count == 0 {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text("Checking local servers…").font(.callout).foregroundStyle(.secondary)
                            }.padding(.vertical, 12)
                        }
                        if !models.isEmpty {
                            sectionTitle("Models", count: models.count)
                            ForEach(ordered, id: \.self) { i in
                                let m = models[i]
                                if let job = matched[m.id] {
                                    secondaryCard { DownloadActivity.nativeRow(job, title: m.name) }
                                } else if m.stopped, m.needsSetup, let starter = StarterModel.defaults.first(where: { $0.id == m.id }) {
                                    ModelInstallRow(starter, restart: { act(.settings) }) { modelRow(i, m) }
                                        .id(m.id)
                                } else {
                                    modelRow(i, m)
                                }
                            }
                        }
                        ForEach(pending) { job in
                            secondaryCard { DownloadActivity.nativeRow(job) }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, inset).padding(.bottom, 16)
                }

                Divider()
                Button { act(.memory) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "memorychip").foregroundStyle(.secondary)
                        Text("GPU memory budget")
                        Spacer()
                        Text(settings.wiredLabel).fontWeight(.medium).monospacedDigit()
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                    }.font(.callout).padding(.horizontal, inset).padding(.vertical, 10).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("GPU memory budget: \(settings.wiredLabel)")
                    .help("Review or change the wired GPU memory limit")
            }.background(.thinMaterial)
        }
    }
    private func sectionTitle(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: title.uppercased()).tracking(1)
            Text(verbatim: "\(count)").monospacedDigit()
        }.font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }

    // One uniform row per model: status mark, name, one status line, and at most
    // two controls. Workspace and Copy API live in the chat header, not the card.
    private func modelRow(_ i: Int, _ m: PanelModel) -> some View {
        HStack(spacing: 9) {
            let tint = m.running ? Color.accentColor : m.tint
            Image(systemName: m.running ? "waveform" : "shippingbox")
                .font(.body.weight(.medium)).foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: m.name).font(.headline).lineLimit(1).truncationMode(.middle).help(m.name)
                if let source = m.source {
                    Link(destination: source.url) { Text(verbatim: source.label).lineLimit(1).truncationMode(.middle) }.font(.caption2)
                        .help("Open on Hugging Face: \(source.label)")
                }
                statusLine(m, i)
            }
            Spacer(minLength: 6)
            actions(m, i)
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityElement(children: .contain)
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
        } else if m.failed {
            Button("Launch failed · Show log") { act(.log(i)) }.buttonStyle(.link).font(.caption)
                .accessibilityLabel("Launch failed. Show log for \(m.name)")
        } else {
            let pill = HStack(spacing: 6) {
                Circle().fill(m.tint).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(m.caption)
            }.font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(.quaternary.opacity(0.6), in: Capsule())
            if m.running {
                // The serving pill is the copy target for a live server.
                Button { act(.copy(i)) } label: { pill }.buttonStyle(.plain)
                    .accessibilityLabel("Copy API URL for \(m.name)")
                    .help("Copy http://127.0.0.1:\(m.port)/v1")
            } else {
                pill.accessibilityLabel(m.caption)
            }
        }
    }

    @ViewBuilder private func actions(_ m: PanelModel, _ i: Int) -> some View {
        if m.running {
            Button { act(.chat(i)) } label: { Label("Chat", systemImage: "bubble.left.fill") }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .accessibilityLabel("Chat with \(m.name)")
                .help("Open a conversation without folder access")
            Button { act(.toggle(i)) } label: { Image(systemName: "power") }
                .buttonStyle(.bordered).controlSize(.small).tint(.secondary)
                .disabled(busy)
                .accessibilityLabel("Stop \(m.name)").help("Stop \(m.name)")
        } else if m.needsSetup && m.stopped {
            Button("Install…") { act(.settings) }.controlSize(.small)
                .accessibilityLabel("Install \(m.name)")
        } else if m.stopped && m.decision == "blocked" {
            Button("Why?") { act(.explain(i)) }.controlSize(.small)
                .accessibilityLabel("Why can't \(m.name) start?")
        } else if m.stopped {
            let title = m.decision == "switch" ? "Switch…" : "Start"
            Button(title) { act(.toggle(i)) }.controlSize(.small)
                .disabled(busy || m.unavailable || (m.decision != "start" && m.decision != "switch"))
                .help(m.stopped ? String(m.plan.drop(while: { !$0.isWhitespace }).dropFirst()) : "Stop \(m.name)")
                .accessibilityLabel("\(title) \(m.name)")
        }
    }

    private func secondaryCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7, content: content)
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityElement(children: .contain)
    }
}

