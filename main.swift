// Native menu bar controls for local launchd-managed model servers.
import AppKit
import SwiftUI
import ServiceManagement

private let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Models")
private struct LocalModel: Equatable {
    let id: String, name: String
    var source: (label: String, url: URL)? = nil
    var port: Int
    var needsSetup = false
    var plan = ""
    static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.name == b.name && a.port == b.port && a.needsSetup == b.needsSetup && a.plan == b.plan && a.source?.url == b.source?.url
    }
    // Hugging Face repository, revision and entry file for the source link under each alias.
    static func reference(repo: String, revision: String, file: String) -> (label: String, url: URL)? {
        URL(string: "https://huggingface.co/\(repo)/blob/\(revision)/\(file)").map { ("\(repo) · \((file as NSString).lastPathComponent)", $0) }
    }
    static func library() -> [Self] {
        var result = StarterModel.defaults.map { model in
            Self(id: model.id, name: model.name, source: model.artifacts.first.flatMap { reference(repo: model.repo, revision: model.revision, file: $0.file) },
                 port: model.id == "qwen" ? 8089 : 8088, needsSetup: !model.installed(in: root))
        }
        let dir = root.appendingPathComponent("LocalModels/installed")
        struct Entry: Decodable { let name: String; let path: String? }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for file in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let data = try? Data(contentsOf: file), let entry = try? JSONDecoder().decode(Entry.self, from: data) else { continue }
            let key = file.deletingPathExtension().lastPathComponent
            guard let hash = Int(key.prefix(4), radix: 16) else { continue }
            // Show the weights' file name; the repository and revision stay in the registry record.
            let stem = entry.path.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
            // Drop shard numbering and the quantization tag (for example -UD-Q6_K, -IQ2_M, -BF16).
            let name = stem.map { $0.replacingOccurrences(of: #"-[0-9]+-of-[0-9]+$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(-UD)?-(I?Q[0-9][A-Z0-9_]*|B?F16|F32)$"#, with: "", options: [.regularExpression, .caseInsensitive]) } ?? entry.name
            // Registry paths are ~/Models/Hub/<owner>/<repo>/<revision>/<file>.
            let parts = entry.path.map { $0.components(separatedBy: "/") } ?? []
            let hub = parts.lastIndex(of: "Hub").flatMap { i in parts.count > i + 4 ? i : nil }
            let source = hub.flatMap { reference(repo: parts[$0 + 1] + "/" + parts[$0 + 2], revision: parts[$0 + 3], file: parts[($0 + 4)...].joined(separator: "/")) }
            result.append(Self(id: "hub-" + key, name: name, source: source, port: 8091 + hash % 20000))
        }
        return result
    }
}
private func control(_ verb: String, _ model: LocalModel) -> (Bool, String) {
    let task = Process(), pipe = Pipe()
    task.executableURL = Bundle.main.resourceURL?.appendingPathComponent("scripts/models.sh")
    task.arguments = [verb, model.id]
    task.environment = ProcessInfo.processInfo.environment.merging(["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]) { _, new in new }
    task.standardInput = FileHandle.nullDevice; task.standardOutput = pipe
    // Endpoint and plan stdout are protocols. Never parse a diagnostic as a port or decision.
    task.standardError = (verb == "endpoint" || verb == "plan") ? FileHandle.standardError : pipe.fileHandleForWriting
    do { try task.run() } catch { return (false, error.localizedDescription) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile(); task.waitUntilExit()
    return (task.terminationStatus == 0, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

@MainActor
final class Controls: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let panel = NSPopover()
    private var host: NSHostingController<ModelPanel>?
    private lazy var catalog = CatalogModel(onInstall: { [weak self] in self?.refresh() })
    private lazy var setup = StarterSetup(root: root, onInstall: { [weak self] in self?.refresh() })
    private var path: [PanelRoute] = [.dashboard]
    private var route: PanelRoute { path.last ?? .dashboard }
    private var notice: PanelNotice?
    private var preferredModel: String?
    private typealias Session = (id: String, port: Int, chat: ChatSession)
    private var conversations = [String: Session]()
    private let sharedWebChat = SharedWebChat()
    private enum ChatLanding { case firstReady, model(String) }
    private var landing: ChatLanding?
    private let pasteboard: NSPasteboard
    init(pasteboard: NSPasteboard) { self.pasteboard = pasteboard; super.init() }
    private var expanded = UserDefaults.standard.bool(forKey: "panelExpanded")
    private var workspace: Session?
    private var models = [LocalModel](), states = [String]()
    private var busy = false, refreshing = false
    private var activeIndex: Int? {
        models.indices.first { models[$0].id == preferredModel && states[$0] == "ready" } ?? states.firstIndex(of: "ready")
    }
    private static func readSettings() -> SettingsStatus {
        let login: String
        switch SMAppService.mainApp.status {
        case .enabled: login = "On"
        case .notRegistered: login = "Off"
        case .requiresApproval: login = "Needs approval"
        default: login = "Unavailable"
        }
        var mb: UInt64 = 0, size = MemoryLayout<UInt64>.size
        let ok = sysctlbyname("iogpu.wired_limit_mb", &mb, &size, nil, 0) == 0
        return SettingsStatus(login: login, wiredMB: ok ? mb : nil)
    }
    private var settings = Controls.readSettings()
    private let queue = DispatchQueue(label: "local.models.control")
    @MainActor func applicationDidFinishLaunching(_ note: Notification) {
        item.button?.image = NSImage(systemSymbolName: "cpu", accessibilityDescription: "Local Models")
        item.button?.imagePosition = .imageLeading
        item.button?.target = self; item.button?.action = #selector(showPanel)
        panel.delegate = self; panel.behavior = .transient; render(); refresh()
        let timer = Timer(timeInterval: 8, target: self, selector: #selector(refresh), userInfo: nil, repeats: true); RunLoop.main.add(timer, forMode: .common)
        let first = !UserDefaults.standard.bool(forKey: "didCheckStarterModels")
        let arguments = CommandLine.arguments
        if arguments.contains("--browse") { navigate(.catalog) }
        else if arguments.contains("--setup") { navigate(.settings) }
        else if arguments.contains("--panel") { showPanel() }
        else if first && (!StarterSetup.hasRuntime || StarterModel.defaults.contains { !$0.installed(in: root) }) { navigate(.settings) }
        UserDefaults.standard.set(true, forKey: "didCheckStarterModels")
    }
    func applicationWillTerminate(_ notification: Notification) { Downloads.shared.save() }
    @objc private func browse() { navigate(.catalog) }
    private func navigate(_ page: PanelRoute) {
        landing = nil
        notice = nil
        if route != page { path.append(page) }
        if panel.isShown { render() } else { presentPanel() }
    }
    private func back() {
        landing = nil
        if notice != nil { notice = nil }
        else if route == .catalog && catalog.confirming { catalog.confirming = false }
        else if route == .catalog && catalog.repo != nil { catalog.select(nil) }
        else if route == .workspace && workspace?.chat.browsing != nil { workspace?.chat.finishBrowsing(grant: false) }
        else if route == .settings && setup.pending != nil { setup.cancelReview() }
        else if path.count > 1 {
            if route == .workspace { workspace?.chat.stopInteraction() }
            if route == .settings { setup.cancelReview() }
            path.removeLast()
        }
        render()
    }
    func popoverDidClose(_ notification: Notification) {
        if route == .workspace { workspace?.chat.stopInteraction() }
    }
    @objc private func showPanel() {
        if panel.isShown { panel.performClose(nil); return }
        if landing == nil { landing = .firstReady }
        path = [.dashboard]
        presentPanel()
    }
    private func presentPanel() {
        guard let button = item.button else { return }
        settings = Self.readSettings(); render(); refresh()
        NSApp.activate()
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }
    private func render() {
        // Resolve navigation only from a verified ready endpoint.
        for (id, session) in conversations where !models.indices.contains(where: { models[$0].id == id && models[$0].port == session.port && states[$0] == "ready" }) {
            session.chat.invalidate(); conversations.removeValue(forKey: id)
        }
        if case .chat(let id, _, _) = route, conversations[id] == nil { path = [.dashboard] }
        if notice == nil, let landing {
            let target: Int?
            switch landing {
            case .firstReady: target = activeIndex
            case .model(let id): target = models.indices.first { models[$0].id == id && states[$0] == "ready" }
            }
            if let target {
                self.landing = nil
                let m = models[target]
                preferredModel = m.id
                if conversations[m.id] == nil { conversations[m.id] = (m.id, m.port, ChatSession(port: m.port, modelID: m.id, modelName: m.name, mode: .general)) }
                path = [.dashboard, .chat(id: m.id, name: m.name, port: m.port)]
            }
        }
        let active = activeIndex.map { models[$0] }
        let failed = states.contains { $0.hasPrefix("not running") }
        let waiting = states.isEmpty || states.contains { $0 != "stopped" && !$0.hasPrefix("not running") }
        let label = active.map { "Serving " + $0.name } ?? (waiting ? "Checking model readiness" : failed ? "Model launch failed" : "No model running")
        let color: NSColor = active != nil ? .systemGreen : waiting ? .systemOrange : .systemRed
        item.button?.attributedTitle = NSAttributedString(string: "●", attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 11)])
        item.button?.toolTip = label; item.button?.setAccessibilityLabel("Local Models: " + label)
        let rows = zip(models, states).map { PanelModel(id: $0.0.id, name: $0.0.name, state: $0.1, port: $0.0.port, needsSetup: $0.0.needsSetup, plan: $0.0.plan, sharedFolderPath: WorkspaceFolder.savedPath(modelID: $0.0.id), source: $0.0.source) }
        let dashboard = Dashboard(models: rows, busy: busy, settings: settings) { [weak self] action in self?.perform(action) }
        let guide = StarterGuide(setup: setup, models: rows, settings: Self.readSettings, memory: { [weak self] in self?.navigate(.memory) }, login: { [weak self] in self?.navigate(.login) }, browse: { [weak self] in self?.browse() }, quit: { NSApp.terminate(nil) })
        let screen = item.button?.window?.screen ?? NSScreen.main
        let content = ModelPanel(route: route, dashboard: dashboard, guide: guide, catalog: catalog, workspace: workspace?.chat, localChat: active.flatMap { conversations[$0.id]?.chat }, settings: Self.readSettings, changed: { [weak self] in self?.settings = Self.readSettings(); self?.render() }, notice: notice, back: { [weak self] in self?.back() }, confirm: { [weak self] in
            let action = self?.notice?.action; self?.notice = nil; action?(); self?.render()
        }, expanded: expanded, available: screen?.visibleFrame.size ?? CGSize(width: 1024, height: 768), toggleSize: { [weak self] in
            guard let self else { return }
            self.expanded.toggle(); UserDefaults.standard.set(self.expanded, forKey: "panelExpanded"); self.render()
        }, webLocation: { [weak self] session in
            guard let self, self.conversations[session.modelID]?.chat === session else { throw URLError(.cancelled) }
            return try await self.sharedWebChat.url(for: session)
        }, webFailure: { [weak self] message in
            self?.notice = PanelNotice(title: "Couldn’t open Web chat", detail: message); self?.render()
        })
        if let host { host.rootView = content }
        else { let controller = NSHostingController(rootView: content); host = controller; panel.contentViewController = controller }
        if let host { panel.contentSize = host.view.fittingSize }
        #if PANEL_TEST
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { checkPanel(self.panel, self.item.button?.toolTip, self.showPanel) }
        #endif
    }
    private func perform(_ action: PanelAction) {
        switch action {
        case .revokeFolder(let id):
            guard let model = models.first(where: { $0.id == id }), let folder = WorkspaceFolder.savedPath(modelID: id) else { return }
            notice = PanelNotice(title: "Remove \(model.name)’s folder access?", detail: "\(folder)\n\nThis removes only this model’s saved Workspace permission.", button: "Remove access", action: { [weak self] in
                if let workspace = self?.workspace, workspace.id == id { workspace.chat.revoke() }
                else { WorkspaceFolder.forget(modelID: id) }
            })
            render()
        case .explain(let i):
            notice = PanelNotice(title: "Cannot start \(models[i].name)", detail: String(models[i].plan.drop(while: { !$0.isWhitespace }).dropFirst())); render()
        case .chat(let i):
            guard models.indices.contains(i), states[i] == "ready" else { return }
            landing = .model(models[i].id); render()
        case .selectChat(let id):
            guard !busy, let i = models.firstIndex(where: { $0.id == id }) else { return }
            if states[i] == "ready" { perform(.chat(i)) }
            else if states[i] == "stopped" {
                if models[i].needsSetup { navigate(.settings) }
                else if ["start", "switch"].contains(models[i].plan.split(separator: " ").first.map(String.init) ?? "") { toggle(i, openChat: true) }
                else { perform(.explain(i)) }
            }
        case .workspace(let i):
            guard models.indices.contains(i), states[i] == "ready" else { return }
            let model = models[i]
            if workspace?.id != model.id || workspace?.port != model.port {
                closeWorkspace()
                workspace = (model.id, model.port, ChatSession(port: model.port, modelID: model.id, modelName: model.name, mode: .workspace))
            }
            navigate(.workspace)
        case .copy(let i): copyURL(i)
        case .toggle(let i): toggle(i, openChat: activeIndex == nil && states[i] == "stopped")
        case .log(let i): showLog(i)
        case .browse: browse()
        case .settings: navigate(.settings)
        case .memory: navigate(.memory)
        }
    }
    private func closeWorkspace() {
        workspace?.chat.invalidate(); workspace = nil; path.removeAll { $0 == .workspace }
    }
    private func showLog(_ i: Int) {
        let id = models[i].id
        let file = id == "qwen" ? "Qwen3.6-35B-A3B/server.log" : id == "deepseek" ? "DeepSeek-V4-Flash-0731/server.log" : "LocalModels/installed/local.doorman-training.\(id).log"
        navigate(.log(name: models[i].name, url: root.appendingPathComponent(file)))
    }
    private func copyURL(_ i: Int) {
        guard models.indices.contains(i), states[i] == "ready" else { return }
        pasteboard.clearContents()
        pasteboard.setString("http://127.0.0.1:\(models[i].port)/v1", forType: .string)
    }
    @objc private func refresh() {
        guard !busy && !refreshing else { return }; refreshing = true
        queue.async {
            let snapshots = LocalModel.library().map { entry -> (LocalModel, String) in
                var m = entry
                let (ok, output) = control("endpoint", m)
                let parts = output.split(separator: " ", maxSplits: 1)
                guard ok, parts.count == 2, let port = Int(parts[0]) else { return (m, "Unavailable") }
                m.port = port
                let state = String(parts[1])
                if state == "stopped" && !m.needsSetup {
                    let (known, plan) = control("plan", m)
                    m.plan = known ? plan : "blocked Could not check available memory."
                }
                return (m, state == "ready" && !(1...65535).contains(port) ? "Unavailable" : state)
            }
            let list = snapshots.map(\.0), values = snapshots.map(\.1)
            DispatchQueue.main.async {
                self.refreshing = false; guard !self.busy else { return }
                let latest = Self.readSettings()
                if case .model(let id) = self.landing,
                   !zip(list, values).contains(where: { $0.0.id == id && !$0.1.hasPrefix("not running") && $0.1 != "Unavailable" && $0.1 != "stopped" }) {
                    self.landing = nil
                }
                if self.models != list || self.states != values || self.settings != latest {
                    if let session = self.workspace, !zip(list, values).contains(where: { $0.0.id == session.id && $0.0.port == session.port && $0.1 == "ready" }) {
                        self.closeWorkspace()
                    }
                    self.models = list; self.states = values; self.settings = latest; self.render()
                }
            }
        }
    }
    private func toggle(_ i: Int, openChat: Bool = false) {
        let model = models[i]; let off = states[i] == "stopped"
        let running = models.indices.filter { $0 != i && states[$0] != "stopped" && states[$0] != "Unavailable" }
        let switching = off && model.plan.split(separator: " ").first == "switch"
        if switching {
            notice = PanelNotice(title: "Switch to \(model.name)?", detail: "\(model.plan.drop(while: { !$0.isWhitespace }).dropFirst())\n\nStop other models as needed? Their active requests will end.\n\nCurrently registered: \(running.map { models[$0].name }.joined(separator: ", ")).", button: "Switch", action: { [weak self] in self?.mutate(model, verb: "switch", openChat: openChat) })
            render(); return
        }
        mutate(model, verb: off ? "start" : "stop", openChat: openChat)
    }
    private func mutate(_ model: LocalModel, verb: String, openChat: Bool) {
        guard !busy else { return }
        if openChat { landing = .model(model.id); path = [.dashboard] }
        if verb == "switch" || (verb == "stop" && workspace?.id == model.id) { closeWorkspace() }
        // These endpoints are no longer verified until the post-operation refresh.
        if verb == "stop" || verb == "switch" {
            for i in models.indices where states[i] == "ready" && (verb == "switch" || models[i].id == model.id) {
                states[i] = "Unavailable"
            }
        }
        busy = true; render()
        queue.async {
            let (ok, text) = control(verb, model)
            DispatchQueue.main.async {
                if !ok { self.landing = nil; self.notice = PanelNotice(title: "Could not \(verb) \(model.name)", detail: text) }
                self.busy = false; self.render(); self.refresh()
            }
        }
    }
}
let app = NSApplication.shared, controls = MainActor.assumeIsolated {
    #if PANEL_TEST
    Controls(pasteboard: panelTestPasteboard)
    #else
    Controls(pasteboard: .general)
    #endif
}
app.delegate = controls; app.setActivationPolicy(.accessory); app.run()
