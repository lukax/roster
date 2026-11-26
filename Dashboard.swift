import SwiftUI

enum PanelAction { case chat(Int), workspace(Int), copy(Int), toggle(Int), log(Int), focus(Int), explain(Int), browse, setup, memory, login, quit }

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
        if stopped && needsSetup { return "Setup required" }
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
    let models: [PanelModel], busy: Bool
    let settings: SettingsStatus
    var preferred: String? = nil
    let act: (PanelAction) -> Void
    private var ready: Int? { models.firstIndex { $0.running && $0.id == preferred } ?? models.firstIndex(where: \.running) }
    private var occupied: Bool { models.contains { !$0.stopped } }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Local Models", systemImage: "cpu").font(.title3.weight(.semibold))
                Spacer()
                Menu {
                    Button("Open at login: \(settings.login)…") { act(.login) }
                    Button("Setup checklist…") { act(.setup) }
                    Button("Quit controls") { act(.quit) }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("More actions")
            }
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Circle().fill(ready != nil ? Color.green : occupied || models.isEmpty ? .orange : .red).frame(width: 8, height: 8)
                    Text(ready != nil ? "READY TO CHAT" : models.isEmpty ? "CHECKING STATUS" : occupied ? "NOT READY" : "OFFLINE").font(.caption2.bold()).tracking(1)
                    if models.filter(\.running).count > 1 {
                        Spacer()
                        Menu("Choose model") {
                            ForEach(Array(models.enumerated()), id: \.element.id) { i, m in
                                if m.running { Button(m.name) { act(.focus(i)) } }
                            }
                        }.menuStyle(.borderlessButton).fixedSize()
                    }
                }.foregroundStyle(.secondary)
                Text(ready.map { models[$0].name } ?? (occupied ? "Waiting for a model" : "No model serving")).font(.title2.bold()).lineLimit(2).truncationMode(.middle)
                if let i = ready {
                    HStack {
                        Button { act(.chat(i)) } label: { Label("Open chat", systemImage: "bubble.left.and.bubble.right") }.buttonStyle(.borderedProminent)
                        Button { act(.workspace(i)) } label: { Label("Workspace", systemImage: "folder") }.help("Chat with read-only access to a folder you choose")
                        Spacer(minLength: 0)
                        Button { act(.copy(i)) } label: { Image(systemName: "doc.on.doc") }.accessibilityLabel("Copy API URL").help("Copy http://127.0.0.1:\(models[i].port)/v1")
                    }
                } else { Text(occupied ? "Check the library below for launch status." : "Start a model below to open browser chat.").font(.callout).foregroundStyle(.secondary) }
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            DownloadActivity(includeExternal: true)
            HStack {
                Text("Library").font(.headline); Text("\(models.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(); Button { act(.browse) } label: { Label("Browse models", systemImage: "plus.magnifyingglass") }.buttonStyle(.link)
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(models.enumerated()), id: \.element.id) { i, m in
                        HStack(spacing: 10) {
                            Image(systemName: m.running ? "waveform" : "shippingbox").foregroundStyle(m.tint).frame(width: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle).help(m.name)
                                if m.failed { Button("Launch failed · Show log") { act(.log(i)) }.buttonStyle(.link).font(.caption) }
                                else { Text(m.caption).font(.caption).foregroundStyle(.secondary) }
                            }; Spacer(minLength: 4)
                            if m.needsSetup && m.stopped {
                                Button("Set up") { act(.setup) }.controlSize(.small)
                            } else if m.stopped && m.decision == "blocked" {
                                Button("Why?") { act(.explain(i)) }.controlSize(.small).accessibilityLabel("Why can't \(m.name) start?")
                            } else {
                                let title = !m.stopped ? "Stop" : m.decision == "switch" ? "Switch…" : "Start"
                                Button(title) { act(.toggle(i)) }.controlSize(.small)
                                    .disabled(busy || m.unavailable || (m.stopped && m.decision != "start" && m.decision != "switch"))
                                    .help(m.stopped ? String(m.plan.drop(while: { !$0.isWhitespace }).dropFirst()) : "Stop \(m.name)")
                                    .accessibilityLabel("\(title) \(m.name)")
                            }
                        }.frame(height: 48)
                        if i + 1 < models.count { Divider() }
                    }
                }
            }.frame(height: CGFloat(min(max(models.count, 1), 5)) * 49)
            Divider()
            HStack {
                Text("Memory budget").foregroundStyle(.secondary)
                Spacer()
                Button { act(.memory) } label: {
                    Label("GPU: \(settings.wiredLabel)", systemImage: (settings.wiredMB ?? 0) > 0 ? "checkmark.circle.fill" : "memorychip")
                }.help("Wired GPU limit, not current GPU usage")
            }.font(.caption).buttonStyle(.borderless)
        }.padding(16).frame(width: 404)
    }
}

struct ModelPanel: View {
    let showSetup: Bool
    let dashboard: Dashboard
    let guide: StarterGuide
    let done: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if showSetup {
                guide
                Divider()
                Button(action: done) {
                    Label("Back", systemImage: "chevron.backward")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .accessibilityHint("Return to the model dashboard").padding(12)
            } else {
                dashboard
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showSetup)
    }
}
