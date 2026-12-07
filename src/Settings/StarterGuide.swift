import AppKit
import SwiftUI

enum APISetup: String {
    case serving = "Serving", sleeping = "Sleeping", stopped = "Stopped", starting = "Starting"
    case missingRuntime = "Runtime missing", needsModel = "Needs a model", failed = "Launch failed", unknown = "Unverified"

    init(models: [PanelModel], runtime: Bool) {
        if models.contains(where: { $0.endpointVerified && $0.state == "ready" }) { self = .serving }
        else if models.contains(where: { $0.endpointVerified && $0.state == "sleeping" }) { self = .sleeping }
        else if !runtime { self = .missingRuntime }
        else if models.contains(where: { $0.unavailable || $0.running }) { self = .unknown }
        else if models.contains(where: { !$0.stopped && !$0.failed }) { self = .starting }
        else if models.contains(where: \.failed) { self = .failed }
        else if models.allSatisfy(\.needsSetup) { self = .needsModel }
        else { self = .stopped }
    }
    var detail: String {
        switch self {
        case .serving: return "Verified local API endpoints:"
        case .sleeping: return "Model memory released. The next request wakes the model."
        case .stopped: return "No managed server is running. Start an installed model from the library."
        case .starting: return "The server is loading; its API is not ready yet."
        case .missingRuntime: return "Restore the complete Roster.app from your offline copy or app ZIP."
        case .needsModel: return "No complete model weights found. Restore your local files, or download a model when online."
        case .failed: return "Open the model’s launch log in the library."
        case .unknown: return "The app could not verify the local endpoint."
        }
    }
}


