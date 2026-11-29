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
    let logPath: String
    var needsSetup = false
    var workerPID = 0
    var plan = ""
    static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.name == b.name && a.port == b.port && a.workerPID == b.workerPID && a.needsSetup == b.needsSetup && a.plan == b.plan && a.source?.url == b.source?.url
    }
    // Hugging Face repository, revision and entry file for the source link under each alias.
    static func reference(repo: String, revision: String, file: String) -> (label: String, url: URL)? {
        URL(string: "https://huggingface.co/\(repo)/blob/\(revision)/\(file)").map { ("\(repo) · \((file as NSString).lastPathComponent)", $0) }
    }
    static func candidates(registeredHubIDs: [Substring]) -> [Self] {
        var result = StarterModel.defaults.map { model in
            Self(id: model.id, name: model.name, source: model.artifacts.first.flatMap { reference(repo: model.repo, revision: model.revision, file: $0.file) },
                 port: model.id == "qwen" ? 8089 : 8088, logPath: "\(model.folder)/server.log", needsSetup: !model.installed(in: root))
        }
        result.append(Self(id: CoderModel.id, name: CoderModel.name,
                           source: reference(repo: "ISTA-DASLab/\(CoderModel.name)-GGUF", revision: CoderModel.revision, file: CoderModel.firstShard),
                           port: 8087, logPath: "\(CoderModel.directory)/server.log", needsSetup: !CoderModel.installed(in: root)))
        let dir = root.appendingPathComponent("LocalModels/installed")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for file in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let entry = Hub.registryEntry(at: file) else { continue }
            let key = file.deletingPathExtension().lastPathComponent
            guard let hash = Int(key.prefix(4), radix: 16) else { continue }
            // Show the weights' file name; the repository and revision stay in the registry record.
            let stem = URL(fileURLWithPath: entry.path).deletingPathExtension().lastPathComponent
            // Drop shard numbering and the quantization tag (for example -UD-Q6_K, -IQ2_M, -BF16).
            let name = stem.replacingOccurrences(of: #"-[0-9]+-of-[0-9]+$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(-UD)?-(I?Q[0-9][A-Z0-9_]*|B?F16|F32)$"#, with: "", options: [.regularExpression, .caseInsensitive])
            // Registry paths are ~/Models/Hub/<owner>/<repo>/<revision>/<file>.
            let parts = entry.path.components(separatedBy: "/")
            let hub = parts.lastIndex(of: "Hub").flatMap { i in parts.count > i + 4 ? i : nil }
            let source = entry.sourceRoot == nil ? hub.flatMap { reference(repo: parts[$0 + 1] + "/" + parts[$0 + 2], revision: parts[$0 + 3], file: parts[($0 + 4)...].joined(separator: "/")) } : nil
            let id = "hub-" + key
            result.append(Self(id: id, name: name, source: source, port: 8091 + hash % 20000, logPath: "LocalModels/installed/local.doorman-training.\(id).log",
                               needsSetup: !Hub.installedEntry(entry.path, sizes: entry.sizes, sourceRoot: entry.sourceRoot)))
        }
        // A lost or unreadable registry record must not strand a launchd job.
        let known = Set(result.map(\.id))
        for raw in registeredHubIDs where !known.contains(String(raw)) {
            let id = String(raw)
            result.append(Self(id: id, name: "Model with missing record · \(id.prefix(12))", port: 0,
                               logPath: "LocalModels/installed/local.doorman-training.\(id).log", needsSetup: true))
        }
        return result
    }
}
private func control(_ verb: String, _ model: LocalModel? = nil) -> (Bool, String) {
    let task = Process(), pipe = Pipe()
    task.executableURL = Bundle.main.resourceURL?.appendingPathComponent("scripts/models.sh")
    task.arguments = model.map { [verb, $0.id] } ?? [verb]
    task.environment = ProcessInfo.processInfo.environment.merging(["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]) { _, new in new }
    task.standardInput = FileHandle.nullDevice; task.standardOutput = pipe
    // Endpoint and plan stdout are protocols. Never parse a diagnostic as a port or decision.
    task.standardError = ["inspect", "plan", "registered"].contains(verb) ? FileHandle.standardError : pipe.fileHandleForWriting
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
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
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
    private var preferredModel: String?
    private typealias Session = (id: String, port: Int, workerPID: Int, chat: ChatSession)
    private var conversations = [String: Session]()
    private let sharedWebChat = SharedWebChat()
    private var externalServers = "Checking…"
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
    // UI states may be invalidated eagerly. Only compare actual inspections for activity.
    private var inspectedStates = [String]()
    private var submitted = Set<String>()
    private var registrationCheckFailed = false
    private var busy = false, refreshing = false
    private var activeIndex: Int? {
        models.indices.first { models[$0].id == preferredModel && states[$0] == "ready" } ?? states.firstIndex(of: "ready")
    }
    private enum MenuBarState: CaseIterable {
        case idle, ready, waiting, failed
        var badge: NSColor? {
            switch self {
            case .idle: return nil
            case .ready: return .systemGreen
            case .waiting: return .systemOrange
            case .failed: return .systemRed
            }
        }
    }
    private static let menuBarImages: [MenuBarState: NSImage] = {
        let source = Bundle.main.url(forResource: "MenuBarLlama", withExtension: "png").flatMap(NSImage.init(contentsOf:))
            ?? NSImage(systemSymbolName: "cpu", accessibilityDescription: "Local Models")
        guard let mask = source?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return [:] }
        return Dictionary(uniqueKeysWithValues: MenuBarState.allCases.map { state in
            let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { bounds in
                guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
                let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
                func fillMask(_ area: CGRect, _ gray: CGFloat) {
                    ctx.saveGState()
                    ctx.clip(to: area, mask: mask)
                    ctx.setFillColor(gray: gray, alpha: 1)
                    ctx.fill(area)
                    ctx.restoreGState()
                }
                // A light face stays visible on dark wallpaper; a half-point
                // outline keeps the same silhouette legible on a light menu bar.
                for (dx, dy): (CGFloat, CGFloat) in [(-0.5, 0), (0.5, 0), (0, -0.5), (0, 0.5)] {
                    fillMask(rect.offsetBy(dx: dx, dy: dy), 0.32)
                }
                fillMask(rect, 0.94)
                if let color = state.badge {
                    let dot = CGRect(x: bounds.maxX - 6, y: 0.5, width: 5.5, height: 5.5)
                    ctx.setFillColor(gray: 0.26, alpha: 1); ctx.fillEllipse(in: dot)
                    ctx.setFillColor(color.cgColor); ctx.fillEllipse(in: dot.insetBy(dx: 0.75, dy: 0.75))
                }
                return true
            }
            return (state, image)
        })
    }()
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
        ModelActivity.shared.record("Local Models started.")
        ToolInventory.shared.didCheck = { [weak self] in
            if ToolInventory.shared.healthy { self?.refresh() } else { self?.render() }
        }
        ToolInventory.shared.check()
        // Dock and Cmd-Tab presence; the panel is still the only window.
        NSApp.setActivationPolicy(.regular)
        item.button?.imagePosition = .imageOnly
        item.button?.target = self; item.button?.action = #selector(showPanel)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        panel.delegate = self; panel.behavior = .transient; render(); refresh()
        let timer = Timer(timeInterval: 8, target: self, selector: #selector(refresh), userInfo: nil, repeats: true); RunLoop.main.add(timer, forMode: .common)
        let first = !UserDefaults.standard.bool(forKey: "didCheckStarterModels")
        let arguments = CommandLine.arguments
        if arguments.contains("--browse") { navigate(.catalog) }
        else if arguments.contains("--setup") { navigate(.settings) }
        else if arguments.contains("--panel") { showPanel() }
        else if first {
            if StarterSetup.hasRuntime { showPanel() } else { navigate(.settings) }
        }
        UserDefaults.standard.set(true, forKey: "didCheckStarterModels")
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        ModelActivity.shared.record("Local Models closed.")
        Task { @MainActor in
            await ModelActivity.shared.flush()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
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
        if route == .tools && notice == nil { RepairSession.shared.disconnect(); RepairSession.shared.expanded = false }
        if notice != nil { notice = nil }
        else if route == .catalog && catalog.showingLocalImport && catalog.directory != nil { catalog.closeChooser() }
        else if route == .catalog && catalog.showingLocalImport { catalog.showingLocalImport = false }
        else if route == .catalog && catalog.confirming { catalog.confirming = false }
        else if route == .catalog && catalog.repo != nil { catalog.select(nil) }
        else if route == .workspace && workspace?.chat.browsing != nil { workspace?.chat.finishBrowsing(grant: false) }
        else if route == .catalog && setup.pending != nil { setup.cancelReview() }
        else if path.count > 1 {
            if route == .workspace { workspace?.chat.stopInteraction() }
            path.removeLast()
        }
        render()
    }
    func popoverDidClose(_ notification: Notification) {
        if route == .workspace { workspace?.chat.stopInteraction() }
        if route == .tools && !RepairSession.shared.awaitingBrowserCode { RepairSession.shared.disconnect() }
    }
    @objc private func showPanel() {
        if NSApp.currentEvent?.type == .rightMouseUp { showContextMenu(); return }
        if panel.isShown { panel.performClose(nil); return }
        if route == .tools && RepairSession.shared.awaitingBrowserCode {
            // Headless PKCE: the user left to sign in. Keep only the pending challenge and preview.
            landing = nil
        } else {
            if landing == nil { landing = .firstReady }
            path = [.dashboard]
        }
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
        let running = models.indices.filter { PanelModel.registered(states[$0]) }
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
        guard canRunModelControls() else { return }
        let targets = models.indices.filter { PanelModel.registered(states[$0]) }
        guard !busy, !targets.isEmpty else {
            ModelActivity.shared.record(busy ? "Stop all blocked: another operation is in progress." : "Stop all skipped: no models are registered.", error: busy)
            return
        }
        busy = true
        for i in targets {
            ModelActivity.shared.record("Stop requested by Stop All.", model: models[i].name)
            states[i] = "Unavailable"
        }
        render()
        let snapshot = models, indexes = targets
        queue.async {
            var failed: [String] = []
            for i in indexes {
                let (ok, text) = control("stop", snapshot[i])
                let model = snapshot[i]
                DispatchQueue.main.async {
                    ModelActivity.shared.record(ok ? "Stop accepted (Stop All)." : "Stop failed (Stop All).", model: model.name, error: !ok)
                    if ok { self.submitted.remove(model.id) }
                }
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
        // A worker can be replaced between two polls without ever changing its port.
        func verified(_ session: Session) -> Bool {
            models.indices.contains { models[$0].id == session.id && models[$0].workerPID == session.workerPID &&
                models[$0].port == session.port && states[$0] == "ready" }
        }
        if let workspace, !verified(workspace) { closeWorkspace() }
        for (id, session) in conversations where !verified(session) {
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
                if conversations[m.id] == nil { conversations[m.id] = (m.id, m.port, m.workerPID, ChatSession(port: m.port, modelID: m.id, modelName: m.name, mode: .general)) }
                path = [.dashboard, .chat(id: m.id, name: m.name, port: m.port)]
            }
        }
        let active = activeIndex.map { models[$0] }
        let dependenciesFailed = !ToolInventory.shared.healthy && !ToolInventory.shared.checking
        let failed = dependenciesFailed || states.contains { $0.hasPrefix("not running") }
        let waiting = !didAutoStart || states.contains { $0 != "stopped" && !$0.hasPrefix("not running") }
        let label = dependenciesFailed ? "Dependency check failed · see Settings" : active.map { "Serving " + $0.name } ?? (failed ? "Model launch failed" : waiting ? "Checking model readiness" : "No model running")
        item.button?.image = Self.menuBarImages[dependenciesFailed ? .failed : active != nil ? .ready : failed ? .failed : waiting ? .waiting : .idle]
        item.button?.toolTip = label; item.button?.setAccessibilityLabel("Local Models: " + label)
        let rows = zip(models, states).map { PanelModel(id: $0.0.id, name: $0.0.name, state: $0.1, port: $0.0.port, needsSetup: $0.0.needsSetup, plan: $0.0.plan, sharedFolderPath: WorkspaceFolder.configuredPath(modelID: $0.0.id), source: $0.0.source) }
        let dashboard = Dashboard(models: rows, busy: busy) { [weak self] action in self?.perform(action) }
        let changed: () -> Void = { [weak self] in self?.settings = Self.readSettings(); self?.render() }
        let guide = StarterGuide(setup: setup, models: rows, settings: Self.readSettings, externalServers: externalServers, busy: busy, restart: { [weak self] in self?.restartModel($0) }, changed: changed, login: { [weak self] in self?.navigate(.login) }, capabilities: { [weak self] in self?.navigate(.capabilities) }, tools: { [weak self] in self?.navigate(.tools) })
        let size = panelSize()
        let content = ModelPanel(route: route, dashboard: dashboard, guide: guide, catalog: catalog, workspace: workspace?.chat, localChat: active.flatMap { conversations[$0.id]?.chat }, settings: Self.readSettings, changed: changed, notice: notice, banner: banner, back: { [weak self] in self?.back() }, confirm: { [weak self] in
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
            ModelActivity.shared.record("Web chat could not be opened.", error: true)
            self?.notice = PanelNotice(title: "Couldn’t open Web chat", detail: message); self?.render()
        }, openActivity: { [weak self] in self?.navigate(.activity) }, review: { [weak self] notice in self?.notice = notice; self?.render() })
        if let host { host.rootView = content }
        else { let controller = NSHostingController(rootView: content); host = controller; panel.contentViewController = controller }
        // Popover size is applied when closed (next open) or by the explicit expand/resize
        // gestures; a background refresh must never reflow an open popover, or its anchored
        // frame goes stale and the next open lands off-position.
        if !panel.isShown { panel.contentSize = NSSize(width: size.width, height: size.height) }
        #if PANEL_TEST
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if ProcessInfo.processInfo.environment["PANEL_TEST_STATUS_ITEM"] == "1" {
                if let button = self.item.button { checkStatusItem(button, panel: self.panel) }
            } else { checkPanel(self.panel, self.item.button?.toolTip, self.showPanel) }
        }
        #endif
    }
    private func restartModel(_ id: String) {
        guard let i = models.firstIndex(where: { $0.id == id }), PanelModel.registered(states[i]), !busy else {
            ModelActivity.shared.record(busy ? "Restart blocked: another operation is in progress." : "Restart blocked: no registered server.", model: id, error: true)
            return
        }
        let model = models[i]
        guard !model.needsSetup else {
            ModelActivity.shared.record("Restart blocked: local model files or installation record missing.", model: model.name, error: true)
            notice = PanelNotice(title: "Cannot restart \(model.name)", detail: "Restore its local model files and installation record first. The server has not been stopped.")
            render(); return
        }
        notice = PanelNotice(title: "Restart \(model.name)?", detail: "This ends the model’s active requests and disconnects its browser chat. Only this model will stop. Starting again requires its local files and enough available memory.",
                             button: "Restart", action: { [weak self] in
            guard let self else { return }
            guard let current = self.models.firstIndex(where: { $0.id == id }), PanelModel.registered(self.states[current]) else {
                ModelActivity.shared.record("Restart blocked: server is no longer registered.", model: model.name, error: true)
                return
            }
            self.mutate(self.models[current], verb: "restart", openChat: false)
        })
        render()
    }

    private func perform(_ action: PanelAction) {
        switch action {
        case .revokeFolder(let id):
            guard let model = models.first(where: { $0.id == id }), let folder = WorkspaceFolder.configuredPath(modelID: id) else { return }
            notice = PanelNotice(title: "Remove \(model.name)’s folder access?", detail: "\(folder)\n\nThis removes only this model’s saved Workspace permission.", button: "Remove access", action: { [weak self] in
                if let workspace = self?.workspace, workspace.id == id { workspace.chat.revoke() }
                else { WorkspaceFolder.forget(modelID: id) }
            })
            render()
        case .explain(let i):
            guard models.indices.contains(i) else { return }
            showStartRestriction(models[i], attempted: false)
        case .chat(let i):
            guard models.indices.contains(i), states[i] == "ready" else { return }
            landing = .model(models[i].id); render()
        case .selectChat(let id):
            guard !busy, let i = models.firstIndex(where: { $0.id == id }) else { return }
            if states[i] == "ready" { perform(.chat(i)) }
            else if states[i] == "stopped" {
                if models[i].needsSetup { browse() }
                else if ["start", "switch", "trial"].contains(PlanContract.decision(models[i].plan) ?? "") { start(i, openChat: true) }
                else { showStartRestriction(models[i], attempted: true) }
            }
        case .workspace(let i):
            guard models.indices.contains(i), states[i] == "ready" else { return }
            let model = models[i]
            if workspace?.id != model.id || workspace?.port != model.port {
                closeWorkspace()
                workspace = (model.id, model.port, model.workerPID, ChatSession(port: model.port, modelID: model.id, modelName: model.name, mode: .workspace))
            }
            navigate(.workspace)
        case .copy(let i): copyURL(i)
        case .start(let id):
            if let i = models.firstIndex(where: { $0.id == id }) { start(i, openChat: activeIndex == nil) }
            else { ModelActivity.shared.record("Start blocked: model is no longer available.", model: id, error: true) }
        case .stop(let id):
            if let i = models.firstIndex(where: { $0.id == id }), PanelModel.registered(states[i]) {
                mutate(models[i], verb: "stop", openChat: false)
            } else { ModelActivity.shared.record("Stop blocked: no registered server.", model: id, error: true) }
        case .restart(let id): restartModel(id)
        case .log(let i): showLog(i)
        case .addModel: browse()
        case .settings: navigate(.settings)
        }
    }
    private func closeWorkspace() {
        workspace?.chat.invalidate(); workspace = nil; path.removeAll { $0 == .workspace }
    }
    private func showStartRestriction(_ model: LocalModel, attempted: Bool) {
        let reason = Self.explainDetail(model.plan)
        if attempted { ModelActivity.shared.record("Start blocked: \(reason)", model: model.name, error: true) }
        notice = PanelNotice(title: "Cannot start \(model.name)", detail: reason)
        render()
    }
    private static func explainDetail(_ plan: String) -> String {
        let reason = PlanContract.detail(plan)
        // Admission joins its facts with "; ". One per line reads far better in a notice.
        return reason.split(separator: "; ").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
    }
    private func showLog(_ i: Int) {
        let model = models[i]
        navigate(.log(name: model.name, url: root.appendingPathComponent(model.logPath)))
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
    private func recordInspections(_ snapshots: [(LocalModel, String)]) {
        let activity = ModelActivity.shared
        var previous = Dictionary(uniqueKeysWithValues: models.indices.map { (models[$0].id, $0) })
        for (model, state) in snapshots {
            let index = previous.removeValue(forKey: model.id)
            let old = index.map { inspectedStates[$0] }
            let replaced = index.map { models[$0].workerPID > 0 && model.workerPID > 0 && models[$0].workerPID != model.workerPID } ?? false
            let afterSubmission = submitted.contains(model.id)
            guard state != old || replaced || afterSubmission else { continue }
            switch state {
            case "ready":
                activity.record(replaced ? "Replacement server verified ready." : "Server verified ready.", model: model.name)
                #if !PANEL_TEST
                if old != nil && old != "ready" { notifier.notify("\(model.name) ready", "http://127.0.0.1:\(model.port)/v1") }
                #endif
            case "stopped":
                if afterSubmission {
                    activity.record("Server stopped before readiness could be verified.", model: model.name, error: true)
                } else if old != nil {
                    activity.record("Server verified stopped.", model: model.name)
                }
            case let value where value.hasPrefix("queued/loading"):
                let message = old == "ready" && !replaced ? "Server no longer ready; checking health." :
                    (replaced ? "Replacement server loading." : "Server queued or loading.")
                activity.record(message, model: model.name)
            case let value where value.hasPrefix("not running"):
                let loading = old?.hasPrefix("queued/loading") == true || afterSubmission
                let message = loading ? "Server failed before becoming ready." :
                    (old == "ready" ? "Server exited after becoming ready." : "Registered server is not running.")
                activity.record(message, model: model.name, error: true)
                #if !PANEL_TEST
                if old == "ready" || loading { notifier.notify("\(model.name) is not running", "Check its log in Local Models.") }
                #endif
            default:
                activity.record("Could not verify server status.", model: model.name, error: true)
            }
        }
        for i in previous.values where PanelModel.registered(inspectedStates[i]) || submitted.contains(models[i].id) {
            activity.record("Server no longer visible in the managed model list.", model: models[i].name)
        }
        submitted.removeAll(keepingCapacity: true)
    }
    private func canRunModelControls() -> Bool {
        guard ToolInventory.shared.healthy else {
            notice = PanelNotice(title: "Model controls unavailable", detail: "See Settings → Dependencies for the local checklist before starting or stopping models.")
            render(); return false
        }
        return true
    }
    @objc private func refresh() {
        guard ToolInventory.shared.healthy else { return }
        catalog.refreshModelFolders()
        guard !busy && !refreshing else { return }; refreshing = true
        let scanExternal = route == .settings && panel.isShown
        queue.async {
            let external = scanExternal ? control("external") : nil
            let observed = external.map { ok, text in ok ? (text.isEmpty ? "None detected" : text) : "Detection unavailable" }
            let (listed, registrations) = control("registered")
            let snapshots = LocalModel.candidates(registeredHubIDs: listed ? registrations.split(separator: "\n") : []).compactMap { entry -> (LocalModel, String)? in
                var m = entry
                let (ok, output) = control("inspect", m)
                let parts = output.split(separator: " ", maxSplits: 2)
                // Incomplete staging isn't a library entry. A registered server remains
                // manageable even if its weights are moved after launch (or the UI restarts).
                guard ok, parts.count == 3, let port = Int(parts[1]) else { return m.needsSetup ? nil : (m, "Unavailable") }
                m.port = port
                m.workerPID = Int(parts[0]) ?? 0
                let state = String(parts[2])
                if m.needsSetup {
                    guard PanelModel.registered(state) else { return nil }
                }
                if state == "stopped" && !m.needsSetup {
                    let (known, plan) = control("plan", m)
                    m.plan = known ? plan : "blocked Could not check available memory."
                }
                return (m, state == "ready" && (m.workerPID <= 0 || !(1...65535).contains(port)) ? "Unavailable" : state)
            }
            let list = snapshots.map(\.0), values = snapshots.map(\.1)
            DispatchQueue.main.async {
                self.refreshing = false; guard !self.busy else { return }
                let initial = !self.didAutoStart
                self.didAutoStart = true
                let latest = Self.readSettings()
                if case .model(let id) = self.landing,
                   !zip(list, values).contains(where: { $0.0.id == id && !$0.1.hasPrefix("not running") && $0.1 != "Unavailable" && $0.1 != "stopped" }) {
                    self.landing = nil
                }
                let externalChanged = observed.map { $0 != self.externalServers } ?? false
                if externalChanged, let observed {
                    if observed == "Detection unavailable" {
                        ModelActivity.shared.record("External server detection failed.", error: true)
                    } else if observed != "None detected" {
                        ModelActivity.shared.record("External server listeners detected or changed.")
                    } else if self.externalServers != "Checking…" {
                        ModelActivity.shared.record("No external server listeners detected.")
                    }
                    self.externalServers = observed
                }
                if !listed != self.registrationCheckFailed {
                    self.registrationCheckFailed = !listed
                    ModelActivity.shared.record(listed ? "Managed server listing restored." : "Could not list managed servers.", error: !listed)
                }
                if initial || externalChanged || self.models != list || self.states != values || self.inspectedStates != values || !self.submitted.isEmpty || self.settings != latest {
                    self.recordInspections(snapshots)
                    self.models = list; self.states = values; self.inspectedStates = values; self.settings = latest; self.render()
                }
                // Startup is a one-shot decision, even if nothing was eligible.
                // Otherwise a later explicit Stop can trigger an immediate restart.
                guard initial else { return }
                #if !PANEL_TEST
                guard let auto = UserDefaults.standard.string(forKey: Self.autoStartKey) else { return }
                guard let i = self.models.firstIndex(where: { $0.id == auto }) else {
                    ModelActivity.shared.record("Automatic start skipped: saved model is unavailable.", error: true)
                    return
                }
                guard self.states[i] == "stopped" else { return }
                guard !self.models[i].needsSetup, PlanContract.decision(self.models[i].plan) == "start" else {
                    ModelActivity.shared.record("Automatic start skipped: model not cleared for an unattended launch.", model: self.models[i].name)
                    return
                }
                ModelActivity.shared.record("Starting automatically at app launch.", model: self.models[i].name)
                self.start(i)
                #endif
            }
        }
    }
    private func start(_ i: Int, openChat: Bool = false) {
        guard !busy, states[i] == "stopped", !models[i].needsSetup else {
            ModelActivity.shared.record(busy ? "Start blocked: another operation is in progress." : "Start blocked: model is not available for launch.", model: models[i].name, error: true)
            return
        }
        let model = models[i], decision = PlanContract.decision(models[i].plan)
        let running = models.indices.filter { $0 != i && PanelModel.registered(states[$0]) }
        if decision == "trial" {
            mutate(model, verb: "trial", openChat: openChat)
            return
        }
        if decision == "switch" {
            notice = PanelNotice(title: "Switch to \(model.name)?", detail: "\(PlanContract.detail(model.plan))\n\nStop other models as needed? Their active requests will end.\n\nCurrently registered: \(running.map { models[$0].name }.joined(separator: ", ")).", button: "Switch", action: { [weak self] in self?.mutate(model, verb: "switch", openChat: openChat) })
            render(); return
        }
        if decision == "start" { mutate(model, verb: "start", openChat: openChat) }
        else { showStartRestriction(model, attempted: true) }
    }
    private func mutate(_ model: LocalModel, verb: String, openChat: Bool) {
        guard canRunModelControls() else { return }
        let operation = verb.capitalized
        guard !busy else {
            ModelActivity.shared.record("\(operation) blocked: another operation is in progress.", model: model.name, error: true)
            return
        }
        ModelActivity.shared.record("\(operation) requested.", model: model.name)
        if openChat { landing = .model(model.id); path = [.dashboard] }
        let interruptsTarget = verb == "stop" || verb == "restart"
        if verb == "switch" || (interruptsTarget && workspace?.id == model.id) { closeWorkspace() }
        // These endpoints are no longer verified until the post-operation refresh.
        if interruptsTarget || verb == "switch" {
            for i in models.indices where states[i] == "ready" && (verb == "switch" || models[i].id == model.id) {
                states[i] = "Unavailable"
            }
        }
        busy = true; render()
        queue.async {
            let (ok, text) = control(verb, model)
            DispatchQueue.main.async {
                if ok {
                    if verb == "stop" { self.submitted.remove(model.id) }
                    else { self.submitted.insert(model.id) }
                    let message = verb == "stop" ? "Stop accepted." : "\(operation) accepted; awaiting readiness check."
                    ModelActivity.shared.record(message, model: model.name)
                } else {
                    let reason = text.hasPrefix("blocked ") ? " blocked by preflight or admission checks." : " failed."
                    ModelActivity.shared.record(operation + reason, model: model.name, error: true)
                }
                if !ok { self.landing = nil; self.notice = PanelNotice(title: "Could not \(verb) \(model.name)", detail: text) }
                else if (verb == "start" || verb == "switch") && UserDefaults.standard.string(forKey: Self.autoStartKey) != nil {
                    // Follow the last accepted launch; readiness is checked separately.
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
