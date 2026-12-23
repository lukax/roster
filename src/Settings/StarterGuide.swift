import AppKit
import SwiftUI

enum APISetup: String {
    case serving = "Ready", sleeping = "Sleeping", stopped = "Stopped", starting = "Starting"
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
        case .needsModel: return "Choose Add model to find a fit for this Mac, or add files you already have. Downloads require your review."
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
    @AppStorage(LocalModelRouter.enabledKey) private var unifiedRouter = true
    @AppStorage(LocalModelRouter.toolRepairKey) private var toolRepair = true
    @ObservedObject private var router = LocalModelRouter.shared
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
            let runtime = StarterSetup.hasRuntime
            let api = APISetup(models: models, runtime: runtime)
            let term = search.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let matches: (String) -> Bool = { term.isEmpty || $0.localizedCaseInsensitiveContains(term) }
            let runtimeMatch = matches("Auto updates llama.cpp runtime installed build latest stable check now automatic checks Roster app updates GitHub releases")
            let prefs = matches("Preferences GPU memory budget Panel transparency appearance opacity backdrop glass Workspace folder access Auto-start last model Sleep idle models Open at login Global shortcuts hotkey Quick Ask Ask About Selection selected text Services Accessibility Unified API router Tool-call JSON repair")
            let autopilotMatch = matches("Autopilot Hybrid routing Local Only Local-First Shield cloud escalation Anthropic OpenAI API key savings ledger")
            let connectionMatch = matches("Model connections omp plugin Connect OpenCode Claude Code Codex roster CLI role aliases deep")
            let services = runtimeMatch || connectionMatch || matches("Local services Repair assistant Model API Web UI server Component checks Native MLX worker External llama.cpp servers") || LocalComponent.allCases.contains { matches($0.title) }
            let listed = models.filter { matches("Model Controls") || $0.matchesFilter(term) }.sorted { $0.endpointVerified && !$1.endpointVerified }
            VStack(alignment: .leading, spacing: 16) {
                PanelSearchField(text: $search.text)
                    .focused($filterFocused).onAppear { filterFocused = true }
                if prefs {
                PanelSection("Preferences", symbol: "slider.horizontal.3") {
                VStack(alignment: .leading, spacing: 0) {
                    PanelPreferences(kind: .memory, current: settings, changed: changed)
                    Divider()
                    PanelTransparencyRow()
                    Divider()
                    SettingsSwitchRow("Workspace folder access", icon: "folder.badge.gearshape", isOn: Binding(
                        get: { WorkspaceFolder.accessEnabled },
                        set: {
                            WorkspaceFolder.accessEnabled = $0
                            changed()
                        }
                    ))
                    .help("Allow Workspace to read its shared folder and propose new files for your review. Turning this off closes the open Workspace without forgetting saved folders.")
                    Divider()
                    SettingsSwitchRow("Auto-start last model", icon: "play.circle", isOn: Binding(
                        get: { autoStartID != nil }, set: { autoStartID = $0 ? "last" : nil }
                    ))
                    .help("Start the last used model when the app opens.")
                    Divider()
                    PanelPreferences(kind: .login, current: settings, changed: changed)
                    Divider()
                    HStack(spacing: 8) {
                        Image(systemName: "moon").frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
                        Text("Sleep idle models")
                        Spacer()
                        Picker("Sleep idle models", selection: $idleMinutes) {
                            Text("Never").tag(0)
                            ForEach([5, 15, 30, 60], id: \.self) { Text("\($0) min").tag($0) }
                        }.labelsHidden().fixedSize()
                    }.padding(.vertical, 8).settingsRowHover().help("Release model memory after inactivity. A message wakes the model. Changes apply on the next model start.")
                    Divider()
                    GlobalShortcutsRow()
                    Divider()
                    UnifiedRouterRow(enabled: Binding(get: { unifiedRouter }, set: { enabled in
                        unifiedRouter = enabled
                        changed()
                    }), router: router, changed: changed)
                    if unifiedRouter {
                        Divider()
                        SettingsSwitchRow("Tool-call JSON repair", icon: "wrench.and.screwdriver", isOn: $toolRepair)
                            .help("Normalize minor malformed tool-call JSON and leaked <tool_call> tags in non-streaming router responses.")
                    }
                }.font(.callout).settingsGroup()
                }
                }

                if autopilotMatch {
                    AutopilotSettingsSection(router: router)
                }

                if !listed.isEmpty || matches("Model Controls") {
                    PanelSection("Model Controls", symbol: "cpu") {
                        if listed.isEmpty {
                            Text("No models in the library.").font(.callout).foregroundStyle(.secondary)
                                .padding(12).frame(maxWidth: .infinity, alignment: .leading).rowSurface()
                        } else {
                            VStack(spacing: 0) {
                                ForEach(listed) { model in
                                    setting(model.name, value: model.endpointVerified ? model.chatReadiness : "",
                                            icon: model.icon, dot: model.endpointVerified ? model.tint : nil) { openModel(model.id) }
                                    if model.id != listed.last?.id { Divider() }
                                }
                            }.font(.callout).settingsGroup()
                        }
                    }
                } else if !prefs && !services && !autopilotMatch {
                    PanelEmptyState(symbol: "magnifyingglass", title: "No matching settings",
                                    detail: "Try a shorter term such as “memory”, “models” or “connection”.") {
                        Button("Clear search") { search.text = "" }.buttonStyle(.bordered).controlSize(.small)
                    }.rowSurface()
                }
                if services {
                PanelSection("Local services", symbol: "wrench.and.screwdriver") {
                VStack(alignment: .leading, spacing: 0) {
                    ServiceRow("Roster app", status: rosterAppRow.status, icon: "macwindow", color: rosterAppRow.color) {
                        rosterAppUpdateDetails
                    }
                    Divider()
                    component(.server)
                    Divider()
                    let hasMLX = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/mlx-worker").path
                    let mlxReady = FileManager.default.isExecutableFile(atPath: hasMLX)
                    let showChecks = !term.isEmpty && matches("Component checks")
                    if !mlxReady || showChecks || (!term.isEmpty && matches("Native MLX worker")) {
                        ServiceRow("Native MLX worker", status: mlxReady ? "Ready" : "Not bundled", icon: "bolt.horizontal", color: mlxReady ? .green : .secondary) {
                            Text(mlxReady
                                 ? "Signed native mlx-swift worker is bundled for Apple Silicon MLX models."
                                 : "Optional native MLX worker is not bundled in this build. Run packaging/build-mlx-worker.sh to include it.")
                        }
                        Divider()
                    }
                    ServiceRow("Model connections", status: api.rawValue, icon: "cable.connector", color: api == .serving ? .green : api == .failed || api == .missingRuntime ? .red : .secondary, revealForSearch: !term.isEmpty && connectionMatch) {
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
                                    if let url, model.offersWorkerWebUI { Link("Open Web UI", destination: url) }
                                    Button("Restart server…") { restart(model.id) }
                                        .disabled(busy || model.needsSetup)
                                }.controlSize(.small)
                            }
                        }
                        Divider()
                        HStack(spacing: 8) {
                            Button(ompConnection.busy ? "Checking omp…" : "Set up omp plugin") { ompConnection.setUp(manual: true) }
                                .controlSize(.small).disabled(ompConnection.busy || !inventory.healthy)
                            Text("omp plugin: \(ompConnection.statusLabel)").font(.caption).foregroundStyle(.secondary)
                        }
                        if !ompConnection.busy && !ompConnection.message.isEmpty {
                            Text(ompConnection.message).textSelection(.enabled)
                        }
                        Divider()
                        OpenCodeConnectionRow(router: router, routerEnabled: unifiedRouter)
                        Divider()
                        RosterCLIConnectionRow()
                        Divider()
                        RoleAliasesEditor(models: models, changed: changed)
                    }
                    Divider()
                    if externalServers != "None detected" || (!term.isEmpty && matches("External llama.cpp servers")) {
                        ServiceRow("External llama.cpp servers", status: externalSummary, icon: "network", color: .secondary) {
                            Text(verbatim: externalServers).font(.caption.monospaced()).textSelection(.enabled)
                            Text("Servers under your account, managed outside this app. Roster won’t stop or restart them.")
                        }
                        Divider()
                    }
                    ForEach(LocalComponent.allCases, id: \.self) { item in
                        if item != .server && (inventory.result(for: item).state == .failed || showChecks || (!term.isEmpty && matches(item.title))) {
                            component(item)
                            Divider()
                        }
                    }
                    setting("Repair assistant", value: repairSession.ready ? "Ready" : "Not connected", icon: "stethoscope", action: repair)
                        .font(.callout)
                }.settingsGroup()
                }.id("local-services")
                }

            }.panelColumn().padding(16)
                .background {
                    Button("") { filterFocused = true }
                        .keyboardShortcut("f", modifiers: .command)
                        .hidden()
                }
    }

    private func automaticUpdatesRow(_ title: String) -> some View {
        SettingsSwitchRow(title, icon: "arrow.triangle.2.circlepath", isOn: Binding(
            get: { autoUpdates },
            set: {
                AutoUpdates.set($0, in: .standard, runtime: updates, app: appUpdates)
                installer.consider($0 ? appUpdates.availableBuild : nil)
            }
        ), detail: "Checks Roster and llama.cpp daily. Roster updates automatically when idle. llama.cpp updates are notifications only.")
        .foregroundStyle(.primary)
        .help("Roster restarts when idle to install verified app updates. Running models stay online.")
    }

    private var rosterAppUpdateDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            ReleaseDetails(updates: appUpdates, installedLabel: "Installed version", latestLabel: "Latest release",
                           format: { $0.description })
            if let status = installer.status {
                Label(status, systemImage: "arrow.down.circle")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Divider()
            automaticUpdatesRow("Auto updates")
        }
    }

    @ViewBuilder private func component(_ item: LocalComponent) -> some View {
        let check = inventory.result(for: item)
        let update = item == .server && check.state == .ready ? updates.availableBuild : nil
        let status = inventory.checking ? "Checking…" : update.map { "Update available · b\($0)" } ?? check.state.rawValue
        VStack(alignment: .leading, spacing: 0) {
            if item == .server {
                ServiceRow(item.title, status: status, icon: item.icon, color: update == nil ? check.state.color : .orange) {
                    automaticUpdatesRow("Automatic checks")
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

    private var rosterAppRow: (status: String, color: Color) {
        if let latest = appUpdates.availableBuild {
            return ("Update available · \(latest)", .orange)
        }
        if let installed = appUpdates.installed {
            if appUpdates.result.verified != nil && appUpdates.result.failure == nil {
                return ("Up to date · v\(installed)", .green)
            }
            return ("v\(installed)", .secondary)
        }
        return ("Unknown version", .secondary)
    }

    private var externalSummary: String {
        switch externalServers {
        case "None detected": return "None"
        case "Detection unavailable": return "Unavailable"
        case "Checking…": return "Checking…"
        default: return "Detected"
        }
    }
    private func setting(_ name: String, value: String, icon: String, dot: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(name)
                Spacer(minLength: 6)
                if let dot { StatusDot(color: dot, size: 6) }
                Text(value).foregroundStyle(.secondary).monospacedDigit()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
            }.padding(.vertical, 8).settingsRowHover()
        }.buttonStyle(.plain).accessibilityLabel("\(name): \(value)")
    }
}

private struct GlobalShortcutsRow: View {
    @ObservedObject private var hotkey = GlobalHotkey.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSwitchRow("Global shortcuts", icon: "command",
                              isOn: Binding(get: { hotkey.enabled }, set: hotkey.setEnabled))
                .help("Turn off both shortcuts without forgetting their keys.")
            if hotkey.enabled { choices.padding(.bottom, 8) }
        }
        .onDisappear { hotkey.cancelRecording() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in hotkey.cancelRecording() }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(GlobalHotkey.Action.allCases, id: \.self) { action in
                let shortcut = hotkey.shortcut(for: action)
                let label = shortcut?.label ?? "Off"
                let failure = hotkey.failures[action]
                let controls = HStack(spacing: 6) {
                    if hotkey.recording == action {
                        Text("Press keys…").foregroundStyle(.secondary)
                        Button("Cancel") { hotkey.cancelRecording() }
                            .accessibilityLabel("Cancel recording for \(action.title)")
                    } else {
                        Text(label).foregroundStyle(.secondary)
                        if shortcut == nil {
                            Button("Use \(action.suggestion.label)") { hotkey.apply(action.suggestion, to: action) }
                                .accessibilityLabel("Use \(action.suggestion.label) for \(action.title)")
                        }
                        Button("Record…") { hotkey.startRecording(action) }
                            .accessibilityLabel("Record global shortcut for \(action.title)")
                            .accessibilityValue(label)
                            .accessibilityHint("Press two modifiers and a typing key, or a modifier and Space. Escape cancels.")
                        if shortcut != nil || failure != nil {
                            Button("Clear") { hotkey.apply(nil, to: action) }
                                .accessibilityLabel("Clear shortcut for \(action.title)")
                        }
                    }
                }.controlSize(.small).fixedSize()
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        Text(action.title).fixedSize()
                        Spacer(minLength: 0)
                        controls
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(action.title)
                        controls
                    }
                }
                if let failure { Text(failure).font(.caption).foregroundStyle(.orange) }
            }
            if hotkey.recording != nil {
                Text("Press two modifiers and a letter, number or symbol, or press ⌃, ⌥ or ⌘ with Space. Esc cancels.")
                    .font(.caption)
            } else {
                if #available(macOS 26, *) {
                    if Bundle.main.url(forResource: "Metadata", withExtension: "appintents") != nil {
                        Text("In Spotlight (⌘Space), choose “Draft Question in Roster” to review before sending or “Ask Roster” for a direct answer.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Use Services → Open Quick Ask in Roster without selecting text. Native Spotlight actions require an Apple team-signed build.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text("Reading selected text by shortcut requires Accessibility. Without it, use Services → Ask Roster.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct UnifiedRouterRow: View {
    private final class CopyState: ObservableObject {
        @Published var copied = false
        @Published var editingPort = false
        @Published var portText = ""
        @Published var portError = ""
    }
    @StateObject private var copyState = CopyState()
    @Binding var enabled: Bool
    @ObservedObject var router: LocalModelRouter
    let changed: () -> Void

    private var help: String {
        let detail = enabled ? (router.running ? router.baseURLString : (router.lastError ?? "Starting router…")) : "Only accessible on this Mac."
        return "List installed models at one local API address. Browsing does not load a model; the first completion request can start it after a memory check. \(detail)"
    }

    private func applyPort() {
        let trimmed = copyState.portText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), (1024...65535).contains(value) else {
            copyState.portError = "Enter a port from 1024 to 65535."
            return
        }
        UserDefaults.standard.set(value, forKey: LocalModelRouter.portKey)
        copyState.portError = ""
        copyState.editingPort = false
        changed()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.branch").frame(width: 20).foregroundStyle(.secondary)
                    Text("Unified API router").lineLimit(1)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle()).onTapGesture { enabled.toggle() }.accessibilityHidden(true)
                if enabled {
                    StatusDot(color: router.running ? .green : .orange, size: 6)
                    Button(":\(router.port)") {
                        copyState.portText = "\(router.port)"
                        copyState.portError = ""
                        copyState.editingPort.toggle()
                    }
                    .buttonStyle(.borderless).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .help("Change unified router port")
                    if router.running {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(router.baseURLString, forType: .string)
                            copyState.copied = true
                        } label: {
                            Image(systemName: copyState.copied ? "checkmark" : "doc.on.doc")
                                .contentTransition(.symbolEffect(.replace))
                        }
                        .buttonStyle(.borderless).controlSize(.small)
                        .accessibilityLabel("Copy router URL").help("Copy \(router.baseURLString)")
                        .task(id: copyState.copied) {
                            guard copyState.copied else { return }
                            try? await Task.sleep(for: .seconds(1.5))
                            copyState.copied = false
                        }
                    }
                }
                Toggle("Unified API router", isOn: $enabled)
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).accessibilityHint(help)
            }.padding(.vertical, 8).settingsRowHover()
            if enabled && copyState.editingPort {
                HStack(spacing: 6) {
                    TextField("11435", text: $copyState.portText)
                        .textFieldStyle(.roundedBorder).frame(width: 76).font(.caption.monospacedDigit())
                        .onSubmit(applyPort)
                    Button("Apply", action: applyPort).buttonStyle(.borderedProminent)
                    if router.port != LocalModelRouter.defaultPort {
                        Button("Reset") {
                            UserDefaults.standard.removeObject(forKey: LocalModelRouter.portKey)
                            copyState.portError = ""
                            copyState.editingPort = false
                            changed()
                        }
                    }
                    Button("Cancel") { copyState.editingPort = false }
                }.controlSize(.small).padding(.leading, 28).padding(.bottom, 8)
                if !copyState.portError.isEmpty {
                    Text(copyState.portError).font(.caption).foregroundStyle(.orange).padding(.leading, 28).padding(.bottom, 8)
                }
            }
        }.help(help)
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
        }.font(.callout).padding(.vertical, 8).settingsRowHover()
    }
}