struct StarterGuide: View {
    @ObservedObject var setup: StarterSetup
    @ObservedObject private var inventory = ToolInventory.shared
    @ObservedObject private var ompConnection = OmpPluginConnection.shared
    @AppStorage("autoStartModel") private var autoStartID: String?
    @AppStorage("modelIdleMinutes") private var idleMinutes = 15
    @ObservedObject private var repairSession = RepairSession.shared
    let models: [PanelModel]
    let settings: () -> SettingsStatus
    let externalServers: String, busy: Bool
    @ObservedObject private var updates = RuntimeUpdates.shared
    @AppStorage(AutoUpdates.key) private var autoUpdates = true
    @ObservedObject private var appUpdates = AppUpdates.shared
    @ObservedObject private var installer = AutomaticAppInstaller.shared
    let restart: (String) -> Void
    let changed: () -> Void, openModel: (String) -> Void, repair: () -> Void
    private final class Search: ObservableObject { @Published var text = "" }
    @StateObject private var search = Search()
    @FocusState private var filterFocused: Bool
    var body: some View {
        TimelineView(.periodic(from: .now, by: 3)) { _ in
            let runtime = StarterSetup.hasRuntime
            let api = APISetup(models: models, runtime: runtime)
            let term = search.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let matches: (String) -> Bool = { term.isEmpty || $0.localizedCaseInsensitiveContains(term) }
            let runtimeMatch = matches("Auto updates llama.cpp runtime installed build latest stable check now automatic checks Roster app updates GitHub releases")
            let prefs = runtimeMatch || matches("Preferences GPU memory budget Workspace folder access Auto-start last model Sleep idle models Open at login")
            let services = runtimeMatch || matches("Local services Repair assistant Model connections omp plugin Model API Web UI server Component checks External llama.cpp servers") || LocalComponent.allCases.contains { matches($0.title) }
            let listed = models.filter { matches("Model settings") || $0.matchesFilter(term) }.sorted { $0.endpointVerified && !$1.endpointVerified }
            VStack(alignment: .leading, spacing: 12) {
                PanelSearchField(text: $search.text)
                    .focused($filterFocused).onAppear { filterFocused = true }
                if prefs {
                heading("Preferences")
                VStack(alignment: .leading, spacing: 0) {
                    PanelPreferences(kind: .memory, current: settings, changed: changed)
                    Divider()
                    Toggle(isOn: Binding(get: { WorkspaceFolder.accessEnabled }, set: {
                        WorkspaceFolder.accessEnabled = $0
                        changed()
                    })) { preferenceLabel("Workspace folder access", icon: "folder.badge.gearshape") }
                    .toggleStyle(SettingsToggleStyle()).padding(.vertical, 8)
                    .help("Allow Workspace to read its shared folder and propose new files for your review. Turning this off closes the open Workspace without forgetting saved folders.")
                    Divider()
                    Toggle(isOn: Binding(get: { autoStartID != nil }, set: { autoStartID = $0 ? "last" : nil })) {
                        preferenceLabel("Auto-start last model", icon: "play.circle")
                    }.toggleStyle(SettingsToggleStyle()).padding(.vertical, 8).help("Start the last used model when the app opens.")
                    Divider()
                    HStack(spacing: 8) {
                        Image(systemName: "moon").frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
                        Text("Sleep idle models")
                        Spacer()
                        Picker("Sleep idle models", selection: $idleMinutes) {
                            Text("Never").tag(0)
                            ForEach([5, 15, 30, 60], id: \.self) { Text("\($0) min").tag($0) }
                        }.labelsHidden().fixedSize()
                    }.padding(.vertical, 8).help("Release model memory after inactivity. A message wakes the model. Changes apply on the next model start.")
                    Divider()
                    PanelPreferences(kind: .login, current: settings, changed: changed)
                    Divider()
                    Toggle(isOn: Binding(get: { autoUpdates }, set: {
                        AutoUpdates.set($0, in: .standard, runtime: updates, app: appUpdates)
                        installer.consider($0 ? appUpdates.availableBuild : nil)
                    })) { preferenceLabel("Auto updates", icon: "arrow.triangle.2.circlepath") }
                        .toggleStyle(SettingsToggleStyle()).padding(.vertical, 8)
                        .help("Prepare verified Roster updates and install on quit when all managed models are stopped. llama.cpp updates are notifications only.")
                }.font(.callout).padding(.horizontal, 12).rowSurface()
                }

                if !listed.isEmpty || matches("Model settings") {
                    heading("Model settings")
                    if listed.isEmpty { Text("No models in the library.").foregroundStyle(.secondary) }
                    else {
                        VStack(spacing: 0) {
                            ForEach(listed) { model in
                                setting(model.name, value: model.endpointVerified ? model.chatReadiness : "", icon: model.icon) { openModel(model.id) }
                                if model.id != listed.last?.id { Divider() }
                            }
                        }.font(.callout).padding(.horizontal, 12).rowSurface()
                    }
                } else if !prefs && !services { Text("No matching settings").foregroundStyle(.secondary) }
                if services {
                heading("Local services").id("local-services")
                VStack(alignment: .leading, spacing: 0) {
                    ServiceRow("Roster app", status: appUpdates.availableBuild.map { "Update available · \($0)" } ?? appUpdates.installed.map { "v\($0)" } ?? "Unknown version",
                               icon: "macwindow", color: appUpdates.availableBuild == nil ? nil : .orange) {
                        ReleaseDetails(updates: appUpdates, installedLabel: "Installed version", latestLabel: "Latest release", format: { $0.description })
                        if let status = installer.status { Text(status).textSelection(.enabled) }
                        Button("Copy releases URL") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("https://github.com/lukax/roster/releases/latest", forType: .string)
                        }
                    }
                    Divider()
                    component(.server)
                    Divider()
                    ServiceRow("Model connections", status: api.rawValue, icon: "cable.connector", color: api == .serving ? .green : api == .failed || api == .missingRuntime ? .red : .secondary) {
                        Text(api.detail)
                        ForEach(models.filter { PanelModel.registered($0.state) }) { model in
                            let url = model.endpointVerified ? URL(string: "http://127.0.0.1:\(model.port)/") : nil
                            VStack(alignment: .leading, spacing: 4) {
                                Text(model.name + " · " + model.caption).fontWeight(.medium)
                                if let url {
                                    Text(verbatim: url.appendingPathComponent("v1").absoluteString)
                                        .font(.caption.monospaced()).textSelection(.enabled)
                                }
                                HStack {
                                    if let url { Link("Open Web UI", destination: url) }
                                    Button("Restart server…") { restart(model.id) }
                                        .disabled(busy || model.needsSetup)
                                }.controlSize(.small)
                            }
                        }
                        Divider()
                        Button(ompConnection.busy ? "Checking omp…" : "Set up omp plugin") { ompConnection.setUp(manual: true) }
                            .controlSize(.small).disabled(ompConnection.busy)
                        if !ompConnection.busy && !ompConnection.message.isEmpty {
                            Text(ompConnection.message).textSelection(.enabled)
                        }
                    }
                    Divider()
                    ServiceRow("External llama.cpp servers", status: externalSummary, icon: "network", color: .secondary) {
                        Text(verbatim: externalServers).font(.caption.monospaced()).textSelection(.enabled)
                        Text("Servers under your account, managed outside this app. Roster won’t stop or restart them.")
                    }
                    Divider()
                    ForEach(LocalComponent.allCases, id: \.self) { item in
                        if item != .server {
                            component(item)
                            Divider()
                        }
                    }
                    setting("Repair assistant", value: repairSession.ready ? "Ready" : "Not connected", icon: "stethoscope", action: repair)
                        .font(.callout)
                }.padding(.horizontal, 12).rowSurface()
                }

            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func preferenceLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title)
        }
    }

    @ViewBuilder private func component(_ item: LocalComponent) -> some View {
        let check = inventory.result(for: item)
        let update = item == .server && check.state == .ready ? updates.availableBuild : nil
        let status = inventory.checking ? "Checking…" : update.map { "Update available · b\($0)" } ?? check.state.rawValue
        VStack(alignment: .leading, spacing: 0) {
            if item == .server {
                ServiceRow(item.title, status: status, icon: item.icon, color: update == nil ? check.state.color : .orange) {
                    ReleaseDetails(updates: updates, installedLabel: "Installed build", latestLabel: "Latest stable build", format: { "b\($0)" })
                }
            } else {
                ServiceLabel(title: item.title, status: status, icon: item.icon, color: check.state.color)
                    .accessibilityElement(children: .combine)
            }
            if check.state == .failed {
                Text(verbatim: check.detail)
                    .font(.caption).foregroundStyle(.secondary).padding(.leading, 28).padding(.bottom, 8)
            }
        }
        .contentShape(Rectangle())
        .help(check.detail + "\nControl-click for component actions.")
        .contextMenu { ComponentActions(item: item, inventory: inventory) }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.headline).accessibilityAddTraits(.isHeader)
    }
    private var externalSummary: String {
        switch externalServers {
        case "None detected": return "None"
        case "Detection unavailable": return "Unavailable"
        case "Checking…": return "Checking…"
        default: return "Detected"
        }
    }
    private func setting(_ name: String, value: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(name)
                Spacer(minLength: 6)
                Text(value).foregroundStyle(.secondary).monospacedDigit()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
            }.padding(.vertical, 8).frame(maxWidth: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("\(name): \(value)")
    }
}

