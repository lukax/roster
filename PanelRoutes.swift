import SwiftUI
import ServiceManagement

// App-owned destinations belong here, not in new windows or browser tabs.
enum PanelRoute: Equatable {
    case dashboard, settings, workspace, catalog, repair, activity
    case modelSettings(String)
    case chat(id: String, name: String, port: Int)
    case log(name: String, url: URL)
    var title: String {
        switch self {
        case .dashboard: return "Roster"
        case .settings: return "Settings"
        case .modelSettings: return "Model settings"
        case .workspace: return "Workspace"
        case .catalog: return "Add model"
        case .repair: return "Repair assistant"
        case .activity: return "Model activity"
        case .chat(_, let name, _): return name
        case .log(let name, _): return "Log · " + name
        }
    }
}
struct PanelNotice {
    let title: String, detail: String
    var button: String? = nil
    var action: (() -> Void)? = nil
    var copyReport: (() -> Void)? = nil
    var logURL: URL? = nil
}
struct ModelPanel: View {
    let route: PanelRoute, dashboard: Dashboard, guide: StarterGuide
    @ObservedObject private var inventory = ToolInventory.shared
    let focusLocalServices: Bool
    let catalog: CatalogModel, workspace: ChatSession?, localChat: ChatSession?
    let settingsOrigin: ChatSession.Mode?
    let settings: () -> SettingsStatus, changed: () -> Void
    let notice: PanelNotice?, banner: String?, back: () -> Void, confirm: () -> Void
    let expanded: Bool, size: CGSize
    let capsDirectory: URL
    let capsRestart: (String) -> Void
    let toggleSize: () -> Void, resize: (CGSize) -> Void, resizeCommit: () -> Void
    let webLocation: (ChatSession) async throws -> URL, webFailure: (String) -> Void
    let shareFolder: (String, String) -> Void
    let openActivity: () -> Void
    let lastControlFailure: PanelNotice?
    let review: (PanelNotice) -> Void
    @ViewBuilder private var setupAttention: some View {
        if inventory.hasChecked {
            if let component = LocalComponent.allCases.first(where: { inventory.result(for: $0).state != .ready }) {
                let check = inventory.result(for: component)
                attention("\(component.title) needs attention", action: "Review") {
                    review(PanelNotice(title: component.title, detail: check.detail + "\n\n" + ToolInventory.restoreAdvice,
                                       button: "Check again", action: inventory.check, copyReport: {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(inventory.report, forType: .string)
                    }))
                }
            } else if settings().login == "Needs approval" {
                attention("Open at login needs macOS approval", action: "Review") {
                    SMAppService.openSystemSettingsLoginItems()
                }
            } else if let model = dashboard.models.first(where: { $0.failed || $0.unavailable }) {
                attention("\(model.name): \(model.caption)", action: "Model settings") {
                    dashboard.act(.modelSettings(model.id))
                }
            } else if dashboard.models.allSatisfy(\.needsSetup) {
                attention("Install or import a model to start chatting", action: "Add model") {
                    dashboard.act(.addModel)
                }
            } else if let model = dashboard.models.first(where: { $0.needsSetup && $0.id.hasPrefix("hub-") }) {
                attention("\(model.name): model files are unavailable", action: "Model settings") {
                    dashboard.act(.modelSettings(model.id))
                }
            }
        }
    }