struct ServiceRow<Detail: View>: View {
    private final class Expansion: ObservableObject { @Published var open = false }
    @StateObject private var expansion = Expansion()
    let title: String, status: String, icon: String, color: Color?
    let revealForSearch: Bool
    @ViewBuilder let detail: () -> Detail

    init(_ title: String, status: String, icon: String, color: Color? = nil, revealForSearch: Bool = false, @ViewBuilder detail: @escaping () -> Detail) {
        self.title = title; self.status = status; self.icon = icon; self.color = color; self.detail = detail
        self.revealForSearch = revealForSearch
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { expansion.open.toggle() } label: {
                ServiceLabel(title: title, status: status, icon: icon, color: color, expanded: expansion.open)
            }.buttonStyle(.plain).accessibilityLabel("\(title): \(status)")
                .accessibilityValue(expansion.open ? "Expanded" : "Collapsed")
            if expansion.open {
                VStack(alignment: .leading, spacing: 6, content: detail)
                    .font(.caption).foregroundStyle(.secondary).padding(.leading, 28).padding(.top, 4).padding(.bottom, 10)
            }
        }.animation(.easeOut(duration: 0.15), value: expansion.open)
        .onChange(of: revealForSearch, initial: true) { _, reveal in
            if reveal { expansion.open = true }
        }
    }
}

