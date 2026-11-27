// Native menu bar controls for local launchd-managed model servers.
import AppKit
import SwiftUI
import ServiceManagement

private let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Models")
private struct LocalModel: Equatable {
    let id: String, name: String
    var port: Int
    var needsSetup = false
    var plan = ""
    static func library() -> [Self] {
        var result = StarterModel.defaults.map { model in
            Self(id: model.id, name: model.name, port: model.id == "qwen" ? 8089 : 8088, needsSetup: !model.installed(in: root))
        }
        let dir = root.appendingPathComponent("LocalModels/installed")
        struct Entry: Decodable { let name: String }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for file in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let data = try? Data(contentsOf: file), let entry = try? JSONDecoder().decode(Entry.self, from: data) else { continue }
            let key = file.deletingPathExtension().lastPathComponent
            guard let hash = Int(key.prefix(4), radix: 16) else { continue }
            result.append(Self(id: "hub-" + key, name: entry.name, port: 8091 + hash % 20000))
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
    private var webChat: WebChatSession?
    private var panelVisible = false
    private var expanded = UserDefaults.standard.bool(forKey: "panelExpanded")
    private var workspace: (id: String, chat: WorkspaceChat)?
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
        notice = nil
        if route != page { path.append(page) }
        if panel.isShown { render() } else { showPanel() }
    }
    private func back() {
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
    func popoverDidShow(_ notification: Notification) {
        panelVisible = true; scheduleChatWarmup()
    }
    func popoverDidClose(_ notification: Notification) {
        panelVisible = false
        if route == .workspace { workspace?.chat.stopInteraction() }
    }
    @objc private func showPanel() {
        guard let button = item.button else { return }
        if panel.isShown { panel.performClose(nil); return }
        settings = Self.readSettings(); render(); refresh()
        NSApp.activate()
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }
    private func prepareChat(_ model: LocalModel) {
        if webChat == nil { webChat = WebChatSession(modelID: model.id, port: model.port) }
    }
    private var canWarmChat: Bool { panelVisible && route == .dashboard && notice == nil && webChat == nil }
    private func scheduleChatWarmup() {
        guard canWarmChat else { return }
        // Don't launch WebKit during dashboard layout or the popover's opening animation.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canWarmChat, let i = self.activeIndex else { return }
            self.prepareChat(self.models[i])
        }
    }
    private func render() {
        let active = activeIndex.map { models[$0] }
        if let chat = webChat, chat.modelID != active?.id || chat.port != active?.port {
            chat.webView.stopLoading(); webChat = nil
            path.removeAll { if case .chat = $0 { return true }; return false }
        }
        let failed = states.contains { $0.hasPrefix("not running") }
        let waiting = states.isEmpty || states.contains { $0 != "stopped" && !$0.hasPrefix("not running") }
        let label = active.map { "Serving " + $0.name } ?? (waiting ? "Checking model readiness" : failed ? "Model launch failed" : "No model running")
        let color: NSColor = active != nil ? .systemGreen : waiting ? .systemOrange : .systemRed
        item.button?.attributedTitle = NSAttributedString(string: "●", attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 11)])
        item.button?.toolTip = label; item.button?.setAccessibilityLabel("Local Models: " + label)
        let rows = zip(models, states).map { PanelModel(id: $0.0.id, name: $0.0.name, state: $0.1, port: $0.0.port, needsSetup: $0.0.needsSetup, plan: $0.0.plan) }
        let dashboard = Dashboard(models: rows, busy: busy, settings: settings, preferred: preferredModel) { [weak self] action in self?.perform(action) }
        let guide = StarterGuide(setup: setup, models: rows, settings: Self.readSettings, memory: { [weak self] in self?.navigate(.memory) }, login: { [weak self] in self?.navigate(.login) }, browse: { [weak self] in self?.browse() }, quit: { NSApp.terminate(nil) })
        let screen = item.button?.window?.screen ?? NSScreen.main
        let content = ModelPanel(route: route, dashboard: dashboard, guide: guide, catalog: catalog, workspace: workspace?.chat, webChat: webChat, settings: Self.readSettings, changed: { [weak self] in self?.settings = Self.readSettings(); self?.render() }, notice: notice, back: { [weak self] in self?.back() }, confirm: { [weak self] in
            let action = self?.notice?.action; self?.notice = nil; action?(); self?.render()
        }, expanded: expanded, available: screen?.visibleFrame.size ?? CGSize(width: 1024, height: 768), toggleSize: { [weak self] in
            guard let self else { return }
            self.expanded.toggle(); UserDefaults.standard.set(self.expanded, forKey: "panelExpanded"); self.render()
        })
        if let host { host.rootView = content }
        else { let controller = NSHostingController(rootView: content); host = controller; panel.contentViewController = controller }
        if let host { panel.contentSize = host.view.fittingSize }
        scheduleChatWarmup()
        #if PANEL_TEST
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { checkPanel(self.panel, self.item.button?.toolTip, self.showPanel) }
        #endif
    }
    private func perform(_ action: PanelAction) {
        switch action {
        case .focus(let i): preferredModel = models[i].id; render()
        case .explain(let i):
            notice = PanelNotice(title: "Cannot start \(models[i].name)", detail: String(models[i].plan.drop(while: { !$0.isWhitespace }).dropFirst())); render()
        case .chat(let i):
            guard i == activeIndex else { return }
            let model = models[i]
            preferredModel = model.id // Another model coming online shouldn't evict the open conversation.
            prepareChat(model)
            navigate(.chat(id: model.id, name: model.name, port: model.port))
        case .workspace(let i):
            let model = models[i]
            if workspace?.id != model.id {
                closeWorkspace()
                workspace = (model.id, WorkspaceChat(port: model.port, modelName: model.name))
            }
            navigate(.workspace)
        case .copy(let i): copyURL(i)
        case .toggle(let i): toggle(i)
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
    private func copyURL(_ i: Int) { let p = NSPasteboard.general; p.clearContents(); p.setString("http://127.0.0.1:\(models[i].port)/v1", forType: .string) }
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
                if self.models != list || self.states != values || self.settings != latest {
                    if let session = self.workspace, !zip(list, values).contains(where: { $0.0.id == session.id && $0.1 == "ready" }) {
                        self.closeWorkspace()
                    }
                    self.models = list; self.states = values; self.settings = latest; self.render()
                }
            }
        }
    }
    private func toggle(_ i: Int) {
        let model = models[i]; let off = states[i] == "stopped"
        let running = models.indices.filter { $0 != i && states[$0] != "stopped" && states[$0] != "Unavailable" }
        let switching = off && model.plan.split(separator: " ").first == "switch"
        if switching {
            notice = PanelNotice(title: "Switch to \(model.name)?", detail: "\(model.plan.drop(while: { !$0.isWhitespace }).dropFirst())\n\nStop other models as needed? Their active requests will end.\n\nCurrently registered: \(running.map { models[$0].name }.joined(separator: ", ")).", button: "Switch", action: { [weak self] in self?.mutate(model, verb: "switch") })
            render(); return
        }
        mutate(model, verb: off ? "start" : "stop")
    }
    private func mutate(_ model: LocalModel, verb: String) {
        guard !busy else { return }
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
                if !ok { self.notice = PanelNotice(title: "Could not \(verb) \(model.name)", detail: text) }
                self.busy = false; self.render(); self.refresh()
            }
        }
    }
}
let app = NSApplication.shared, controls = MainActor.assumeIsolated { Controls() }
app.delegate = controls; app.setActivationPolicy(.accessory); app.run()