    private func attention(_ message: String, action: String, perform: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            Text(verbatim: message).font(.callout)
            Spacer(minLength: 4)
            Button(action, action: perform).controlSize(.small)
        }.padding(.horizontal, 12).padding(.vertical, 6)
    }
    private var width: CGFloat { size.width }
    private var height: CGFloat { size.height }
    private var headerChat: ChatSession? {
        switch route {
        case .chat: return localChat
        case .workspace: return workspace
        default: return nil
        }
    }
    private var chatModel: PanelModel? {
        let id: String
        switch route {
        case .chat(let modelID, _, _): id = modelID
        case .workspace:
            guard let workspace else { return nil }
            id = workspace.modelID
        default: return nil
        }
        return dashboard.models.first { $0.id == id }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if notice != nil || route != .dashboard {
                    Button(action: back) { Label("Back", systemImage: "chevron.backward") }
                        .buttonStyle(.bordered).keyboardShortcut("[", modifiers: .command)
                }
                if route == .dashboard {
                    Label(route.title, systemImage: "square.grid.2x2.fill").font(.headline)
                        .foregroundStyle(.primary)
                    Text("\(dashboard.models.count) in library · \(dashboard.models.filter(\.running).count) serving")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                else if notice == nil, case .chat(let id, let name, _) = route {
                    Menu {
                        ForEach(dashboard.models) { model in
                            Button {
                                dashboard.act(.selectChat(model.id))
                            } label: {
                                if model.id == id { Label(model.name, systemImage: "checkmark") }
                                else { Text("\(model.name) · \(model.endpointVerified ? model.chatReadiness : model.caption)") }
                            }.disabled(dashboard.busy || (!model.endpointVerified && !model.stopped))
                        }
                        if let i = dashboard.models.firstIndex(where: { $0.id == id && $0.endpointVerified }) {
                            Divider()
                            Button { dashboard.act(.copy(i)) } label: { Label("Copy API base URL", systemImage: "doc.on.doc") }
                            Button { dashboard.act(.workspace(i)) } label: {
                                if !WorkspaceFolder.accessEnabled {
                                    Label("Workspace folder access is off in Settings", systemImage: "folder")
                                } else if workspace?.modelID == id {
                                    Label("Return to Workspace", systemImage: "folder")
                                } else if let path = dashboard.models[i].sharedFolderPath {
                                    Label("Open Workspace: Read \(URL(fileURLWithPath: path).lastPathComponent) and propose new files for review", systemImage: "folder")
                                } else {
                                    Label("Open Workspace: Choose a folder to read…", systemImage: "folder.badge.plus")
                                }
                            }.disabled(!WorkspaceFolder.accessEnabled)
                        }
                    } label: {
                        Text(verbatim: chatModel?.name ?? name).font(.headline).lineLimit(1).truncationMode(.middle)
                    }
                    .menuStyle(.borderlessButton).help("Switch model · \(name)")
                    .accessibilityLabel("Active model: \(name)")
                }
                else { Text(route.title).font(.headline).lineLimit(1).truncationMode(.middle) }
                if notice == nil, let model = chatModel {
                    Text(verbatim: model.chatReadiness).font(.caption.weight(.medium)).fixedSize()
                        .foregroundStyle(model.tint)
                        .accessibilityLabel("Chat status: \(model.chatReadiness)")
                        .help(model.caption)
                }
                Spacer()
                if notice == nil, let chat = headerChat {
                    Menu {
                        if case .chat(_, _, let port) = route { conversationActions(chat, port: port) }
                        Button { dashboard.act(.modelSettings(chat.modelID)) } label: {
                            Label("Model settings…", systemImage: "gearshape")
                        }
                        Divider()
                        Button(role: .destructive) { dashboard.act(.stop(chat.modelID)) } label: {
                            Label("Stop model…", systemImage: "stop.fill")
                        }.disabled(dashboard.busy)
                    } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .frame(width: 26, height: 24).contentShape(Rectangle())
                    .help("More chat actions").accessibilityLabel("More chat actions")
                }
                Button(action: toggleSize) {
                    Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }.frame(width: 26, height: 24).contentShape(Rectangle())
                    .help(expanded ? "Restore compact size" : "Expand panel")
                    .accessibilityLabel(expanded ? "Restore compact size" : "Expand panel")
            }.buttonStyle(.borderless).padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            if let notice {
                VStack(alignment: .leading, spacing: 0) {
                    if let url = notice.logURL {
                        Text(notice.title).font(.headline).accessibilityAddTraits(.isHeader)
                            .padding(.horizontal, 12).padding(.top, 8)
                        PanelLog(url: url).id(url)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(notice.title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                                Text(notice.detail).textSelection(.enabled)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                        }
                    }
                    Divider()
                    HStack {
                        if let copy = notice.copyReport { Button("Copy report", action: copy) }
                        Spacer()
                        Button(notice.button == nil ? "Done" : "Cancel", action: back).keyboardShortcut(.cancelAction)
                        if let button = notice.button { Button(button, action: confirm).buttonStyle(.borderedProminent) }
                    }.padding(12)
                }
            } else {
                if route == .dashboard || route == .settings { setupAttention }
                switch route {
                case .dashboard: dashboard
                case .modelSettings(let id):
                    if let i = dashboard.models.firstIndex(where: { $0.id == id }) {
                        modelSettings(dashboard.models[i], index: i).id(id)
                    } else { Text("This model is no longer in the library.").padding() }
                case .settings:
                    ScrollViewReader { scroll in
                        ScrollView { guide }
                            .task(id: focusLocalServices) {
                                if focusLocalServices { scroll.scrollTo("local-services", anchor: .top) }
                            }
                    }
                case .repair: ScrollView { RepairAssistant(models: dashboard.models, settings: settings(), busy: dashboard.busy, restart: guide.restart, review: review).padding(14) }
                case .activity:
                    if let lastControlFailure {
                        Button("Last failure report") { review(lastControlFailure) }
                            .frame(maxWidth: .infinity, alignment: .trailing).padding(8)
                    }
                    ActivityLogView()
                case .workspace: if let workspace { NativeChatView(chat: workspace) }
                case .catalog:
                    let recommendations = RecommendedModels(setup: guide.setup, settings: guide.settings) { repo, file in
                        catalog.select(repo); catalog.filter = file
                    }
                    CatalogBrowser(model: catalog, budget: { recommendations.budgetGiB }, recommendations: recommendations)
                        .disabled(!ToolInventory.shared.healthy || ToolInventory.shared.checking)
                case .chat(let id, _, _):
                    if let localChat { NativeChatView(chat: localChat) }
                    else {
                        VStack(spacing: 10) {
                            Text(chatModel?.stopped == true ? "The model is stopped." : "Chat is disconnected.")
                            if let model = chatModel, model.endpointVerified || model.stopped {
                                Button(model.endpointVerified ? "Reconnect chat" : "Start model") { dashboard.act(.selectChat(id)) }
                                    .disabled(dashboard.busy)
                            }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                case .log(_, let url): PanelLog(url: url)
                }
            }
            if route != .activity && headerChat == nil {
                Divider()
                ActivityStatusView(open: openActivity)
            }
        }.frame(width: width, height: height, alignment: .top)
        // Transient status (a copied URL) floats over the content; it never
        // replaces the transcript or a confirmation panel.
        .overlay(alignment: .bottom) {
            if let banner {
                Text(verbatim: banner).font(.callout).lineLimit(1)
                    .padding(.horizontal, 16).padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .overlay { Capsule().strokeBorder(Color.accentColor.opacity(0.35)) }
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .accessibilityLabel(banner)
            }
        }
        .animation(.spring(duration: 0.25), value: banner)
        .overlay(alignment: .bottomTrailing) { ResizeGrip(size: size, onChange: resize, onEnded: resizeCommit) }
    }

    private func serverAction(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 26, height: 24).contentShape(Rectangle())
        }.buttonStyle(.borderless).help(title).accessibilityLabel(title)
    }

    private func modelSettings(_ model: PanelModel, index: Int) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    IconTile(symbol: model.icon, color: model.tint, size: 42)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.name).font(.title3.weight(.semibold)).textSelection(.enabled)
                        Text(model.running ? "Serving" : model.caption).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                toolAccess(model)
                VStack(alignment: .leading, spacing: 0) {
                    let registered = PanelModel.registered(model.state)
                    HStack(spacing: 8) {
                        Image(systemName: "server.rack").frame(width: 20).foregroundStyle(.secondary)
                        if model.endpointVerified {
                            Button { dashboard.act(.copy(index)) } label: {
                                Text(verbatim: "http://127.0.0.1:\(model.port)/v1")
                                    .font(.callout.monospaced()).lineLimit(1)
                            }.buttonStyle(.plain).help("Copy API URL")
                        } else {
                            Text("Server · \(model.chatReadiness)").font(.callout)
                        }
                        Spacer(minLength: 4)
                        if model.stopped && model.decision == "blocked" {
                            serverAction("Why can’t this model start?", "exclamationmark.triangle") { dashboard.act(.explain(index)) }
                        } else if registered && !model.needsSetup {
                            serverAction("Restart model…", "arrow.clockwise") { dashboard.act(.restart(model.id)) }.disabled(dashboard.busy)
                        }
                        Toggle("Run model", isOn: Binding(get: { registered }, set: { enable in
                            dashboard.act(enable ? .confirmStart(model.id) : .stop(model.id))
                        }))
                        .labelsHidden().toggleStyle(.switch)
                        .disabled(dashboard.busy || (!registered && !model.canRequestStart))
                    }.controlSize(.small).padding(.vertical, 8)
                    Divider()
                    ServiceRow("Display alias", status: model.name == model.originalName ? "Default" : model.name, icon: "pencil") {
                        ModelAliasEditor(model: model, changed: changed)
                    }
                    Divider()
                    ModelPortEditor(model: model) { dashboard.act(.setPort(model.id, $0)) }
                        .disabled(dashboard.busy || model.needsSetup || (!model.stopped && !PanelModel.registered(model.state)))
                    Divider()
                    ServiceRow("GGUF file", status: model.weightsPath == nil ? "Unknown location" : "Location and source", icon: "doc") {
                        if let path = model.weightsPath {
                            Text(verbatim: path).font(.caption.monospaced()).textSelection(.enabled)
                        } else {
                            Text("No model file is recorded.").font(.caption)
                        }
                        if let source = model.source {
                            Text(verbatim: source.label).font(.caption).textSelection(.enabled)
                            Button("Copy source URL") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(source.url.absoluteString, forType: .string)
                            }
                        }
                    }
                    Divider()
                    ServiceRow("Workspace folder", status: WorkspaceFolder.accessEnabled ? (model.sharedFolderPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Not configured") : "Off in Settings", icon: "folder") {
                        FolderSetting(model: model, save: { shareFolder(model.id, $0) }, revoke: { dashboard.act(.revokeFolder(model.id)) })
                    }
                    Divider()
                    ServiceRow("Advanced", status: "API capabilities", icon: "slider.horizontal.3") {
                        Text("Overrides change what the server advertises to API clients. They do not grant chat access to files or the network.")
                        if model.running { ReportedCapabilities(port: model.port) }
                        PanelPreferences(kind: .modelCaps, current: settings, changed: changed, capsDirectory: capsDirectory,
                                         model: model, restartModel: capsRestart)
                    }
                }.padding(.horizontal, 12).padding(.vertical, 3).rowSurface()
                if let url = model.logURL {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Logs").font(.headline)
                        PanelLog(url: url).frame(height: 240).rowSurface()
                    }
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func toolAccess(_ model: PanelModel) -> some View {
        let title: String, fetch: String, read: String, create: String
        switch model.endpointVerified ? settingsOrigin : nil {
        case .general:
            title = "General chat"
            fetch = "Public HTTPS only"
            read = "Workspace only"
            create = "Workspace only"
        case .workspace:
            title = "This Workspace"
            if let workspace, workspace.modelID == model.id, let folder = workspace.folder {
                fetch = "Public HTTPS only"
                read = folder.name
                create = workspace.allowsFileCreation ? "Approval for each file" : "Off · enable in Workspace"
            } else {
                fetch = "Choose a folder first"
                read = "No accessible folder"
                create = "Off"
            }
        case nil:
            title = model.endpointVerified ? "By chat type" : "When running"
            fetch = "Public HTTPS only"
            read = model.sharedFolderPath.map { "Workspace · " + URL(fileURLWithPath: $0).lastPathComponent } ?? "Workspace only"
            create = model.sharedFolderPath == nil ? "Choose a Workspace folder first" : "Open Workspace · review each file"
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Chat tool access").font(.headline)
                Spacer()
                Text(title).font(.caption).foregroundStyle(.secondary)
            }
            LabeledContent("Fetch public URLs", value: fetch)
            LabeledContent("Read Workspace files", value: WorkspaceFolder.accessEnabled ? read : "Off in Settings")
            LabeledContent("Request a new file", value: WorkspaceFolder.accessEnabled ? create : "Off in Settings")
            if WorkspaceFolder.accessEnabled && (!model.endpointVerified || settingsOrigin != .general) {
                Text("Each new .txt or .md file needs your approval. Workspace can’t overwrite existing files or run commands.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.font(.callout).padding(12).rowSurface()
    }

    @ViewBuilder private func conversationActions(_ chat: ChatSession, port: Int) -> some View {
        Button("New chat…") {
            review(PanelNotice(title: "Start a new conversation?", detail: "This clears the open chat and its draft, stops any reply, and disconnects browser access. Saved history is kept.", button: "New chat", action: { chat.clear() }))
        }
        Menu("History") {
            Button("Resume saved conversation…") {
                review(PanelNotice(title: "Resume saved conversation?", detail: "If saved turns are available, they will replace this chat and its draft.", button: "Resume", action: {
                    Task { @MainActor in
                        if await chat.resumeHistory() == 0 { chat.appendNotice("No saved conversation for this model.") }
                    }
                }))
            }
            Button("Clear saved conversation…", role: .destructive) {
                review(PanelNotice(title: "Clear saved conversation?", detail: "This deletes saved turns for \(chat.modelName). The open chat is not cleared.", button: "Clear history", action: { chat.clearHistory() }))
            }
        }
        Divider()
        Button("Open model’s Web chat") {
            if let url = URL(string: "http://127.0.0.1:\(port)/"), NSWorkspace.shared.open(url) {
                ModelActivity.shared.record("Opened the local Web UI.", model: chat.modelName)
            } else {
                ModelActivity.shared.record("Could not open the local Web UI.", model: chat.modelName, error: true)
                webFailure("Your default browser could not open the model’s Web UI.")
            }
        }
        Button("Continue this conversation in the browser") {
            Task { @MainActor in
                do {
                    let url = try await webLocation(chat)
                    guard NSWorkspace.shared.open(url) else { throw URLError(.cannotOpenFile) }
                    ModelActivity.shared.record("Opened browser continuation.", model: chat.modelName)
                } catch {
                    ModelActivity.shared.record("Could not open browser continuation.", model: chat.modelName, error: true)
                    webFailure(error.localizedDescription)
                }
            }
        }
        Divider()
    }
}

// Tucked corner resize grip: drag to grow or shrink the panel. The size persists
// across navigation; only the Expand/Restore toggle or the grip changes it.
private struct ResizeGrip: View {
    private final class GripStart: ObservableObject { @Published var value: CGSize? }
    let size: CGSize
    let onChange: (CGSize) -> Void
    let onEnded: () -> Void
    @StateObject private var start = GripStart()

    var body: some View {
        Color.clear
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
            .help("Drag to resize the panel")
            .accessibilityLabel("Resize panel")
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { value in
                    if start.value == nil { start.value = size }
                    if let base = start.value {
                        onChange(CGSize(width: base.width + value.translation.width,
                                        height: base.height + value.translation.height))
                    }
                }
                .onEnded { _ in start.value = nil; onEnded() })
    }
}

