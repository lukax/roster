import SwiftUI

enum PanelAction { case chat(Int), workspace(Int), copy(Int), toggle(Int), log(Int), focus(Int), explain(Int), browse, settings, memory }

struct PanelModel: Identifiable {
    let id: String, name: String, state: String, port: Int
    var needsSetup = false
    var plan = ""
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
    var preferred: String? = nil
    let act: (PanelAction) -> Void
    private var ready: Int? { models.firstIndex { $0.running && $0.id == preferred } ?? models.firstIndex(where: \.running) }
    private var status: (badge: String, title: String, detail: String, tint: Color) {
        if let ready { return ("READY TO CHAT", models[ready].name, "", .green) }
        if models.isEmpty { return ("CHECKING", "Checking local servers", "Reading the model library and listening ports.", .orange) }
        if let m = models.first(where: { !$0.stopped && !$0.failed && !$0.unavailable }) { return ("STARTING", m.name, "Waiting for its local endpoint to become ready.", .orange) }
        if let m = models.first(where: \.failed) { return ("LAUNCH FAILED", m.name, "Open the launch log in the library for details.", .red) }
        if models.contains(where: \.unavailable) { return ("STATUS UNKNOWN", "Cannot verify a server", "Status refreshes automatically. No unverified endpoint will be opened.", .orange) }
        if models.allSatisfy(\.needsSetup) { return ("OFFLINE", "Install your first model", "Choose a default in Settings or browse the catalog.", .red) }
        return ("OFFLINE", "No model running", "Start a model in the library to chat with it.", .red)
    }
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
        let (matched, pending) = transferRows(), summary = status
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Local Models", systemImage: "cpu").font(.title3.weight(.semibold))
                Spacer()
                Button { act(.settings) } label: {
                    Image(systemName: "gearshape").font(.title3).frame(width: 30, height: 30).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Settings").help("Settings")
            }
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Circle().fill(summary.tint).frame(width: 8, height: 8).accessibilityHidden(true)
                    Text(summary.badge).font(.caption2.bold()).tracking(1)
                    if models.filter(\.running).count > 1 {
                        Spacer()
                        Menu("Choose model") {
                            ForEach(Array(models.enumerated()), id: \.element.id) { i, m in
                                if m.running { Button(m.name) { act(.focus(i)) } }
                            }
                        }.menuStyle(.borderlessButton).fixedSize()
                    }
                }.foregroundStyle(.secondary)
                Text(summary.title).font(.title2.bold()).lineLimit(2).truncationMode(.middle)
                if let i = ready {
                    HStack {
                        Button { act(.chat(i)) } label: { Label("Open chat", systemImage: "bubble.left.and.bubble.right") }.buttonStyle(.borderedProminent)
                        Button { act(.workspace(i)) } label: { Label("Workspace", systemImage: "folder") }.help("Chat with read-only access to a folder you choose")
                        Spacer(minLength: 0)
                        Button { act(.copy(i)) } label: { Image(systemName: "doc.on.doc") }.accessibilityLabel("Copy API URL").help("Copy http://127.0.0.1:\(models[i].port)/v1")
                    }
                } else { Text(summary.detail).font(.callout).foregroundStyle(.secondary) }
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            if let error = downloads.storageError { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Text("Library").font(.headline); Text("\(models.count + pending.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(); Button { act(.browse) } label: { Label("Browse models", systemImage: "plus.magnifyingglass") }.buttonStyle(.link)
            }
            LibraryViewport(scrolls: models.count + pending.count > 5) {
                VStack(spacing: 0) {
                    ForEach(Array(models.enumerated()), id: \.element.id) { i, m in
                        Group {
                            if let starter = StarterModel.defaults.first(where: { $0.id == m.id }), m.needsSetup && m.stopped {
                                ModelInstallRow(starter, restart: { act(.settings) }) { modelRow(i, m) }
                            } else if let job = matched[m.id] {
                                DownloadActivity.nativeRow(job, title: m.name)
                            } else { modelRow(i, m) }
                        }.frame(minHeight: 54)
                        if i + 1 < models.count || !pending.isEmpty { Divider() }
                    }
                    ForEach(pending) { job in DownloadActivity.nativeRow(job).frame(minHeight: 54) }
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
        }.padding(16).frame(width: 404)
    }
    private func modelRow(_ i: Int, _ m: PanelModel) -> some View {
        HStack(spacing: 10) {
                            Image(systemName: m.running ? "waveform" : "shippingbox").foregroundStyle(m.tint).frame(width: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle).help(m.name)
                                if m.failed { Button("Launch failed · Show log") { act(.log(i)) }.buttonStyle(.link).font(.caption) }
                                else { Text(m.caption).font(.caption).foregroundStyle(.secondary) }
                            }; Spacer(minLength: 4)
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