private struct RosterCLIConnectionRow: View {
    private final class State: ObservableObject {
        @Published var status: RosterCLISetup.Status = .unavailable
        @Published var agents: [RosterCLISetup.DetectedAgent] = []
        @Published var inPath = true
        @Published var message = ""
    }
    @StateObject private var state = State()

    private func refresh() {
        state.status = RosterCLISetup.inspect()
        state.agents = RosterCLISetup.detectAgents()
        state.inPath = RosterCLISetup.localBinInPath()
    }

    private func install() {
        guard let target = RosterCLISetup.bundledScriptURL() else {
            state.message = RosterCLISetup.Failure.missingBundledScript.localizedDescription
            return
        }
        do {
            try RosterCLISetup.installLink(targetURL: target)
            state.message = "Linked ~/.local/bin/roster. Run `roster start claude` or `roster start codex`."
            refresh()
        } catch {
            state.message = error.localizedDescription
        }
    }

    private func remove() {
        do {
            try RosterCLISetup.removeLink()
            state.message = "Removed ~/.local/bin/roster link."
            refresh()
        } catch {
            state.message = error.localizedDescription
        }
    }

    var body: some View {
        let found = state.agents.filter { $0.path != nil }.map(\.name)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                switch state.status {
                case .linked:
                    Button("Remove CLI link", action: remove)
                    Text("roster CLI: Linked (~/.local/bin/roster)")
                case .notInstalled:
                    Button("Install roster CLI", action: install)
                    Text("roster CLI: Not linked")
                case .conflict(let url):
                    Text("roster CLI: Existing file at \(url.path)").foregroundStyle(.orange)
                case .unavailable:
                    Text("roster CLI: Open from ~/Applications/Roster.app to link")
                }
            }.controlSize(.small)
            if !found.isEmpty {
                Text("Detected CLIs: \(found.joined(separator: ", "))")
            }
            if case .linked = state.status {
                HStack(spacing: 6) {
                    Text("roster start claude --shield").font(.caption2.monospaced()).foregroundStyle(.primary)
                        .padding(.horizontal, 6).padding(.vertical, 3).codeWellSurface()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("roster start claude --shield", forType: .string)
                        state.message = "Copied `roster start claude --shield`."
                    }.controlSize(.mini)
                }
            }
            if case .linked = state.status, !state.inPath {
                Text("Add ~/.local/bin to PATH to run `roster` from any terminal.")
                    .foregroundStyle(.orange)
            }
            if !state.message.isEmpty {
                Text(state.message).textSelection(.enabled)
            }
        }
        .onAppear(perform: refresh)
    }
}