private struct PanelLog: View {
    let url: URL
    private final class Tail: ObservableObject {
        @Published var text = "Loading…"
        @Published var copied = false
        @Published var filter = ""
        @Published var follow = true
    }
    @StateObject private var tail = Tail()
    private static let errorMarkers = ["error", "fail", "fatal", "panic", "abort", "exception", "assert", "unusable"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                PanelSearchField(text: $tail.filter).help("Filter log lines")
                Toggle("Follow", isOn: $tail.follow).toggleStyle(.button).controlSize(.small)
                    .help("Keep the newest matching log line visible. Turn off to read earlier lines.")
                Button(tail.copied ? "Copied" : "Copy") {
                    guard !tail.copied, !tail.text.isEmpty else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(displayLog(), forType: .string)
                    tail.copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        tail.copied = false
                    }
                }.controlSize(.small).disabled(displayLog().isEmpty || tail.text == "Loading…")
                    .accessibilityLabel("Copy the shown log to the clipboard")
            }.padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    let lines = tail.text.split(separator: "\n", omittingEmptySubsequences: false)
                    if tail.text.isEmpty {
                        Text("Waiting for the first log entry…").foregroundStyle(.secondary)
                    } else if tail.filter.isEmpty {
                        ForEach(lines.indices, id: \.self) { i in
                            Text(verbatim: String(lines[i])).font(.caption.monospaced())
                                .foregroundStyle(Self.isErrorLine(lines[i]) ? Color.orange : Color.primary)
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        let matches = lines.indices.filter { lines[$0].localizedCaseInsensitiveContains(tail.filter) }
                        if matches.isEmpty {
                            Text("No matching lines").font(.caption).foregroundStyle(.secondary).padding(.vertical, 8)
                        } else {
                            ForEach(matches, id: \.self) { i in
                                Text(verbatim: String(lines[i])).font(.caption.monospaced())
                                    .foregroundStyle(Self.isErrorLine(lines[i]) ? Color.orange : Color.primary)
                                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    Color.clear.frame(height: 1).id("log-bottom")
                }.padding()
            }
            .onChange(of: tail.text, initial: true) { _, _ in if tail.follow { proxy.scrollTo("log-bottom", anchor: .bottom) } }
            .onChange(of: tail.filter) { _, _ in if tail.follow { proxy.scrollTo("log-bottom", anchor: .bottom) } }
            .onChange(of: tail.follow) { _, follow in if follow { proxy.scrollTo("log-bottom", anchor: .bottom) } }
            }
            .task(id: url) {
                while !Task.isCancelled {
                    tail.text = await Task.detached { [url] in
                        do {
                            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? file.close() }
                            var info = stat()
                            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return "The model log is not a regular file." }
                            let end = try file.seekToEnd(), length = min(end, 32_768)
                            try file.seek(toOffset: end - length)
                            return String(decoding: try file.read(upToCount: Int(length)) ?? Data(), as: UTF8.self)
                        } catch { return error.localizedDescription }
                    }.value
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                }
            }
            Divider()
            Label("Live log · last 32 KiB · updates every 3 seconds", systemImage: "waveform")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 8)
        }
    }

    private func displayLog() -> String {
        guard !tail.filter.isEmpty else { return tail.text }
        return tail.text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.localizedCaseInsensitiveContains(tail.filter) }
            .joined(separator: "\n")
    }

    private static func isErrorLine(_ line: Substring) -> Bool {
        let lower = line.lowercased()
        return errorMarkers.contains { lower.contains($0) }
    }
}

