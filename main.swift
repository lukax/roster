// Native menu bar controls for local launchd-managed model servers.
import AppKit
import SwiftUI
import ServiceManagement
import UserNotifications

private let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Models")

// The plan line is a contract with model-admission/models.sh: "<decision> <detail>".
// Both halves are parsed here once; every caller shares this single parsing.
enum PlanContract {
    static func decision(_ plan: String) -> String? { plan.split(separator: " ").first.map(String.init) }
    static func detail(_ plan: String) -> String {
        String(plan.drop(while: \.isWhitespace).drop(while: { !$0.isWhitespace }).dropFirst())
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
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

private final class ModelNotifier {
    private var authorized = false
    func notify(_ title: String, _ body: String) {
        let center = UNUserNotificationCenter.current()
        if authorized { deliver(center, title, body); return }
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] _, _ in
            self?.authorized = true
            self?.deliver(center, title, body)
        }
    }
    private func deliver(_ center: UNUserNotificationCenter, _ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(request)
    }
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
    // Transient status shown as a floating toast, never as a content replacement.
    private var banner: String?
    private static let autoStartKey = "autoStartModel"
    private var didAutoStart = false
    private let notifier = ModelNotifier()
    private var knownModels = Set<String>()
    private var preferredModel: String?
    private typealias Session = (id: String, port: Int, chat: ChatSession)
    private var conversations = [String: Session]()
    private let sharedWebChat = SharedWebChat()
    private enum ChatLanding { case firstReady, model(String) }
    private var landing: ChatLanding?
    private let pasteboard: NSPasteboard
    init(pasteboard: NSPasteboard) { self.pasteboard = pasteboard; super.init() }
    private var expanded = UserDefaults.standard.bool(forKey: "panelExpanded")
    private static let customW = "panelCustomWidth", customH = "panelCustomHeight"
    private var customSize: CGSize? {
        get {
            let w = UserDefaults.standard.double(forKey: Self.customW), h = UserDefaults.standard.double(forKey: Self.customH)
            return w > 0 && h > 0 ? CGSize(width: w, height: h) : nil
        }
        set {
            if let s = newValue {
                UserDefaults.standard.set(Double(s.width), forKey: Self.customW); UserDefaults.standard.set(Double(s.height), forKey: Self.customH)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.customW); UserDefaults.standard.removeObject(forKey: Self.customH)
            }
        }
    }
    private var workspace: Session?
    private var models = [LocalModel](), states = [String]()
    private var busy = false, refreshing = false
    private var activeIndex: Int? {
        models.indices.first { models[$0].id == preferredModel && states[$0] == "ready" } ?? states.firstIndex(of: "ready")
    }
    private static func menuBarImage() -> NSImage? {
        // The menu-bar control wears a monochrome llama template: it renders as
        // a silhouette that adapts to the menu bar's appearance, like any proper
        // macOS template image. Falls back to the cpu symbol without the asset.
        if let url = Bundle.main.url(forResource: "MenuBarLlama", withExtension: "png"), let icon = NSImage(contentsOf: url) {
            icon.size = NSSize(width: 18, height: 18)
            icon.isTemplate = true
            return icon
        }
        return NSImage(systemSymbolName: "cpu", accessibilityDescription: "Local Models")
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
        // Dock and Cmd-Tab presence; the panel is still the only window.
        NSApp.setActivationPolicy(.regular)
        item.button?.image = Self.menuBarImage()
        item.button?.imagePosition = .imageLeading
        item.button?.target = self; item.button?.action = #selector(showPanel)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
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
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel(); return true
    }
    @objc private func browse() { navigate(.catalog) }
    private func navigate(_ page: PanelRoute) {
        landing = nil
        notice = nil
        banner = nil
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
        if NSApp.currentEvent?.type == .rightMouseUp { showContextMenu(); return }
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
        clampPanel()
    }

    // NSPopover's anchored frame can overshoot the visible frame (e.g. top edge
    // under the menu bar) depending on size and anchor state. Keep every show and
    // reflow on screen; this is what makes "expanded fixed it" automatic.
    private func clampPanel() {
        guard let window = panel.contentViewController?.view.window, let button = item.button,
              let screen = button.window?.screen else { return }
        let vis = screen.visibleFrame
        var f = window.frame, changed = false
        if f.maxY > vis.maxY { f.origin.y = vis.maxY - f.height; changed = true }
        if f.minY < vis.minY { f.origin.y = vis.minY; changed = true }
        if f.minX < vis.minX { f.origin.x = vis.minX; changed = true }
        if f.maxX > vis.maxX { f.origin.x = vis.maxX - f.width; changed = true }
        if changed { window.setFrame(f, display: true) }
    }
    // Right-clicking the status item offers model shortcuts without opening the panel.
    private func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Local Models", action: nil, keyEquivalent: ""))
        for (i, m) in models.enumerated() where states[i] == "ready" {
            let chat = NSMenuItem(title: "Chat with \(m.name)", action: #selector(menuChat(_:)), keyEquivalent: "")
            chat.target = self; chat.representedObject = m.id
            let copy = NSMenuItem(title: "Copy API URL", action: #selector(menuCopy(_:)), keyEquivalent: "")
            copy.target = self; copy.representedObject = m.id
            menu.addItem(chat); menu.addItem(copy)
        }
        let running = models.indices.filter { states[$0] != "stopped" && states[$0] != "Unavailable" }
        if !running.isEmpty {
            menu.addItem(.separator())
            let stop = NSMenuItem(title: "Stop all models", action: #selector(menuStopAll), keyEquivalent: "")
            stop.target = self
            menu.addItem(stop)
        }
        menu.addItem(.separator())
        let panel = NSMenuItem(title: "Open panel", action: #selector(menuOpenPanel), keyEquivalent: "")
        panel.target = self
        menu.addItem(panel)
        let quit = NSMenuItem(title: "Quit Local Models", action: #selector(quitFromMenu), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)
        guard let button = item.button else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 6), in: button)
    }
    @objc private func menuChat(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let i = models.firstIndex(where: { $0.id == id }), states[i] == "ready" else { return }
        perform(.chat(i)); presentPanel()
    }
    @objc private func menuCopy(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let i = models.firstIndex(where: { $0.id == id }) else { return }
        copyURL(i)
    }
    @objc private func menuOpenPanel() {
        if landing == nil { landing = .firstReady }
        path = [.dashboard]
        presentPanel()
    }
    @objc private func quitFromMenu() { NSApp.terminate(nil) }
    @objc private func menuStopAll() {
        let targets = models.indices.filter { states[$0] != "stopped" && states[$0] != "Unavailable" }
        guard !targets.isEmpty else { return }
        busy = true
        for i in targets { states[i] = "Unavailable" }
        render()
        let snapshot = models, indexes = targets
        queue.async {
            var failed: [String] = []
            for i in indexes {
                let (ok, text) = control("stop", snapshot[i])
                if !ok { failed.append("\(snapshot[i].name): \(text)") }
            }
            DispatchQueue.main.async {
                if !failed.isEmpty { self.notice = PanelNotice(title: "Couldn't stop all models", detail: failed.joined(separator: "\n")) }
                self.busy = false; self.render(); self.refresh()
            }
        }
    }
    private func panelSize() -> CGSize {
        let screen = item.button?.window?.screen ?? NSScreen.main
        let available = screen?.visibleFrame.size ?? CGSize(width: 1024, height: 768)
        // One stable size per state: expanded is always the large default; collapse
        // returns to the corner-grip size when set, else the compact default.
        // Navigation never changes it.
        return expanded
            ? CGSize(width: min(900, max(1, available.width - 40)),
                     height: min(720, max(1, available.height - 148)))
            : (customSize.map { sz in
                CGSize(width: min(max(320, sz.width), max(320, available.width - 40)),
                       height: min(max(280, sz.height), max(280, available.height - 148)))
              } ?? CGSize(width: min(560, max(1, available.width - 40)),
                          height: min(465, max(1, available.height - 148))))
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
        let guide = StarterGuide(setup: setup, models: rows, settings: Self.readSettings, memory: { [weak self] in self?.navigate(.memory) }, login: { [weak self] in self?.navigate(.login) }, capabilities: { [weak self] in self?.navigate(.capabilities) }, browse: { [weak self] in self?.browse() }, quit: { NSApp.terminate(nil) })
        let screen = item.button?.window?.screen ?? NSScreen.main
        let available = screen?.visibleFrame.size ?? CGSize(width: 1024, height: 768)
        let size = panelSize()
        let content = ModelPanel(route: route, dashboard: dashboard, guide: guide, catalog: catalog, workspace: workspace?.chat, localChat: active.flatMap { conversations[$0.id]?.chat }, settings: Self.readSettings, changed: { [weak self] in self?.settings = Self.readSettings(); self?.render() }, notice: notice, banner: banner, back: { [weak self] in self?.back() }, confirm: { [weak self] in
            let action = self?.notice?.action; self?.notice = nil; action?(); self?.render()
        }, expanded: expanded, size: size, capsDirectory: root.appendingPathComponent("LocalModels/caps"), capsRestart: { [weak self] id in self?.restartModel(id) }, toggleSize: { [weak self] in
            guard let self else { return }
            // The grip size survives Expand/Restore: collapse returns to it.
            self.expanded.toggle(); UserDefaults.standard.set(self.expanded, forKey: "panelExpanded")
            // Reflow an open popover immediately; a closed one picks it up on render.
            if self.panel.isShown { let s = self.panelSize(); self.panel.contentSize = NSSize(width: s.width, height: s.height); self.clampPanel() }
            self.render()
        }, resize: { [weak self] newSize in
            guard let self else { return }
            // Live shell resize while dragging; content follows on the commit render.
            let clamped = CGSize(width: max(320, newSize.width), height: max(280, newSize.height))
            self.customSize = clamped
            self.panel.contentSize = NSSize(width: clamped.width, height: clamped.height)
        }, resizeCommit: { [weak self] in self?.render(); self?.clampPanel() },
        webLocation: { [weak self] session in
            guard let self, self.conversations[session.modelID]?.chat === session else { throw URLError(.cancelled) }
            return try await self.sharedWebChat.url(for: session)
        }, webFailure: { [weak self] message in
            self?.notice = PanelNotice(title: "Couldn’t open Web chat", detail: message); self?.render()
        })
        if let host { host.rootView = content }
        else { let controller = NSHostingController(rootView: content); host = controller; panel.contentViewController = controller }
        // Popover size is applied when closed (next open) or by the explicit expand/resize
        // gestures; a background refresh must never reflow an open popover, or its anchored
        // frame goes stale and the next open lands off-position.
        if !panel.isShown { panel.contentSize = NSSize(width: size.width, height: size.height) }
        #if PANEL_TEST
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { checkPanel(self.panel, self.item.button?.toolTip, self.showPanel) }
        #endif
    }
    // One-click restart from the capabilities preference: reregisters the
    // launchd job so the saved --capabilities argv takes effect.
    private func restartModel(_ id: String) {
        guard !busy, let model = models.first(where: { $0.id == id }) else { return }
        busy = true; render()
        queue.async {
            let stopped = control("stop", model), started = control("start", model)
            DispatchQueue.main.async {
                self.busy = false
                if stopped.0 && started.0 {
                    self.banner = "\(model.name) restarted."
                } else {
                    self.notice = PanelNotice(title: "Could not restart \(model.name)", detail: stopped.0 ? started.1 : stopped.1)
                }
                self.render(); self.refresh()
            }
        }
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
            notice = PanelNotice(title: "Cannot start \(models[i].name)", detail: Self.explainDetail(models[i].plan)); render()
        case .chat(let i):
            guard models.indices.contains(i), states[i] == "ready" else { return }
            landing = .model(models[i].id); render()
        case .selectChat(let id):
            guard !busy, let i = models.firstIndex(where: { $0.id == id }) else { return }
            if states[i] == "ready" { perform(.chat(i)) }
            else if states[i] == "stopped" {
                if models[i].needsSetup { navigate(.settings) }
                else if ["start", "switch"].contains(PlanContract.decision(models[i].plan) ?? "") { toggle(i, openChat: true) }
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
    private static func explainDetail(_ plan: String) -> String {
        let reason = PlanContract.detail(plan)
        // Admission joins its facts with "; ". One per line reads far better in a notice.
        return reason.split(separator: "; ").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
    }
    private func showLog(_ i: Int) {
        let id = models[i].id
        let file = id == "qwen" ? "Qwen3.6-35B-A3B/server.log" : id == "deepseek" ? "DeepSeek-V4-Flash-0731/server.log" : "LocalModels/installed/local.doorman-training.\(id).log"
        navigate(.log(name: models[i].name, url: root.appendingPathComponent(file)))
    }
    private func copyURL(_ i: Int) {
        guard models.indices.contains(i), states[i] == "ready" else { return }
        let base = "http://127.0.0.1:\(models[i].port)/v1"
        pasteboard.clearContents()
        pasteboard.setString(base, forType: .string)
        banner = "Copied \(base)"
        render()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if self.banner == "Copied \(base)" { self.banner = nil; self.render() }
        }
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
                #if !PANEL_TEST
                let oldStates = self.states
                #endif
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
                // Arrays are current here; toggle() indexes them and must never see a
                // freshly-refreshed index against the initial empty state.
                if !self.didAutoStart, let auto = UserDefaults.standard.string(forKey: Self.autoStartKey),
                   let i = self.models.firstIndex(where: { $0.id == auto }),
                   self.states[i] == "stopped", !self.models[i].needsSetup {
                    self.didAutoStart = true
                    self.toggle(i)
                }
                #if !PANEL_TEST
                // Notify only on genuine transitions after the first (populating) refresh.
                for (i, m) in list.enumerated() where self.knownModels.contains(m.id) {
                    if values[i] == "ready" && oldStates.indices.contains(i) && oldStates[i] != "ready" {
                        self.notifier.notify("\(m.name) ready", "http://127.0.0.1:\(m.port)/v1")
                    } else if values[i].hasPrefix("not running") && oldStates.indices.contains(i) && oldStates[i] == "ready" {
                        self.notifier.notify("\(m.name) stopped responding", "Check its log in Local Models.")
                    }
                }
                self.knownModels.formUnion(list.map(\.id))
                #endif
            }
        }
    }
    private func toggle(_ i: Int, openChat: Bool = false) {
        let model = models[i]; let off = states[i] == "stopped"
        let running = models.indices.filter { $0 != i && states[$0] != "stopped" && states[$0] != "Unavailable" }
        let switching = off && PlanContract.decision(model.plan) == "switch"
        if switching {
            notice = PanelNotice(title: "Switch to \(model.name)?", detail: "\(PlanContract.detail(model.plan))\n\nStop other models as needed? Their active requests will end.\n\nCurrently registered: \(running.map { models[$0].name }.joined(separator: ", ")).", button: "Switch", action: { [weak self] in self?.mutate(model, verb: "switch", openChat: openChat) })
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
                else if verb == "start" || verb == "switch" {
                    // The auto-start policy follows the last model that actually came up.
                    UserDefaults.standard.set(model.id, forKey: Self.autoStartKey)
                }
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
app.delegate = controls; app.setActivationPolicy(.accessory)
// This accessory app never shows a menu bar, but SwiftUI text fields only honor
// the standard edit key equivalents (⌘Z ⌘X ⌘C ⌘V ⌘A) when the equivalent exists
// in a real menu, so install an App + Edit menu bar for text entry.
let mainMenu = NSMenu()
let appItem = NSMenuItem()
let appMenu = NSMenu(title: "Local Models")
appMenu.addItem(withTitle: "Quit Local Models", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
appItem.submenu = appMenu
mainMenu.addItem(appItem)
let editItem = NSMenuItem()
let editMenu = NSMenu(title: "Edit")
editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
editMenu.addItem(.separator())
editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
editItem.submenu = editMenu
mainMenu.addItem(editItem)
NSApp.mainMenu = mainMenu
app.run()