private struct RoleAliasesEditor: View {
    private final class State: ObservableObject {
        @Published var assignments: [ModelRole: String] = [:]
        @Published var feedback = ""
    }
    @StateObject private var state = State()
    let models: [PanelModel]
    let changed: () -> Void

    private var controlRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Models/LocalModels", isDirectory: true)
    }

    private func load() {
        var map: [ModelRole: String] = [:]
        for role in ModelRole.allCases {
            map[role] = ModelRole.read(role, controlRoot: controlRoot) ?? ""
        }
        state.assignments = map
    }

    private func update(_ role: ModelRole, to target: String) {
        do {
            try ModelRole.write(target.isEmpty ? nil : target, for: role, controlRoot: controlRoot)
            state.assignments[role] = target
            state.feedback = ""
            changed()
        } catch {
            state.feedback = error.localizedDescription
        }
    }

    var body: some View {
        let installed = models.filter { !$0.needsSetup && !$0.isDraftHelper }
        VStack(alignment: .leading, spacing: 6) {
            Text("Role aliases").fontWeight(.medium).foregroundStyle(.primary)
            Text("Pin installed models to stable router IDs (roster/code, roster/fast, roster/deep, roster/vision).")
            ForEach(ModelRole.allCases) { role in
                let candidates = role == .vision ? installed.filter(\.hasVision) : installed
                HStack(spacing: 8) {
                    Text(role.aliasID).font(.caption.monospaced()).foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    Picker(role.aliasID, selection: Binding(
                        get: { state.assignments[role] ?? "" },
                        set: { update(role, to: $0) }
                    )) {
                        Text("Unassigned").tag("")
                        if let id = state.assignments[role], !id.isEmpty, !candidates.contains(where: { $0.id == id }) {
                            Text("Unavailable").tag(id)
                        }
                        ForEach(candidates) { model in
                            Text(verbatim: model.name).tag(model.id)
                        }
                    }.labelsHidden().frame(maxWidth: 180, alignment: .trailing)
                }
            }
            if !state.feedback.isEmpty {
                Text(state.feedback).foregroundStyle(.orange)
            }
        }.controlSize(.small)
            .onAppear(perform: load)
    }
}

