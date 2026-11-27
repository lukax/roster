import SwiftUI

enum PanelAction { case chat(Int), selectChat(String), workspace(Int), revokeFolder(String), copy(Int), toggle(Int), log(Int), explain(Int), browse, settings, memory }

struct PanelModel: Identifiable {
    let id: String, name: String, state: String, port: Int
    var needsSetup = false
    var plan = ""
    var sharedFolderPath: String? = nil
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
        VStack(alignment: .leading, spacing: 10) {
            if let error = downloads.storageError { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Text("Library").font(.headline); Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(); Button { act(.browse) } label: { Label("Browse models", systemImage: "plus.magnifyingglass") }.buttonStyle(.link)
            }
            if count == 0 { Text("Checking local servers…").font(.callout).foregroundStyle(.secondary) }
            LibraryViewport(scrolls: count > 3) {
                VStack(spacing: 0) {
                    ForEach(Array(models.enumerated()), id: \.element.id) { i, m in
                        VStack(alignment: .leading, spacing: 5) {
                            if let starter = StarterModel.defaults.first(where: { $0.id == m.id }), m.needsSetup && m.stopped {
                                ModelInstallRow(starter, restart: { act(.settings) }) { modelRow(i, m) }
                            } else if let job = matched[m.id] {
                                DownloadActivity.nativeRow(job, title: m.name)
                            } else { modelRow(i, m) }
                            folderStatus(m)
                        }.padding(.vertical, 8).accessibilityElement(children: .contain)
                        if i + 1 < models.count || !pending.isEmpty { Divider() }
                    }
                    ForEach(pending) { job in
                        VStack(alignment: .leading, spacing: 5) {
                            DownloadActivity.nativeRow(job)
                            noFolder
                        }.padding(.vertical, 8)
                        if job.id != pending.last?.id { Divider() }
                    }
                }
            }
            Divider()
            Button { act(.memory) } label: {
                HStack(spacing: 7) {
                    Image(systemName: "memorychip").foregroundStyle(.secondary)
                    Text("GPU budget").foregroundStyle(.secondary)
                    Text(settings.wiredLabel).fontWeight(.semibold).monospacedDigit()
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                }.font(.callout).padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("GPU memory budget: \(settings.wiredLabel)")
                .help("Review or change the wired GPU memory limit")
        }.padding(16)
    }
    private func modelRow(_ i: Int, _ m: PanelModel) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: m.running ? "waveform" : "shippingbox").foregroundStyle(m.tint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(m.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle).help(m.name)
                    if m.failed { Button("Launch failed · Show log") { act(.log(i)) }.buttonStyle(.link).font(.caption) }
                    else { Text(m.caption).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 4)
                if m.needsSetup && m.stopped {
                    Button("Install…") { act(.settings) }.controlSize(.small)
                } else if m.stopped && m.decision == "blocked" {
                    Button("Why?") { act(.explain(i)) }.controlSize(.small).accessibilityLabel("Why can't \(m.name) start?")
                } else {
                    let title = !m.stopped ? "Stop" : m.decision == "switch" ? "Switch…" : "Start"
                    Button(title) { act(.toggle(i)) }.controlSize(.small)
                        .disabled(busy || m.unavailable || (m.stopped && m.decision != "start" && m.decision != "switch"))
                        .help(m.stopped ? String(m.plan.drop(while: { !$0.isWhitespace }).dropFirst()) : "Stop \(m.name)")
                        .accessibilityLabel("\(title) \(m.name)")
                }
            }
            if m.running {
                HStack {
                    Button { act(.chat(i)) } label: { Label("Chat", systemImage: "bubble.left.and.bubble.right") }
                        .buttonStyle(.borderedProminent).accessibilityLabel("Chat with \(m.name)")
                        .help("Open chat without folder access")
                    Button { act(.workspace(i)) } label: { Label("Workspace", systemImage: "folder") }
                        .accessibilityLabel("Open Workspace for \(m.name)").help("Chat with read-only access to a folder you choose")
                    Spacer()
                    Button { act(.copy(i)) } label: { Image(systemName: "doc.on.doc") }
                        .accessibilityLabel("Copy API URL for \(m.name)").help("Copy http://127.0.0.1:\(m.port)/v1")
                }.controlSize(.small)
            }
        }
    }

    private var noFolder: some View {
        Label("No folder shared", systemImage: "folder").font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private func folderStatus(_ m: PanelModel) -> some View {
        if let path = m.sharedFolderPath {
            HStack(spacing: 5) {
                Label("Workspace · Read-only:", systemImage: "folder").fixedSize()
                Text(verbatim: path).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button("Revoke") { act(.revokeFolder(m.id)) }.buttonStyle(.link)
                    .accessibilityLabel("Revoke folder access for \(m.name)")
            }.font(.caption).foregroundStyle(.secondary).help("Read-only Workspace folder: \(path)")
        } else { noFolder }
    }
}

private struct LibraryViewport<Rows: View>: View {
    let scrolls: Bool
    @ViewBuilder let rows: () -> Rows
    var body: some View {
        if scrolls { ScrollView { rows() }.frame(height: 285) }
        else { rows() }
    }
}