private struct ModelPortEditor: View {
    private final class Draft: ObservableObject {
        @Published var automatic = true
        @Published var number = ""
    }
    @StateObject private var draft = Draft()
    let model: PanelModel
    let apply: (Int?) -> Void

    private var port: Int? {
        guard draft.number.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(draft.number), (1024...65535).contains(value) else { return nil }
        return value
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "network").frame(width: 20).foregroundStyle(.secondary)
                Text("Auto port").font(.callout)
                Spacer()
                if !draft.automatic {
                    TextField("1024–65535", text: $draft.number)
                        .frame(width: 88).accessibilityLabel("Custom port")
                }
                Toggle("Auto port", isOn: $draft.automatic).labelsHidden().toggleStyle(.switch)
            }
            if draft.automatic != (model.portMode == "auto") || (!draft.automatic && draft.number != model.portMode) {
                if !draft.automatic && port == nil { Text("Use 1024–65535.").font(.caption).foregroundStyle(.secondary) }
                HStack {
                    Spacer()
                    Button("Cancel", action: reset)
                    Button(PanelModel.registered(model.state) ? "Restart to apply…" : "Save") {
                        let selection = draft.automatic ? nil : port
                        reset()
                        apply(selection)
                    }.disabled(!draft.automatic && port == nil)
                }
            }
        }.controlSize(.small).padding(.vertical, 8)
            .onAppear(perform: reset).onChange(of: model.portMode) { _, _ in reset() }
    }
    private func reset() {
        draft.automatic = model.portMode == "auto"
        draft.number = draft.automatic ? (model.port > 0 ? String(model.port) : "") : model.portMode
    }
}

