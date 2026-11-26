import SwiftUI

enum PanelAction { case chat(Int), workspace(Int), copy(Int), toggle(Int), log(Int), browse, setup, memory, login, quit }

struct PanelModel: Identifiable {
    let id: String, name: String, state: String, port: Int
    var needsSetup = false
    var running: Bool { state == "ready" }
    var stopped: Bool { state == "stopped" }
    var failed: Bool { state.hasPrefix("not running") }
    var caption: String {
        if running { return "Serving on localhost:\(port)" }
        if stopped && needsSetup { return "Setup required" }
        if stopped { return "Stopped" }
        if failed { return "Launch failed" }
        if state == "Unavailable" { return state }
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
    let act: (PanelAction) -> Void
    private var ready: Int? { models.firstIndex(where: \.running) }
    private var occupied: Bool { models.contains { !$0.stopped && $0.state != "Unavailable" } }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Local Models", systemImage: "cpu").font(.title3.weight(.semibold))
                Spacer()
                Menu {
                    Button("Setup checklist…") { act(.setup) }
                    Button("Quit controls") { act(.quit) }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("More actions")
            }
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Circle().fill(ready != nil ? Color.green : occupied || models.isEmpty ? .orange : .red).frame(width: 8, height: 8)
                    Text(ready != nil ? "READY TO CHAT" : models.isEmpty ? "CHECKING STATUS" : occupied ? "NOT READY" : "OFFLINE").font(.caption2.bold()).tracking(1)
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
                            } else {
                                Button(m.stopped ? (occupied ? "Switch" : "Start") : "Stop") { act(.toggle(i)) }.controlSize(.small).disabled(busy || m.state == "Unavailable")
                                    .accessibilityLabel("\(m.stopped ? "Start" : "Stop") \(m.name)")
                            }
                        }.frame(height: 48)
                        if i + 1 < models.count { Divider() }
                    }
                }
            }.frame(height: CGFloat(min(max(models.count, 1), 5)) * 49)
            Divider()
            HStack {
                Button { act(.login) } label: {
                    Label("Login: \(settings.login)", systemImage: settings.login == "On" ? "checkmark.circle.fill" : "person.crop.circle")
                }.help("Check or change Open at Login")
                Spacer()
                Button { act(.memory) } label: {
                    Label("GPU: \(settings.wiredLabel)", systemImage: (settings.wiredMB ?? 0) > 0 ? "checkmark.circle.fill" : "memorychip")
                }.help("Wired GPU limit, not current GPU usage")
            }.font(.caption).buttonStyle(.borderless)
        }.padding(16).frame(width: 370)
    }
}