private struct ServiceLabel: View {
    let title: String, status: String, icon: String, color: Color?
    var expanded: Bool? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title)
            Spacer(minLength: 6)
            if let color { Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true) }
            Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if let expanded {
                Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption).foregroundStyle(.secondary)
            }
        }.font(.callout).padding(.vertical, 8).contentShape(Rectangle())
    }
}

struct ServiceRow<Detail: View>: View {
    private final class Expansion: ObservableObject { @Published var open = false }
    @StateObject private var expansion = Expansion()
    let title: String, status: String, icon: String, color: Color?
    @ViewBuilder let detail: () -> Detail

    init(_ title: String, status: String, icon: String, color: Color? = nil, @ViewBuilder detail: @escaping () -> Detail) {
        self.title = title; self.status = status; self.icon = icon; self.color = color; self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { expansion.open.toggle() } label: {
                ServiceLabel(title: title, status: status, icon: icon, color: color, expanded: expansion.open)
            }.buttonStyle(.plain).accessibilityLabel("\(title): \(status)")
                .accessibilityValue(expansion.open ? "Expanded" : "Collapsed")
            if expansion.open {
                VStack(alignment: .leading, spacing: 6, content: detail)
                    .font(.caption).foregroundStyle(.secondary).padding(.leading, 28).padding(.bottom, 10)
            }
        }
    }
}