private struct ModelAliasEditor: View {
    private final class Draft: ObservableObject { @Published var text = "" }
    @StateObject private var draft = Draft()
    let model: PanelModel
    let changed: () -> Void
    private var original: String { model.originalName ?? model.name }
    private var alias: String { draft.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func save() {
        let key = PanelModel.aliasKey(model.id)
        if alias.isEmpty || alias == original { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(alias, forKey: key) }
        changed()
    }
    var body: some View {
        HStack {
            TextField(original, text: $draft.text).accessibilityLabel("Display alias").onSubmit(save)
            Button("Save", action: save).disabled((alias.isEmpty ? original : alias) == model.name)
        }.help("Clear the alias to restore the original model name.")
            .onAppear { draft.text = model.name == original ? "" : model.name }
    }
}

private struct FolderSetting: View {
    private final class Draft: ObservableObject { @Published var path = "" }
    @StateObject private var draft = Draft()
    let model: PanelModel, save: (String) -> Void, revoke: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: model.sharedFolderPath ?? "No shared folder").font(.caption).textSelection(.enabled)
            TextField("Existing folder path", text: $draft.path).disabled(!WorkspaceFolder.accessEnabled)
            HStack {
                Button("Share folder…") { save(draft.path) }.disabled(!WorkspaceFolder.accessEnabled || draft.path.isEmpty)
                Button("Use default…") { save(WorkspaceFolder.sharedURL.path) }.disabled(!WorkspaceFolder.accessEnabled)
                Button("Revoke…", action: revoke).disabled(model.sharedFolderPath == nil)
            }.controlSize(.small)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