private struct AutopilotSettingsSection: View {
    @ObservedObject var router: LocalModelRouter
    @AppStorage(LocalModelRouter.cloudAnthropicModelKey) private var anthropicModel = CloudUpstream.anthropic.defaultModel
    @AppStorage(LocalModelRouter.cloudOpenAIModelKey) private var openAIModel = CloudUpstream.openai.defaultModel

    var body: some View {
        PanelSection("Autopilot & Hybrid Routing", symbol: "bolt.shield") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("Routing mode").font(.callout)
                    Spacer(minLength: 4)
                    AutopilotModePicker(selection: router.autopilotMode) { mode in
                        router.setAutopilotMode(mode)
                    }
                }
                Text(router.autopilotMode.subtitle)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if router.autopilotMode.usesCloud {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Cloud escalation targets").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Text("Anthropic").font(.caption).frame(width: 68, alignment: .leading)
                            TextField("claude-sonnet-4-6", text: $anthropicModel).textFieldStyle(.roundedBorder).font(.caption.monospaced())
                        }
                        HStack(spacing: 8) {
                            Text("OpenAI").font(.caption).frame(width: 68, alignment: .leading)
                            TextField("gpt-5", text: $openAIModel).textFieldStyle(.roundedBorder).font(.caption.monospaced())
                        }
                        Text("Optional session API keys (memory only, never saved). Claude Code and Codex also pass through your active session auth automatically.")
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Text("Anthropic key").font(.caption).frame(width: 82, alignment: .leading)
                            SecureField("Optional sk-ant-…", text: $router.anthropicSessionKey).textFieldStyle(.roundedBorder).font(.caption)
                        }
                        HStack(spacing: 8) {
                            Text("OpenAI key").font(.caption).frame(width: 82, alignment: .leading)
                            SecureField("Optional sk-…", text: $router.openAISessionKey).textFieldStyle(.roundedBorder).font(.caption)
                        }
                    }
                }
                if router.ledger.totalRequests > 0 {
                    Divider()
                    HStack(spacing: 8) {
                        Text("Weekly ledger: \(router.ledger.localRequests) local · \(router.ledger.cloudRequests) cloud · est. \(String(format: "$%.2f", router.ledger.estimatedSavedUSD)) saved")
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Button("Reset stats") { router.resetLedger() }.controlSize(.small)
                    }
                }
            }.padding(12).rowSurface()
        }
    }
}
