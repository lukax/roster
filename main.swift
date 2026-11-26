// Native menu bar controls for local launchd-managed model servers.
import AppKit
import SwiftUI
import ServiceManagement
import Metal

private let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Models")
private struct LocalModel: Equatable {
    let id: String, name: String, port: Int
    var needsSetup = false
    static func library() -> [Self] {
        var result = StarterModel.defaults.map { model in
            Self(id: model.id, name: model.name, port: model.id == "qwen" ? 8089 : 8088, needsSetup: !model.installed(in: root))
        }
        let dir = root.appendingPathComponent("LocalModels/installed")
        struct Entry: Decodable { let name: String }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for file in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let data = try? Data(contentsOf: file), let entry = try? JSONDecoder().decode(Entry.self, from: data) else { continue }
            result.append(Self(id: "hub-" + file.deletingPathExtension().lastPathComponent, name: entry.name, port: 8090))
        }
        return result
    }
}
private func control(_ verb: String, _ model: LocalModel) -> (Bool, String) {
    let task = Process(), pipe = Pipe()
    task.executableURL = Bundle.main.resourceURL?.appendingPathComponent("scripts/models.sh")
    task.arguments = [verb, model.id]
    task.environment = ProcessInfo.processInfo.environment.merging(["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]) { _, new in new }
    task.standardInput = FileHandle.nullDevice; task.standardOutput = pipe; task.standardError = pipe
    do { try task.run() } catch { return (false, error.localizedDescription) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile(); task.waitUntilExit()
    return (task.terminationStatus == 0, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

@MainActor
final class Controls: NSObject, NSApplicationDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let panel = NSPopover()
    private var host: NSHostingController<Dashboard>?
    @MainActor private lazy var catalog = CatalogWindow(onInstall: { [weak self] in self?.refresh() })
    private lazy var setup = StarterSetup(root: root, onInstall: { [weak self] in self?.refresh() })
    private var setupWindow: NSWindow?
    private var workspace: (id: String, window: WorkspaceChatWindow)?
    private var models = [LocalModel](), states = [String]()
    private var busy = false, refreshing = false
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
        panel.behavior = .transient; render(); refresh()
        let timer = Timer(timeInterval: 8, target: self, selector: #selector(refresh), userInfo: nil, repeats: true); RunLoop.main.add(timer, forMode: .common)
        if CommandLine.arguments.contains("--browse") { browse() }
        if CommandLine.arguments.contains("--panel") { showPanel() }
        let first = !UserDefaults.standard.bool(forKey: "didCheckStarterModels")
        if CommandLine.arguments.contains("--setup") || (first && (!StarterSetup.hasRuntime || StarterModel.defaults.contains { !$0.installed(in: root) })) {
            showSetup()
        }
        UserDefaults.standard.set(true, forKey: "didCheckStarterModels")
    }
    @MainActor @objc private func browse() { catalog.show() }
    private func showSetup() {
        if setupWindow == nil {
            let guide = StarterGuide(setup: setup, settings: Self.readSettings, memory: { [weak self] in self?.checkMemory() }, login: { [weak self] in self?.loginOptions() }, browse: { [weak self] in self?.browse() })
            let window = NSWindow(contentViewController: NSHostingController(rootView: guide))
            window.title = "Setup checklist"; window.isReleasedWhenClosed = false; window.center(); setupWindow = window
        }
        NSApp.activate(ignoringOtherApps: true); setupWindow?.makeKeyAndOrderFront(nil)
    }
    @objc private func showPanel() {
        guard let button = item.button else { return }
        if panel.isShown { panel.performClose(nil); return }
        settings = Self.readSettings(); render(); refresh()
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }
    private func render() {
        let active = states.firstIndex(of: "ready"), waiting = states.contains { $0 != "stopped" } || states.isEmpty
        let label = active.map { "Serving " + models[$0].name } ?? (waiting ? "Checking / waiting" : "No model running")
        let color: NSColor = active != nil ? .systemGreen : waiting ? .systemOrange : .systemRed
        item.button?.attributedTitle = NSAttributedString(string: "●", attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 11)])
        item.button?.toolTip = label; item.button?.setAccessibilityLabel("Local Models: " + label)
        let rows = zip(models, states).map { PanelModel(id: $0.0.id, name: $0.0.name, state: $0.1, port: $0.0.port, needsSetup: $0.0.needsSetup) }
        let dashboard = Dashboard(models: rows, busy: busy, settings: settings) { [weak self] action in self?.perform(action) }
        if let host { host.rootView = dashboard }
        else { let controller = NSHostingController(rootView: dashboard); host = controller; panel.contentViewController = controller }
        if let host { panel.contentSize = host.view.fittingSize }
    }
    private func perform(_ action: PanelAction) {
        switch action {
        case .chat(let i): panel.performClose(nil); openChat(i)
        case .workspace(let i):
            panel.performClose(nil)
            let model = models[i]
            if workspace?.id != model.id {
                closeWorkspace()
                workspace = (model.id, WorkspaceChatWindow(port: model.port, modelName: model.name))
            }
            workspace?.window.show()
        case .copy(let i): copyURL(i)
        case .toggle(let i): toggle(i)
        case .log(let i): showLog(i)
        case .browse: panel.performClose(nil); browse()
        case .setup: panel.performClose(nil); showSetup()
        case .memory: checkMemory()
        case .login: loginOptions(); settings = Self.readSettings(); render()
        case .quit: NSApp.terminate(nil)
        }
    }
    private func closeWorkspace() { workspace?.window.invalidate(); workspace = nil }
    @objc private func checkMemory() {
        func gib(_ bytes: UInt64) -> String { String(format: "%.1f GiB", Double(bytes) / 1_073_741_824) }
        let current = Self.readSettings(), maxGiB = ProcessInfo.processInfo.physicalMemory / 1_073_741_824
        let recommended = MTLCreateSystemDefaultDevice().map { gib($0.recommendedMaxWorkingSetSize) } ?? "Unavailable"
        let alert = NSAlert(); alert.messageText = "GPU memory budget"
        alert.informativeText = "Current limit: \(current.wiredLabel) · Unified memory: \(maxGiB) GiB\nMetal recommended working set: \(recommended)\n\nEnter a whole number of GiB below physical memory, or 0 for macOS automatic. Leave headroom for other apps. Changes last until reboot."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24)); field.placeholderString = "GiB (0 = automatic)"
        if let mb = current.wiredMB, mb % 1024 == 0 { field.stringValue = String(mb / 1024) }
        alert.accessoryView = field; alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Review change…"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let gib = UInt64(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)), gib < maxGiB else {
            let a = NSAlert(); a.messageText = "Enter 0 through \(maxGiB - 1) GiB."; a.runModal(); return
        }
        let mb = gib * 1024; guard mb != current.wiredMB else { return }
        let target = gib == 0 ? "macOS automatic" : "\(gib) GiB"
        let confirm = NSAlert(); confirm.messageText = "Change the wired GPU budget to \(target)?"
        confirm.informativeText = "Current setting: \(current.wiredLabel). macOS will request administrator approval."
        confirm.addButton(withTitle: "Apply"); confirm.addButton(withTitle: "Cancel")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        var error: NSDictionary?
        let script = NSAppleScript(source: "do shell script \"/usr/sbin/sysctl -w iogpu.wired_limit_mb=\(mb)\" with administrator privileges")
        if script?.executeAndReturnError(&error) == nil, let error, (error[NSAppleScript.errorNumber] as? Int) != -128 {
            let a = NSAlert(); a.messageText = "Could not change GPU budget"; a.informativeText = error[NSAppleScript.errorMessage] as? String ?? "macOS rejected the change."; a.runModal()
        }
        settings = Self.readSettings(); render()
    }
    @objc private func loginOptions() {
        let service = SMAppService.mainApp
        let enabled = service.status == .enabled
        let a = NSAlert(); a.messageText = "Open Local Models at login?"
        a.informativeText = "Current setting: \(Self.readSettings().login). Only the menu bar controls will open, not an inference server."
        if service.status == .requiresApproval {
            a.informativeText = "macOS requires approval in Login Items."
            a.addButton(withTitle: "Open Login Items"); a.addButton(withTitle: "Cancel")
            if a.runModal() == .alertFirstButtonReturn { SMAppService.openSystemSettingsLoginItems() }
            return
        }
        a.addButton(withTitle: enabled ? "Turn Off" : "Turn On"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        do {
            if enabled { try service.unregister() } else { try service.register() }
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            let errorAlert = NSAlert(error: error)
            errorAlert.informativeText += "\nYou can also add Local Models.app in System Settings → General → Login Items & Extensions."
            errorAlert.runModal()
        }
    }
    private func showLog(_ i: Int) {
        let id = models[i].id
        let file = id == "qwen" ? "Qwen3.6-35B-A3B/server.log" : id == "deepseek" ? "DeepSeek-V4-Flash-0731/server.log" : "LocalModels/installed/local.doorman-training.\(id).log"
        NSWorkspace.shared.open(root.appendingPathComponent(file))
    }
    private func openChat(_ i: Int) {
        if let url = URL(string: "http://127.0.0.1:\(models[i].port)/") { NSWorkspace.shared.open(url) }
    }
    private func copyURL(_ i: Int) { let p = NSPasteboard.general; p.clearContents(); p.setString("http://127.0.0.1:\(models[i].port)/v1", forType: .string) }
    @objc private func refresh() {
        guard !busy && !refreshing else { return }; refreshing = true
        queue.async {
            let list = LocalModel.library(), values = list.map { let (ok, text) = control("state", $0); return ok ? text : "Unavailable" }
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
        let switching = off && !running.isEmpty
        if switching {
            let ask = NSAlert(); ask.messageText = "Switch to \(model.name)?"; ask.informativeText = "Stop \(running.map { models[$0].name }.joined(separator: ", ")) and its active requests?"
            ask.addButton(withTitle: "Switch"); ask.addButton(withTitle: "Cancel"); guard ask.runModal() == .alertFirstButtonReturn else { return }
        }
        closeWorkspace()
        let verb = off ? (switching ? "switch" : "start") : "stop"; busy = true; render()
        queue.async {
            let (ok, text) = control(verb, model)
            DispatchQueue.main.async {
                if !ok { let a = NSAlert(); a.messageText = "Could not \(verb) \(model.name)"; a.informativeText = text; a.runModal() }
                self.busy = false; self.render(); self.refresh()
            }
        }
    }
}
let app = NSApplication.shared, controls = MainActor.assumeIsolated { Controls() }
app.delegate = controls; app.setActivationPolicy(.accessory); app.run()
