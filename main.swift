// Native menu bar controls for local launchd-managed model servers.
import AppKit
import ServiceManagement
import Metal

private let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Models")
private struct LocalModel: Equatable {
    let id: String, name: String, port: Int
    static func library() -> [Self] {
        var result = [Self(id: "qwen", name: "Qwen3.6-35B-A3B", port: 8089), Self(id: "deepseek", name: "DeepSeek V4 Flash", port: 8088)]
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

final class Controls: NSObject, NSApplicationDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    @MainActor private lazy var catalog = CatalogWindow(onInstall: { [weak self] in self?.refresh() })
    private var models = [LocalModel](), states = [String]()
    private var busy = false, refreshing = false
    private let queue = DispatchQueue(label: "local.models.control")
    @MainActor func applicationDidFinishLaunching(_ note: Notification) {
        item.button?.image = NSImage(systemSymbolName: "cpu", accessibilityDescription: "Local Models")
        item.button?.imagePosition = .imageLeading
        menu.autoenablesItems = false; item.menu = menu; render(); refresh()
        let timer = Timer(timeInterval: 8, repeats: true) { [weak self] _ in self?.refresh() }; RunLoop.main.add(timer, forMode: .common)
        if CommandLine.arguments.contains("--browse") { browse() }
    }
    @MainActor @objc private func browse() { catalog.show() }
    private func row(_ title: String, _ icon: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let r = menu.addItem(withTitle: title, action: action, keyEquivalent: key); r.target = self
        r.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil); return r
    }
    private func render() {
        let active = states.firstIndex(of: "ready"), waiting = states.contains { $0 != "stopped" } || states.isEmpty
        let label = active.map { "Serving " + models[$0].name } ?? (waiting ? "Checking / waiting" : "No model running")
        let color: NSColor = active != nil ? .systemGreen : waiting ? .systemOrange : .systemRed
        item.button?.attributedTitle = NSAttributedString(string: "●", attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 11)])
        item.button?.toolTip = label; item.button?.setAccessibilityLabel("Local Models: " + label)
        menu.removeAllItems(); menu.addItem(.sectionHeader(title: label))
        let chat = row("Open Browser Chat", "bubble.left.and.bubble.right", #selector(openChat(_:)), key: "o")
        chat.isEnabled = active != nil
        if let i = active {
            chat.tag = i; chat.toolTip = "Chat with \(models[i].name) in your default browser"
            let copy = row("Copy API URL · :\(models[i].port)", "doc.on.doc", #selector(copyURL(_:))); copy.tag = i
        } else {
            chat.toolTip = "Start a model and wait until it is ready"
        }
        menu.addItem(.separator()); menu.addItem(.sectionHeader(title: "Your models"))
        for i in models.indices {
            let state = states[i], off = state == "stopped", switchNeeded = off && states.contains { $0 != "stopped" && $0 != "Unavailable" }
            let verb = off ? (switchNeeded ? "Switch to" : "Start") : "Stop"
            let failed = state.hasPrefix("not running")
            let suffix = failed ? " · Launch failed" : state.hasPrefix("queued") ? " · Waiting" : ""
            let r = row("\(verb) \(models[i].name)\(suffix)", off ? "play.circle" : "stop.circle.fill", #selector(toggle(_:))); r.tag = i; r.isEnabled = !busy && state != "Unavailable"
            if failed { let log = row("View launch log…", "text.alignleft", #selector(showLog(_:))); log.tag = i }
        }
        menu.addItem(.separator()); _ = row("Browse Hugging Face…", "magnifyingglass", #selector(browse), key: "b")
        _ = row("Check GPU Memory…", "memorychip", #selector(checkMemory))
        _ = row("Open at Login…", "power", #selector(loginOptions))
        let quit = menu.addItem(withTitle: "Quit Controls", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"); quit.target = NSApp; quit.toolTip = "Leave inference servers running"
    }
    @objc private func checkMemory() {
        func gib(_ bytes: UInt64) -> String { String(format: "%.1f GiB", Double(bytes) / 1_073_741_824) }
        var limit: UInt64 = 0, size = MemoryLayout<UInt64>.size
        let readOK = sysctlbyname("iogpu.wired_limit_mb", &limit, &size, nil, 0) == 0
        let wired = !readOK ? "Unavailable" : limit == 0 ? "macOS automatic (no override)" : gib(limit * 1_048_576)
        let recommended = MTLCreateSystemDefaultDevice().map { gib($0.recommendedMaxWorkingSetSize) } ?? "Unavailable"
        let alert = NSAlert(); alert.messageText = "GPU memory budget"
        alert.informativeText = "Unified memory: \(gib(ProcessInfo.processInfo.physicalMemory))\nWired GPU limit: \(wired)\nMetal recommended working set: \(recommended)\n\nThese are limits, not memory currently in use. The wired override resets at reboot."
        alert.runModal()
    }
    @objc private func loginOptions() {
        let service = SMAppService.mainApp
        let enabled = service.status == .enabled
        let a = NSAlert(); a.messageText = "Open Local Models at login?"
        a.informativeText = "Only the menu bar controls will open. No inference server will be started."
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
    @objc private func showLog(_ sender: NSMenuItem) {
        let id = models[sender.tag].id
        let file = id == "qwen" ? "Qwen3.6-35B-A3B/server.log" : id == "deepseek" ? "DeepSeek-V4-Flash-0731/server.log" : "LocalModels/installed/local.doorman-training.\(id).log"
        NSWorkspace.shared.open(root.appendingPathComponent(file))
    }
    @objc private func openChat(_ sender: NSMenuItem) {
        if let url = URL(string: "http://127.0.0.1:\(models[sender.tag].port)/") { NSWorkspace.shared.open(url) }
    }
    @objc private func copyURL(_ sender: NSMenuItem) { let p = NSPasteboard.general; p.clearContents(); p.setString("http://127.0.0.1:\(models[sender.tag].port)/v1", forType: .string) }
    private func refresh() {
        guard !busy && !refreshing else { return }; refreshing = true
        queue.async {
            let list = LocalModel.library(), values = list.map { let (ok, text) = control("state", $0); return ok ? text : "Unavailable" }
            DispatchQueue.main.async { self.refreshing = false; guard !self.busy else { return }; if self.models != list || self.states != values { self.models = list; self.states = values; self.render() } }
        }
    }
    @objc private func toggle(_ sender: NSMenuItem) {
        let i = sender.tag, model = models[i]; let off = states[i] == "stopped"
        let running = models.indices.filter { $0 != i && states[$0] != "stopped" && states[$0] != "Unavailable" }
        let switching = off && !running.isEmpty
        if switching {
            let ask = NSAlert(); ask.messageText = "Switch to \(model.name)?"; ask.informativeText = "Stop \(running.map { models[$0].name }.joined(separator: ", ")) and its active requests?"
            ask.addButton(withTitle: "Switch"); ask.addButton(withTitle: "Cancel"); guard ask.runModal() == .alertFirstButtonReturn else { return }
        }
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
let app = NSApplication.shared, controls = Controls()
app.delegate = controls; app.setActivationPolicy(.accessory); app.run()
