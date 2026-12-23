// Native menu bar controls for local launchd-managed model servers.
import AppKit
import SwiftUI
import ServiceManagement
import CoreServices
import Darwin

private let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Models")

@MainActor
final class Controls: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let panel = NSPopover()
    private var host: NSHostingController<ModelPanel>?
    private var filePicker: NSSavePanel?
    private lazy var catalog = CatalogModel(onInstall: { [weak self] in self?.refresh() },
                                            requestScanFolder: { [weak self] in self?.chooseScanFolder() })
    private lazy var setup = StarterSetup(root: root, onInstall: { [weak self] in self?.refresh() })
    private var historyVisit = 0
    private var path: [PanelRoute] = [.dashboard] {
        didSet { if oldValue.last == .history && route != .history { historyVisit += 1 } }
    }
    private var route: PanelRoute { path.last ?? .dashboard }
    private var notice: PanelNotice? { willSet { routedReview = nil } }
    // Only the awaiting inference task can act on an approval. Closing or
    // replacing its notice invalidates it; an obsolete button cannot launch.
    @MainActor private final class RoutedStart {
        var approved = false
        enum Submission { case accepted, reviewSwitch }
        var submission: Result<Submission, Error>?
        let cancellation = Progress(totalUnitCount: 1)
    }
    private var routedStart: RoutedStart?, routedReview: RoutedStart?
    private struct StartFailure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
    // Kept only in memory; the persistent activity journal contains safe categories.
    private var lastControlFailure: PanelNotice?
    private var pendingServiceLanding = false, focusLocalServices = false
    private var hadRequiredFailure = false
    private var bundleEvents: FSEventStreamRef?
    private var bundleRecheckTask: Task<Void, Never>?
    private var inventoryChangedDuringCheck = false
    private var checkedAutomaticPluginSetup = false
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
    private let quickAsk = QuickAskDraft()
    private var previousApp: NSRunningApplication?
    private var panelKeys: Any?
    private var automationRequests = 0
    private lazy var services = RosterServices { [weak self] in
        guard let self else { throw CancellationError() }
        try self.openQuickAsk()
        return self.quickAsk
    }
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
    private var computerUse: ComputerUse?
    private var models = [LocalModel](), states = [String]()
    // UI states may be invalidated eagerly. Only compare actual inspections for activity.
    private var inspectedStates = [String]()
    // Keep the initiating page until the accepted launch is actually ready or failed.
    private var submitted = [String: PanelRoute]()
    private var submittingLaunchID: String?
    private struct PendingContextReload {
        let modelID: String
        let label: String
        let previousWorkerPID: Int
        let general: ChatSession.ReloadSnapshot?
        let workspace: ChatSession.ReloadSnapshot?
        let hadChatInPath: Bool
        let hadWorkspaceInPath: Bool
    }
    private var pendingContextReloads = [String: PendingContextReload]()
    private var autoBenchmarkedIDs = Set<String>()
    private var registrationCheckFailed = false
    private var busy = false, refreshing = false
    private enum ExitIntent { case requestedRestart, restarting, quit }
    private var exitIntent: ExitIntent?
    private var activeIndex: Int? {
        models.indices.first { models[$0].id == preferredModel && PanelModel.verifiedEndpointState(states[$0]) }
            ?? states.firstIndex(of: "ready") ?? states.firstIndex(where: PanelModel.verifiedEndpointState)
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
            ?? NSImage(systemSymbolName: "bird.fill", accessibilityDescription: "Roster")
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
    private func announceUpdate(_ title: String, _ detail: String) {
        ModelActivity.shared.record(detail)
        if panel.isShown { toast(title) }
        #if !PANEL_TEST
        notifier.notify(title, detail)
        #endif
    }
    @MainActor func applicationDidFinishLaunching(_ note: Notification) {
        UserDefaults.standard.register(defaults: [
            LocalModelRouter.enabledKey: true,
            LocalModelRouter.toolRepairKey: true,
            LocalModelRouter.autopilotModeKey: AutopilotMode.localOnly.rawValue
        ])
        ModelActivity.shared.record("Roster started.")
        LocalModelRouter.shared.didDiscoverWorker = { [weak self] in self?.render() }
        GlobalHotkey.shared.onTrigger = { [weak self] in self?.summonQuickAsk() }
        GlobalHotkey.shared.onSelection = { [weak self] in self?.summonQuickAsk(selection: true) }
        GlobalHotkey.shared.applySaved()
        RuntimeUpdates.shared.onAvailable = { [weak self] build in
            self?.announceUpdate("Runtime update available", "llama.cpp b\(build) is available. See Settings → Local services → llama.cpp server.")
        }
        AppUpdates.shared.onAvailable = { [weak self] version in
            self?.announceUpdate("Roster update available", "Roster \(version) is available on GitHub Releases. See Settings → Local services → Roster app.")
        }
        #if !PANEL_TEST
        let app = AppUpdates.shared
        app.onVerified = { version in
            AutomaticAppInstaller.shared.consider(app.automatic ? version : nil)
        }
        AutomaticAppInstaller.shared.consider(app.automatic ? app.availableBuild : nil)
        #endif
        RuntimeUpdates.shared.scheduleAutomaticCheck()
        AppUpdates.shared.scheduleAutomaticCheck()
        ToolInventory.shared.didCheck = { [weak self] in self?.inventoryChecked() }
        watchInstallation()
        ToolInventory.shared.check()
        item.button?.imagePosition = .imageOnly
        item.button?.target = self; item.button?.action = #selector(showPanel)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        panel.delegate = self
        // The multiline AppKit field otherwise consumes Escape and arrow keys
        // before SwiftUI can route them to the command palette.
        panelKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isShown, let window = self.host?.view.window,
                  (event.window ?? NSApp.keyWindow) === window, self.filePicker == nil,
                  GlobalHotkey.shared.recording == nil else { return event }
            let flags = event.modifierFlags.intersection([.command, .control, .shift, .option])
            // App-local, before any route's field editor can consume the shortcut.
            if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "k" {
                if !event.isARepeat {
                    if self.notice != nil { self.toast("Finish the open review before using Quick Ask.") }
                    else if self.route == .quickAsk { self.back() }
                    else { self.summonQuickAsk() }
                }
                return nil
            }
            guard self.route == .quickAsk, self.notice == nil, flags.isEmpty,
                  (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return event }
            if event.keyCode == 53 { self.quickCommand(.dismiss); return nil }
            guard !self.quickAsk.hasContent, event.keyCode == 125 || event.keyCode == 126 else { return event }
            let step = event.keyCode == 125 ? 1 : -1, count = QuickAskView.choices.count
            let current = self.quickAsk.highlight ?? (step > 0 ? -1 : 0)
            self.quickAsk.highlight = (current + step + count) % count
            return nil
        }
        #if PANEL_TEST
        // --panel opens before the harness runs. Terminal focus must not dismiss its Workspace.
        panel.behavior = .applicationDefined
        #else
        panel.behavior = .transient
        #endif
        render(); refresh()
        let timer = Timer(timeInterval: 8, target: self, selector: #selector(periodicRefresh), userInfo: nil, repeats: true); RunLoop.main.add(timer, forMode: .common)
        let first = !UserDefaults.standard.bool(forKey: "didCheckStarterModels")
        let arguments = CommandLine.arguments
        if arguments.contains("--browse") { navigate(.catalog) }
        else if arguments.contains("--setup") { navigate(.settings) }
        else if arguments.contains("--panel") { showPanel() }
        else if first { showPanel() }
        UserDefaults.standard.set(true, forKey: "didCheckStarterModels")
        // AppKit may deliver a pending Service as soon as the provider is registered.
        NSApp.servicesProvider = services
    }
    private var idleForUpdate: Bool {
        !panel.isShown && filePicker == nil && RunLoop.current.currentMode != .eventTracking &&
        !busy && !refreshing && !catalog.localBusy && !catalog.scanningFolders &&
        !ToolInventory.shared.checking && !RepairSession.shared.working && !RepairSession.shared.awaitingBrowserCode &&
        !Downloads.shared.blocksUpdateRestart && !ModelBenchmark.isMeasuring &&
        !LocalModelRouter.shared.hasActiveClients && !sharedWebChat.blocksUpdateRestart &&
        pendingContextReloads.isEmpty && !quickAsk.hasContent && automationRequests == 0 &&
        workspace?.chat.blocksUpdateRestart != true && !conversations.values.contains { $0.chat.blocksUpdateRestart }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard panel.isShown else { return }
        if let computerUse {
            if computerUse.returningFromSettings { computerUse.checkAccess() }
            else { computerUse.refreshPermissions() }
        } else if restoreComputerUse() { render() }
    }

    @objc private func periodicRefresh() {
        guard exitIntent == nil else { return }
        if panel.isShown { computerUse?.refreshPermissions() }
        if AutomaticAppInstaller.shared.shouldRestart(enabled: AppUpdates.shared.automatic, idle: idleForUpdate) {
            exitIntent = .requestedRestart
            NSApp.terminate(nil)
        } else { refresh() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if exitIntent == .restarting || exitIntent == .quit {
            exitIntent = .quit // A second quit (including logout) supersedes an idle restart.
            return .terminateLater
        }
        let updating = exitIntent == .requestedRestart
        exitIntent = updating ? .restarting : .quit
        stopWatchingInstallation()
        let installedURL = Bundle.main.bundleURL
        sharedWebChat.suspendedForUpdate = true
        LocalModelRouter.shared.stop()
        func closeChats() {
            for session in conversations.values { session.chat.invalidate() }
            workspace?.chat.invalidate()
        }
        if !updating { closeChats() }
        Task { @MainActor in
            var installed = false
            do { installed = try await AutomaticAppInstaller.shared.finish(enabled: AppUpdates.shared.automatic) }
            catch { ModelActivity.shared.record("App update deferred: \(error.localizedDescription)", error: true) }
            if exitIntent == .restarting && !installed {
                // A busy controller or failed verification must not quit the working app.
                sender.reply(toApplicationShouldTerminate: false)
                exitIntent = nil
                sharedWebChat.suspendedForUpdate = false
                watchInstallation()
                render()
                return
            }
            if updating { closeChats() }
            ModelActivity.shared.record(exitIntent == .restarting ? "Restarting Roster after update." : "Roster closed.")
            await ModelActivity.shared.flush()
            if exitIntent == .restarting {
                do { try AppUpdateInstall.relaunchAfterExit(installed: installedURL) }
                catch {
                    ModelActivity.shared.record("Roster updated but couldn’t reopen automatically: \(error.localizedDescription)", error: true)
                    await ModelActivity.shared.flush()
                }
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        stopWatchingInstallation()
        Downloads.shared.save()
        LocalModelRouter.shared.stop()
        GlobalHotkey.shared.unregister()
        if let panelKeys { NSEvent.removeMonitor(panelKeys) }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel(); return true
    }
    @objc private func browse() { navigate(.catalog) }
    private func browse(_ url: URL) {
        guard let repo = Hub.repositoryID(from: url) else {
            ModelActivity.shared.record("Dropped link is not a Hugging Face model page.", error: true)
            notice = PanelNotice(title: "Unsupported link", detail: "Drop a link to a Hugging Face model page, for example https://huggingface.co/owner/repository.")
            render()
            return
        }
        catalog.openRepository(repo)
        navigate(.catalog)
    }
    private func stopWatchingInstallation() {
        bundleRecheckTask?.cancel()
        bundleRecheckTask = nil
        if let stream = bundleEvents {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            bundleEvents = nil
        }
    }

    // Recheck the seal on filesystem changes, not on every model status poll.
    private func watchInstallation() {
        stopWatchingInstallation()
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let path = Bundle.main.bundleURL.path
        guard let stream = FSEventStreamCreate(nil, { _, info, numEvents, _, eventFlags, _ in
            guard let info, numEvents > 0 else { return }
            let flags = UnsafeBufferPointer(start: eventFlags, count: numEvents)
            let rootChanged = flags.contains { ($0 & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)) != 0 }
            let onlyHistoryDone = flags.allSatisfy { ($0 & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)) != 0 }
            guard !onlyHistoryDone else { return }
            MainActor.assumeIsolated {
                let controls = Unmanaged<Controls>.fromOpaque(info).takeUnretainedValue()
                controls.scheduleBundleRecheck(rootChanged: rootChanged)
            }
        }, &context, [path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot)) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        if FSEventStreamStart(stream) { bundleEvents = stream }
        else { FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) }
    }

    private func scheduleBundleRecheck(rootChanged: Bool) {
        guard exitIntent == nil else { return }
        bundleRecheckTask?.cancel()
        bundleRecheckTask = Task { @MainActor [weak self] in
            // Let multi-file DMG copies or two-step bundle swaps settle before running codesign.
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled, let self, self.exitIntent == nil else { return }
            self.bundleRecheckTask = nil
            if rootChanged { self.watchInstallation() }
            if ToolInventory.shared.checking { self.inventoryChangedDuringCheck = true }
            else { ToolInventory.shared.recheckAfterBundleChange() }
        }
    }

    private func inventoryChecked() {
        let inventory = ToolInventory.shared
        guard exitIntent == nil else { return }
        if inventoryChangedDuringCheck {
            inventoryChangedDuringCheck = false
            inventory.recheckAfterBundleChange()
            return
        }
        if inventory.healthy && !checkedAutomaticPluginSetup {
            checkedAutomaticPluginSetup = true
            OmpPluginConnection.shared.setUp(manual: false)
        }
        let failed = inventory.hasChecked && !inventory.healthy
        if failed && !hadRequiredFailure {
            didAutoStart = true // A later repair is not an unattended launch request.
            landing = nil
            states = Array(repeating: "Unavailable", count: states.count)
            switch route {
            case .dashboard, .catalog, .workspace, .chat, .settings:
                if panel.isShown { selectLocalServices() }
                else { pendingServiceLanding = true }
            default: break // Don't interrupt troubleshooting or a sign-in.
            }
        } else if !failed { pendingServiceLanding = false }
        hadRequiredFailure = failed
        render()
        if inventory.healthy { refresh() }
    }

    private func selectLocalServices() {
        pendingServiceLanding = false; focusLocalServices = true
        landing = nil; notice = nil; banner = nil
        path = [.dashboard, .settings]
    }
    private func navigate(_ page: PanelRoute) {
        if page == .catalog && ToolInventory.shared.hasChecked && !ToolInventory.shared.healthy {
            _ = canRunModelControls(); return
        }
        pendingServiceLanding = false
        focusLocalServices = page == .settings && hadRequiredFailure
        landing = nil
        notice = nil
        banner = nil
        if route != page {
            // Panel-wide shortcuts can revisit a page from deeper in the stack.
            // Keep one entry and preserve the caller for Back.
            if page == .settings || page == .quickAsk {
                path.removeAll { $0 == page }
                // Removing it can leave the same page twice in a row; Back must always move.
                path = path.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
            }
            path.append(page)
        }
        if panel.isShown { render() } else { presentPanel() }
    }
    private func back() {
        if notice == nil { focusLocalServices = false }
        landing = nil
        if route == .repair && notice == nil && !RepairSession.shared.ready { RepairSession.shared.disconnect() }
        if notice != nil { notice = nil }
        else if route == .catalog && catalog.showingLocalImport && catalog.directory != nil { catalog.closeChooser() }
        else if route == .catalog && catalog.showingLocalImport { catalog.showingLocalImport = false }
        else if route == .catalog && catalog.confirming { catalog.confirming = false }
        else if route == .catalog && catalog.repo != nil { catalog.select(nil) }
        else if route == .workspace && workspace?.chat.browsing != nil { workspace?.chat.finishBrowsing(grant: false) }
        else if route == .catalog && setup.pending != nil { setup.cancelReview() }
        else if path.count > 1 {
            if route == .workspace { workspace?.chat.stopInteraction() }
            if route == .computerUse { endComputerUse() }
            path.removeLast()
        }
        render()
    }
    func popoverDidClose(_ notification: Notification) {
        if route == .history { historyVisit += 1 }
        previousApp = nil
        computerUse?.close()
        if computerUse?.enabled == false { computerUse = nil }
        if routedReview != nil { notice = nil }
        filePicker?.cancel(nil)
        if path.contains(.workspace) { workspace?.chat.stopInteraction() }
        if route != .repair || !RepairSession.shared.awaitingBrowserCode { RepairSession.shared.disconnect() }
    }
    @objc private func showPanel() {
        guard exitIntent == nil else { return }
        if NSApp.currentEvent?.type == .rightMouseUp { showContextMenu(); return }
        if panel.isShown { panel.performClose(nil); return }
        if pendingServiceLanding { selectLocalServices(); presentPanel(); return }
        if let computerUse, computerUse.returningFromSettings {
            landing = nil
            computerUse.checkAccess()
            presentPanel()
            return
        }
        if route == .repair && RepairSession.shared.awaitingBrowserCode {
            // Headless PKCE: the user left to sign in. Keep only the pending challenge and preview.
            landing = nil
        } else {
            if !hadRequiredFailure && landing == nil { landing = .firstReady }
            path = [.dashboard]
        }
        presentPanel()
    }
    private func ensureNavigationAvailable() throws {
        guard exitIntent == nil, notice == nil, filePicker == nil, workspace?.chat.pendingReview == nil,
              !RepairSession.shared.awaitingBrowserCode else {
            throw ChatFailure("Finish the open review in Roster first.")
        }
    }

    func openModelLibrary() throws {
        try ensureNavigationAvailable()
        landing = nil
        path = [.dashboard]
        if panel.isShown { render() } else { presentPanel() }
    }

    func openQuickAsk(question: String? = nil) throws {
        try ensureNavigationAvailable()
        if let question { try quickAsk.stage(question: question) }
        quickAsk.error = nil
        quickAsk.needsAccessibility = false
        quickAsk.highlight = nil
        quickAsk.focusRequest += 1
        if !panel.isShown { path = [.dashboard] }
        navigate(.quickAsk)
        host?.view.window?.makeKey()
    }

    @objc private func menuQuickAsk() { summonQuickAsk() }

    private func summonQuickAsk(selection: Bool = false) {
        if !selection, panel.isShown, route == .quickAsk, notice == nil {
            quickCommand(.dismiss)
            return
        }
        do {
            let app = NSWorkspace.shared.frontmostApplication
            try openQuickAsk()
            if selection { readSelection(in: app, action: .ask) }
        } catch {
            if route == .quickAsk { quickAsk.error = error.localizedDescription }
            else if panel.isShown { toast(error.localizedDescription) }
            else { presentPanel() }
        }
    }

    private func readSelection(in app: NSRunningApplication?, action: TextAction) {
        quickAsk.needsAccessibility = !ComputerPermission.accessibility.granted
        do { try quickAsk.stage(QuickText.selection(in: app), action: action) }
        catch { quickAsk.error = error.localizedDescription }
    }

    private func quickCommand(_ command: QuickAskView.Command) {
        guard route == .quickAsk, notice == nil else { return }
        do {
            switch command {
            case .dismiss:
                let app = previousApp
                panel.performClose(nil)
                if let app, !app.isTerminated { app.activate(options: []) }
            case .library: try openModelLibrary()
            case .selection: readSelection(in: previousApp, action: .explain)
            case .clipboard:
                quickAsk.needsAccessibility = false
                try quickAsk.stage(QuickText(pasteboard.string(forType: .string), label: "Clipboard text"), action: .summarize)
            case .send, .window:
                guard let i = activeIndex, canRunModelControls() else {
                    throw ChatFailure("Start a model in the library, then return with ⌘K.")
                }
                let model = models[i], chat = generalChat(for: model)
                if command == .send {
                    guard chat.sendQuickAsk(quickAsk.question, source: quickAsk.source) else {
                        throw ChatFailure("Wait for the current reply or finish editing in chat before sending.")
                    }
                    quickAsk.clear()
                }
                perform(.chat(i))
                if command == .window { navigate(.computerUse) }
            }
        } catch { quickAsk.error = error.localizedDescription }
    }

    private func waitForInventory() async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !didAutoStart || ToolInventory.shared.checking {
            try Task.checkCancellation()
            guard exitIntent == nil, ContinuousClock.now < deadline else {
                throw ChatFailure("Roster is still checking local models. Try again shortly.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard exitIntent == nil, ToolInventory.shared.healthy, !registrationCheckFailed else {
            throw ChatFailure("Check local services in Roster before running this shortcut.")
        }
    }

    func automationModels() async throws -> [String] {
        try await waitForInventory()
        return models.indices.filter { PanelModel.verifiedEndpointState(states[$0]) }.map { displayName(for: models[$0]) }
    }

    func automationAnswer(_ text: String, summarize: Bool) async throws -> String {
        automationRequests += 1
        defer { automationRequests -= 1 }
        try await waitForInventory()
        guard let index = activeIndex else { throw ChatFailure("Start a model in Roster before running this shortcut.") }
        let model = models[index]
        // Reinspect at the point of use instead of sending shortcut input to a cached port.
        let verified = await withCheckedContinuation { continuation in
            queue.async {
                let (ok, result) = control("inspect-library-kv", model)
                let inspection = ok ? LibraryContract.parseInspection(result) : nil
                continuation.resume(returning: inspection?.workerPID == model.workerPID && inspection?.port == model.port &&
                    PanelModel.verifiedEndpointState(inspection?.state ?? ""))
            }
        }
        try Task.checkCancellation()
        guard verified, exitIntent == nil, ToolInventory.shared.healthy, !ToolInventory.shared.checking,
              let i = models.firstIndex(where: { $0.id == model.id && $0.workerPID == model.workerPID && $0.port == model.port }),
              PanelModel.verifiedEndpointState(states[i]) else {
            throw ChatFailure("The local model changed. Check Roster and try again.")
        }
        return try await LocalAutomation.answer(text, summarize: summarize,
                                                api: LocalChatAPI(port: model.port, capabilities: capabilities(for: models[i])))
    }

    private func capabilities(for model: LocalModel) -> ModelCapabilities {
        let worker = LocalModelRouter.Worker(id: model.id, port: model.port, pid: model.workerPID)
        var launch = ModelCapabilities.launch(vision: model.hasVision, mlx: model.isMLX, splash: model.isSplash)
        launch.contextTokens = LocalModelRouter.shared.context(for: worker) ?? (model.slotContext > 0 ? model.slotContext : nil)
        launch.reasoningBudget = model.submittedReasoningBudget
        return LocalModelRouter.shared.capabilities(for: worker)?.resolvingUnknowns(from: launch) ?? launch
    }

    private func chooseScanFolder() {
        guard filePicker == nil, route == .catalog, !catalog.scanningFolders, canRunModelControls() else { return }
        let picker = NSOpenPanel()
        picker.title = "Scan for local models"
        picker.message = "Choose a folder to read now and on future scans. Complete GGUF models are added to your library without copying them. Remove the folder in Roster to stop scanning it."
        picker.prompt = "Scan folder"
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = false
        picker.directoryURL = Hub.models
        presentFilePanel(picker) { [weak self] in
            guard let self, let url = picker.url, self.canRunModelControls() else { return }
            self.catalog.showingLocalImport = true
            self.catalog.addModelFolder(url)
        }
    }

    // A separate system file dialog must not dismiss our transient popover and stop Workspace.
    private func presentFilePanel(_ picker: NSSavePanel, _ accepted: @escaping () -> Void) {
        guard filePicker == nil, panel.isShown else { return }
        filePicker = picker
        let previous = panel.behavior, origin = route
        panel.behavior = .applicationDefined
        picker.begin { [weak self] response in
            guard let self else { return }
            self.filePicker = nil
            self.panel.behavior = previous
            guard response == .OK, self.panel.isShown, self.route == origin, self.notice == nil else { return }
            accepted()
        }
    }

    private func presentPanel() {
        guard exitIntent == nil else { return }
        guard let button = item.button else { return }
        settings = Self.readSettings(); render(); refresh()
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() { previousApp = app }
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
        menu.addItem(NSMenuItem(title: "Roster", action: nil, keyEquivalent: ""))
        menu.addItem(withTitle: "Quick Ask…", action: #selector(menuQuickAsk), keyEquivalent: "k").target = self
        for (i, m) in models.enumerated() where PanelModel.verifiedEndpointState(states[i]) {
            let chat = NSMenuItem(title: "Chat with \(m.name)", action: #selector(menuChat(_:)), keyEquivalent: "")
            chat.target = self; chat.representedObject = m.id
            menu.addItem(chat)
        }
        let running = models.indices.filter { PanelModel.registered(states[$0]) }
        if !running.isEmpty {
            menu.addItem(.separator())
            let stop = NSMenuItem(title: "Stop all models", action: #selector(menuStopAll), keyEquivalent: "")
            stop.target = self
            menu.addItem(stop)
        }
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(menuSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        let quit = NSMenuItem(title: "Quit Roster", action: #selector(quitFromMenu), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)
        guard let button = item.button else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 6), in: button)
    }
    @objc private func menuChat(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let i = models.firstIndex(where: { $0.id == id }) else { return }
        perform(.chat(i)); if !panel.isShown { presentPanel() }
    }
    @objc private func menuSettings() { navigate(.settings) }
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
            pendingContextReloads.removeValue(forKey: models[i].id)
            ModelActivity.shared.record("Stop requested by Stop All.", model: models[i].name)
            states[i] = "Unavailable"
        }
        render()
        let snapshot = models, indexes = targets, requestPage = route
        queue.async {
            var failed: [String] = []
            for i in indexes {
                let (ok, text) = control("stop", snapshot[i])
                let model = snapshot[i]
                DispatchQueue.main.async {
                    ModelActivity.shared.record(ok ? "Stop accepted (Stop All)." : "Stop All: " + Self.failureCategory(text), model: model.name, error: !ok)
                    if ok { self.submitted.removeValue(forKey: model.id) }
                }
                if !ok { failed.append("\(snapshot[i].name): \(text)") }
            }
            DispatchQueue.main.async {
                if !failed.isEmpty {
                    self.reportFailure(self.failureNotice("Couldn’t stop all models", detail: failed.joined(separator: "\n")), on: requestPage)
                }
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

    @discardableResult private func generalChat(for model: LocalModel) -> ChatSession {
        if let session = conversations[model.id] { return session.chat }
        let chat = ChatSession(port: model.port, modelID: model.id, modelName: model.name, mode: .general, isSplash: model.isSplash)
        conversations[model.id] = (model.id, model.port, model.workerPID, chat)
        return chat
    }

    private func endComputerUse() {
        computerUse?.end()
        computerUse = nil
    }

    @discardableResult private func restoreComputerUse() -> Bool {
        guard computerUse == nil, notice == nil, case .modelSettings(let id) = route,
              !ModelToolAccess.computerUseDisabled(id),
              let i = models.firstIndex(where: { $0.id == id }), PanelModel.verifiedEndpointState(states[i]),
              ComputerPermission.accessibility.granted else { return false }
        computerUse = ComputerUse(chat: generalChat(for: models[i]))
        return true
    }

    private func configureComputerUse(_ id: String, enabled: Bool) {
        guard route == .modelSettings(id), notice == nil else { return }
        if enabled {
            guard let i = models.firstIndex(where: { $0.id == id }), PanelModel.verifiedEndpointState(states[i]) else { return }
            let session = ComputerUse(chat: generalChat(for: models[i]))
            session.setEnabled(true)
            computerUse = session
        } else {
            computerUse?.setEnabled(false)
            computerUse = nil
        }
        render()
    }

    private func render() {
        guard exitIntent == nil else { return }
        // A worker can be replaced between two polls without ever changing its port.
        func verified(_ session: Session) -> Bool {
            models.indices.contains { models[$0].id == session.id && models[$0].workerPID == session.workerPID &&
                models[$0].port == session.port && PanelModel.verifiedEndpointState(states[$0]) }
        }
        if let workspace, !WorkspaceFolder.accessEnabled || !verified(workspace) { closeWorkspace() }
        for (id, session) in conversations where !verified(session) {
            session.chat.invalidate(); conversations.removeValue(forKey: id)
        }
        if ToolInventory.shared.healthy, notice == nil, let landing {
            let target: Int?
            switch landing {
            case .firstReady: target = activeIndex
            case .model(let id): target = models.indices.first { models[$0].id == id && PanelModel.verifiedEndpointState(states[$0]) }
            }
            if let target {
                self.landing = nil
                let m = models[target]
                preferredModel = m.id
                generalChat(for: m)
                path = [.dashboard, .chat(id: m.id, name: m.name, port: m.port)]
            }
        }
        let index = activeIndex
        let dependenciesFailed = ToolInventory.shared.hasChecked && !ToolInventory.shared.healthy
        let failed = dependenciesFailed || states.contains { $0.hasPrefix("not running") }
        let waiting = !didAutoStart || submittingLaunchID != nil || !submitted.isEmpty || states.contains { $0 != "stopped" && !$0.hasPrefix("not running") }
        let activeLabel = index.map { i in
            (states[i] == "ready" ? "Serving " : states[i] == "sleeping" ? "Sleeping: " : "Checking readiness: ") + models[i].name
        }
        let label = dependenciesFailed ? (ToolInventory.shared.blockerSummary ?? "Required local service unavailable") + " · see Settings" : activeLabel ?? (failed ? "Model launch failed" : waiting ? "Checking model readiness" : "No model running")
        let activeBadge: MenuBarState? = index.map { states[$0] == "ready" ? .ready : states[$0] == "sleeping" ? .idle : .waiting }
        item.button?.image = Self.menuBarImages[dependenciesFailed ? .failed : activeBadge ?? (failed ? .failed : waiting ? .waiting : .idle)]
        item.button?.toolTip = label; item.button?.setAccessibilityLabel("Roster: " + label)
        let controlRoot = root.appendingPathComponent("LocalModels")
        let roleAssignments = ModelRole.allAssignments(controlRoot: controlRoot)
        let rows = zip(models, states).map { model, state in
            let features = capabilities(for: model)
            let pinnedRoles = ModelRole.allCases.filter {
                roleAssignments[$0.aliasID] == model.id && !model.isDraftHelper && ($0 != .vision || features.vision == true)
            }
            conversations[model.id]?.chat.updateCapabilities(features)
            if workspace?.id == model.id { workspace?.chat.updateCapabilities(features) }
            return PanelModel(id: model.id, name: displayName(for: model),
                       state: state, port: model.port, workerPID: model.workerPID, originalName: model.name, logURL: root.appendingPathComponent(model.logPath),
                       portMode: model.portMode, launchPending: submittingLaunchID == model.id || (state == "stopped" && submitted[model.id] != nil),
                       needsSetup: model.needsSetup, plan: humanizePlan(model.plan),
                       sharedFolderPath: WorkspaceFolder.configuredPath(modelID: model.id), source: model.source, weightsPath: model.weightsPath, sourceRoot: model.sourceRoot, healthWarning: model.healthWarning,
                       benchmark: model.benchmark, contextTokens: state == "stopped" ? nil : features.contextTokens,
                       plannedContextTokens: state == "stopped" && model.slotContext > 0 ? model.slotContext : nil,
                       capabilities: features, isMLX: model.isMLX, isSplash: model.isSplash, submittedReasoningBudget: model.submittedReasoningBudget,
                       roles: pinnedRoles, routerStats: LocalModelRouter.shared.stats(for: model.id, isSplash: model.isSplash),
                       isDraftHelper: model.isDraftHelper)
        }
        let routerRoutes = rows.filter { !$0.isDraftHelper && $0.endpointVerified && $0.workerPID > 0 }.map { m in
            LocalModelRouter.Route(worker: .init(id: m.id, port: m.port, pid: m.workerPID),
                                   alias: m.name, originalName: m.originalName ?? m.name,
                                   reasoningBudget: m.submittedReasoningBudget,
                                   sleeping: m.state == "sleeping", isSplash: m.isSplash)
        }
        LocalModelRouter.shared.updateRoutes(routerRoutes)
        LocalModelRouter.shared.updateRoleAliases(roleAssignments.filter { alias, id in
            rows.contains { $0.id == id && $0.roles.contains { $0.aliasID == alias } }
        })
        let installed: [LocalModelRouter.Installed] = ToolInventory.shared.healthy ? zip(rows, models).compactMap { row, model in
            guard !row.needsSetup, !row.isDraftHelper, row.stopped || row.endpointVerified || row.state == "checking" || row.state.hasPrefix("queued/loading") else { return nil }
            let context = row.contextTokens ?? model.slotContext
            guard (2...Int(Int32.max)).contains(context) else { return nil }
            let status = row.state == "sleeping" ? "sleep" : row.stopped ? "stopped" : row.state == "ready" ? "ready" : "loading"
            return .init(id: row.id, name: row.name, context: context, status: status, isMLX: row.isMLX, isSplash: row.isSplash, hasVision: model.hasVision,
                         decodeTokPerSec: row.benchmark?.decodeTokPerSec, startPlan: row.stopped ? row.decision : nil,
                         toolCallValid: row.benchmark?.agentReadiness?.toolCallValid, prefillTokPerSec: row.benchmark?.prefillTokPerSec)
        } : []
        LocalModelRouter.shared.updateInstalled(installed) { [weak self] id in
            guard let self else { throw CancellationError() }
            try await self.startRouted(id)
        }
        let routerEnabled = UserDefaults.standard.bool(forKey: LocalModelRouter.enabledKey)
        let savedRouterPort = UserDefaults.standard.integer(forKey: LocalModelRouter.portKey)
        let routerPort = (1024...65535).contains(savedRouterPort) ? UInt16(savedRouterPort) : LocalModelRouter.defaultPort
        LocalModelRouter.shared.sync(enabled: routerEnabled, port: routerPort)
        let dashboard = Dashboard(models: rows, busy: busy, budget: RecommendedModels.budgetGiB(wiredMB: settings.wiredMB)) {
            [weak self] action in self?.perform(action)
        }
        let changed: () -> Void = { [weak self] in self?.settings = Self.readSettings(); self?.render() }
        let guide = StarterGuide(setup: setup, models: rows, settings: Self.readSettings, externalServers: externalServers, busy: busy, restart: { [weak self] in self?.restartModel($0) }, changed: changed, openModel: { [weak self] id in self?.navigate(.modelSettings(id)) }, repair: { [weak self] in self?.navigate(.repair) })
        let size = panelSize()
        let settingsOrigin: ChatSession.Mode?
        switch path.dropLast().last {
        case .chat: settingsOrigin = .general
        case .workspace: settingsOrigin = .workspace
        default: settingsOrigin = nil
        }
        let localChat: ChatSession?
        if case .chat(let id, _, let port) = route {
            // Never substitute another active model (or its port) for a stopped chat.
            localChat = conversations[id].flatMap { $0.port == port ? $0.chat : nil }
        } else { localChat = index.flatMap { conversations[models[$0].id]?.chat } }
        let historyChat: ChatSession?
        if route == .history {
            switch path.dropLast().last {
            case .workspace: historyChat = workspace?.chat
            case .chat(let id, _, let port): historyChat = conversations[id].flatMap { $0.port == port ? $0.chat : nil }
            default: historyChat = nil
            }
        } else { historyChat = nil }
        if let computerUse, notice != nil || computerUse.chat.invalidated ||
            (route != .computerUse && route != .modelSettings(computerUse.chat.modelID)) {
            endComputerUse()
        } else if computerUse == nil, route == .computerUse, notice == nil,
                  case .chat(let id, _, let port) = path.dropLast().last,
                  let session = conversations[id], session.port == port {
            computerUse = ComputerUse(chat: session.chat)
        }
        if panel.isShown { restoreComputerUse() }
        // Confirmation replaces the History view. Its async restore may only
        // return from the same visit, never dismiss a newer page or notice.
        let visit = route == .history && notice == nil ? historyVisit : nil
        let content = ModelPanel(route: route, dashboard: dashboard, guide: guide, focusLocalServices: focusLocalServices, catalog: catalog, workspace: workspace?.chat, localChat: localChat, historyChat: historyChat, settingsOrigin: settingsOrigin, settings: Self.readSettings, changed: changed, notice: notice, banner: banner, back: { [weak self] in
            guard let self else { return }
            if let visit {
                guard self.historyVisit == visit, self.panel.isShown, self.notice == nil else { return }
            }
            self.back()
        }, confirm: { [weak self] in
            let action = self?.notice?.action; self?.notice = nil; action?(); self?.render()
        }, expanded: expanded, size: size, capsDirectory: root.appendingPathComponent("LocalModels/caps"), capsRestart: { [weak self] id in self?.restartModel(id) }, applySettingsRestart: { [weak self] id in self?.restartForSettingChange(id) },
        switchForBenchmark: { [weak self] model, splash in
            guard let self else { throw CancellationError() }
            return try await self.switchForBenchmark(model, splash: splash)
        }, toggleSize: { [weak self] in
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
        presentFilePanel: { [weak self] picker, accept in self?.presentFilePanel(picker, accept) },
        webLocation: { [weak self] session in
            guard let self, self.conversations[session.modelID]?.chat === session else { throw URLError(.cancelled) }
            return try await self.sharedWebChat.url(for: session)
        }, webFailure: { [weak self] message in
            ModelActivity.shared.record("Web chat could not be opened.", error: true)
            self?.notice = PanelNotice(title: "Couldn’t open Web chat", detail: message); self?.render()
        }, shareFolder: { [weak self] id, path in
            guard WorkspaceFolder.accessEnabled, let self, let model = self.models.first(where: { $0.id == id }) else { return }
            let path = (path as NSString).expandingTildeInPath
            guard path.hasPrefix("/") else { self.notice = PanelNotice(title: "Choose an absolute folder path", detail: "Use / or ~/ at the start of the path."); self.render(); return }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            self.notice = PanelNotice(title: "Share folder with \(model.name)?", detail: "\(url.path)\n\nWorkspace can read files here. Changing folders closes this model’s current Workspace. When you open a new Workspace, you can review requests for new .txt or .md files.", button: "Share folder", action: { [weak self] in
                guard WorkspaceFolder.accessEnabled else { return }
                do {
                    if url.path == WorkspaceFolder.sharedURL.path { _ = try WorkspaceFolder.grantDefault(modelID: id) }
                    else { _ = try WorkspaceFolder.grant(url, modelID: id) }
                    if self?.workspace?.id == id { self?.closeWorkspace() }
                    ModelActivity.shared.record("Workspace folder updated.", model: model.name)
                } catch {
                    self?.notice = PanelNotice(title: "Cannot share folder", detail: error.localizedDescription)
                    ModelActivity.shared.record("Could not update Workspace folder.", model: model.name, error: true)
                }
            })
            self.render()
        }, openActivity: { [weak self] in self?.navigate(.activity) }, openHistory: { [weak self] in self?.navigate(.history) },
        computerUse: computerUse, openComputerUse: { [weak self] in self?.navigate(.computerUse) },
        configureComputerUse: { [weak self] id, enabled in self?.configureComputerUse(id, enabled: enabled) },
        quickAsk: quickAsk, quickModel: index.map { rows[$0] }, openQuickAsk: { [weak self] in self?.summonQuickAsk() },
        quickCommand: { [weak self] in self?.quickCommand($0) },
        lastControlFailure: lastControlFailure, review: { [weak self] notice in self?.notice = notice; self?.render() }, onBenchmark: { [weak self] id, result in self?.applyBenchmarkResult(result, for: id) })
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
    private var benchmarkRevision = 0
    private func applyBenchmarkResult(_ result: ModelBenchmarkResult, for id: String) {
        if let idx = models.firstIndex(where: { $0.id == id }) {
            benchmarkRevision += 1
            models[idx].benchmark = result
            render()
        }
    }

    private func maybeRunFirstStartBenchmark() {
        #if !PANEL_TEST
        guard !busy, !ModelBenchmark.isMeasuring else { return }
        let controlRoot = root.appendingPathComponent("LocalModels")
        for (idx, model) in models.enumerated() where idx < states.count {
            guard states[idx] == "ready", !model.needsSetup,
                  model.weightsPath != nil, !model.isDraftHelper,
                  model.benchmark == nil, !autoBenchmarkedIDs.contains(model.id) else { continue }
            if conversations[model.id]?.chat.status != nil { continue }
            if workspace?.id == model.id && workspace?.chat.status != nil { continue }
            // Refresh already matched the full running configuration. Stale
            // measurements from another runtime must not suppress this check.
            autoBenchmarkedIDs.insert(model.id)
            let id = model.id, pid = model.workerPID
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !self.busy, !ModelBenchmark.isMeasuring,
                      let curIdx = self.models.firstIndex(where: { $0.id == id }),
                      curIdx < self.states.count, self.states[curIdx] == "ready",
                      self.models[curIdx].workerPID == pid,
                      self.conversations[id]?.chat.status == nil,
                      !(self.workspace?.id == id && self.workspace?.chat.status != nil) else { return }
                let current = self.models[curIdx]
                let panelModel = PanelModel(id: current.id, name: self.displayName(for: current),
                                            state: self.states[curIdx], port: current.port,
                                            workerPID: current.workerPID, weightsPath: current.weightsPath,
                                            capabilities: self.capabilities(for: current), isMLX: current.isMLX, isSplash: current.isSplash)
                do {
                    let result = try await ModelBenchmark.run(model: panelModel)
                    try ModelBenchmarkResult.save(result, id: id, controlRoot: controlRoot)
                    ModelActivity.shared.record("Measured local speed: \(result.shortDecode).", model: panelModel.name)
                    self.applyBenchmarkResult(result, for: id)
                } catch {
                    // Non-fatal: user can always measure manually from Model settings.
                }
            }
            break
        }
        #endif
    }

    private func displayName(for model: LocalModel) -> String {
        UserDefaults.standard.string(forKey: PanelModel.aliasKey(model.id)) ?? model.name
    }
    private func displayName(forID id: String) -> String? {
        if let model = models.first(where: { $0.id == id }) { return displayName(for: model) }
        if let starter = StarterModel.defaults.first(where: { $0.id == id }) { return starter.name }
        if id == CoderModel.id { return CoderModel.name }
        return nil
    }
    private func humanizeText(_ text: String) -> String {
        PlanContract.humanize(text, resolve: displayName(forID:))
    }
    private func humanizePlan(_ plan: String) -> String {
        guard let decision = PlanContract.decision(plan) else { return plan }
        let detail = PlanContract.detail(plan)
        guard !detail.isEmpty else { return plan }
        return "\(decision) \(humanizeText(detail))"
    }
    private func restartModel(_ id: String, portMode: String? = nil) {
        guard canRunModelControls() else { return }
        guard let i = models.firstIndex(where: { $0.id == id }), PanelModel.registered(states[i]), !busy else {
            ModelActivity.shared.record(busy ? "Restart blocked: another operation is in progress." : "Restart blocked: no running server.", model: displayName(forID: id), error: true)
            return
        }
        let model = models[i]
        guard !model.needsSetup else {
            ModelActivity.shared.record("Restart blocked: local model files or installation record missing.", model: model.name, error: true)
            reportFailure(failureNotice("Cannot restart \(model.name)", detail: "Restore its local model files and installation record first. The server has not been stopped."), on: route)
            render(); return
        }
        let target = portMode.map { $0 == "auto" ? "Use an available loopback port." : "Use loopback port \($0)." }
        notice = PanelNotice(title: "Restart \(model.name)?", detail: [target, "This ends the model’s active requests and disconnects its browser chat. Only this model will stop. Starting again requires its local files and enough available memory."].compactMap { $0 }.joined(separator: "\n\n"),
                             button: "Restart", action: { [weak self] in
            guard let self else { return }
            guard let current = self.models.firstIndex(where: { $0.id == id }), PanelModel.registered(self.states[current]),
                  self.models[current].workerPID == model.workerPID, self.models[current].port == model.port else {
                ModelActivity.shared.record("Restart cancelled: the registered server changed.", model: model.name, error: true)
                self.notice = PanelNotice(title: "Server changed", detail: "Review its current status before restarting.")
                return
            }
            self.mutate(self.models[current], verb: portMode == nil ? "restart" : "restart-port", openChat: false, argument: portMode)
        })
        render()
    }

    private func restartForSettingChange(_ id: String, label: String = "settings", portMode: String? = nil) {
        guard canRunModelControls() else { return }
        guard let i = models.firstIndex(where: { $0.id == id }), PanelModel.registered(states[i]), !busy else {
            ModelActivity.shared.record(busy ? "Restart blocked: another operation is in progress." : "Restart blocked: no running server.", model: displayName(forID: id), error: true)
            return
        }
        let model = models[i]
        guard !model.needsSetup else {
            ModelActivity.shared.record("Restart blocked: local model files or installation record missing.", model: model.name, error: true)
            reportFailure(failureNotice("Cannot restart \(model.name)", detail: "Restore its local model files and installation record first. The server has not been stopped."), on: route)
            render(); return
        }
        let generalSnap = conversations[id]?.chat.snapshotForReload()
        let workspaceSnap = workspace?.id == id ? workspace?.chat.snapshotForReload() : nil
        let hadChatInPath = path.contains { if case .chat(let chatID, _, _) = $0 { return chatID == id }; return false }
        let hadWorkspaceInPath = workspace?.id == id && path.contains(.workspace)
        pendingContextReloads[id] = PendingContextReload(
            modelID: id,
            label: label,
            previousWorkerPID: model.workerPID,
            general: generalSnap?.hasContent == true ? generalSnap : nil,
            workspace: workspaceSnap,
            hadChatInPath: hadChatInPath,
            hadWorkspaceInPath: hadWorkspaceInPath
        )
        mutate(model, verb: portMode == nil ? "restart" : "restart-port", openChat: false, argument: portMode)
        if panel.isShown { toast("Applying \(label) — restarting \(displayName(for: model))…") }
    }

    private func switchForBenchmark(_ previous: PanelModel, splash: Bool) async throws -> PanelModel {
        let id = previous.id
        guard !busy, let i = models.firstIndex(where: { $0.id == id }),
              models[i].workerPID == previous.workerPID, PanelModel.verifiedEndpointState(states[i]) else {
            throw ChatFailure("The worker changed or is busy. Select Auto again when it’s ready.")
        }
        autoBenchmarkedIDs.insert(id)
        restartForSettingChange(id, label: "backend")
        let deadline = ContinuousClock.now.advanced(by: .seconds(150))
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(400))
            guard let index = models.firstIndex(where: { $0.id == id }) else { break }
            if !busy && pendingContextReloads[id] == nil {
                let current = models[index]
                guard PanelModel.verifiedEndpointState(states[index]), current.workerPID != previous.workerPID,
                      current.isSplash == splash, current.weightsPath == previous.weightsPath else { break }
                return PanelModel(id: id, name: previous.name, state: states[index], port: current.port,
                                  workerPID: current.workerPID, weightsPath: current.weightsPath,
                                  capabilities: capabilities(for: current), isMLX: false, isSplash: splash)
            }
        }
        throw ChatFailure("Couldn’t verify the new backend. Check Activity before trying again.")
    }

    private func restorePendingContextReloads() -> String? {
        guard !busy else { return nil }
        var toastMessage: String?
        for (id, pending) in pendingContextReloads {
            guard let i = models.firstIndex(where: { $0.id == id }) else {
                pendingContextReloads.removeValue(forKey: id)
                continue
            }
            let state = states[i]
            let model = models[i]
            if PanelModel.verifiedEndpointState(state) {
                let isNewWorker = model.workerPID != pending.previousWorkerPID
                guard isNewWorker || submitted[id] == nil else { continue }
                pendingContextReloads.removeValue(forKey: id)
                let restoredNote = isNewWorker ? "Model restarted with updated \(pending.label)." : nil
                var reloadedTurns = 0
                if let snap = pending.general, conversations[id] == nil {
                    let chat = ChatSession(port: model.port, modelID: model.id, modelName: model.name, mode: .general, isSplash: model.isSplash)
                    chat.restoreReloadSnapshot(snap, notice: restoredNote)
                    conversations[id] = (model.id, model.port, model.workerPID, chat)
                    reloadedTurns = max(reloadedTurns, snap.turns.count)
                }
                if pending.hadChatInPath {
                    if conversations[id] == nil {
                        conversations[id] = (model.id, model.port, model.workerPID, ChatSession(port: model.port, modelID: model.id, modelName: model.name, mode: .general, isSplash: model.isSplash))
                    }
                    path = path.map { route in
                        if case .chat(let chatID, _, _) = route, chatID == id {
                            return .chat(id: model.id, name: displayName(for: model), port: model.port)
                        }
                        return route
                    }
                }
                if let snap = pending.workspace, WorkspaceFolder.accessEnabled, workspace == nil {
                    let chat = ChatSession(port: model.port, modelID: model.id, modelName: model.name, mode: .workspace, isSplash: model.isSplash)
                    if chat.folder?.grantID == snap.grantID {
                        chat.restoreReloadSnapshot(snap, notice: restoredNote)
                        workspace = (model.id, model.port, model.workerPID, chat)
                        reloadedTurns = max(reloadedTurns, snap.turns.count)
                        if pending.hadWorkspaceInPath && !path.contains(.workspace),
                           let settingsIdx = path.firstIndex(of: .modelSettings(id)) {
                            path.insert(.workspace, at: settingsIdx)
                        }
                    } else {
                        chat.invalidate()
                    }
                }
                if isNewWorker {
                    let summary = reloadedTurns > 0
                        ? "Updated \(pending.label) · reloaded \(reloadedTurns) \(reloadedTurns == 1 ? "turn" : "turns")"
                        : "Updated \(pending.label)"
                    ModelActivity.shared.record(summary + ".", model: model.name)
                    toastMessage = summary
                }
            } else if submitted[id] == nil && (state == "stopped" || state.hasPrefix("not running")) {
                pendingContextReloads.removeValue(forKey: id)
            }
        }
        return toastMessage
    }

    private func perform(_ action: PanelAction) {
        switch action {
        case .start, .confirmStart, .restart, .stop, .setPort, .selectChat, .chat, .workspace, .copy, .explain, .addModel, .addModelURL, .reviewRepository, .deleteModel, .removeFolderSource:
            guard canRunModelControls() else { return }
        case .revokeFolder, .setTool, .log, .settings, .modelSettings: break
        }
        switch action {
        case let .setTool(id, tool, enabled):
            guard let i = models.firstIndex(where: { $0.id == id }) else { return }
            switch tool {
            case .fetch:
                ModelToolAccess.setFetchEnabled(enabled, for: id)
            case .read:
                guard WorkspaceFolder.accessEnabled else { return }
                ModelToolAccess.setReadEnabled(enabled, for: id)
            case .fileRequests:
                if workspace?.id == id, path.contains(.workspace) {
                    workspace?.chat.setFileCreation(enabled)
                } else if enabled, ModelToolAccess.readEnabled(id), let folder = WorkspaceFolder.configuredPath(modelID: id) {
                    let pid = models[i].workerPID
                    notice = PanelNotice(title: "Open Workspace for \(displayName(for: models[i]))?",
                        detail: "\(folder)\n\nAllow new .txt or .md file requests for this session only. Review each destination and its contents before creating anything.",
                        button: "Open Workspace", action: { [weak self] in
                            guard let self, !self.busy, let current = self.models.firstIndex(where: { $0.id == id && $0.workerPID == pid }),
                                  WorkspaceFolder.configuredPath(modelID: id) == folder, ModelToolAccess.readEnabled(id) else { return }
                            self.perform(.workspace(current))
                            if self.route == .workspace, self.workspace?.id == id, self.workspace?.chat.folder?.path == folder {
                                self.workspace?.chat.setFileCreation(true)
                            }
                        })
                }
                render()
                return
            }
            conversations[id]?.chat.toolAccessChanged()
            if workspace?.id == id { workspace?.chat.toolAccessChanged() }
            render()
        case .revokeFolder(let id):
            guard let model = models.first(where: { $0.id == id }), let folder = WorkspaceFolder.configuredPath(modelID: id) else { return }
            notice = PanelNotice(title: "Remove \(model.name)’s folder access?", detail: "\(folder)\n\nThis removes only this model’s saved Workspace permission.", button: "Remove access", action: { [weak self] in
                if let workspace = self?.workspace, workspace.id == id { workspace.chat.revoke() }
                else { WorkspaceFolder.forget(modelID: id) }
            })
            render()
        case .explain(let i):
            guard models.indices.contains(i) else { return }
            if states[i].hasPrefix("not running") {
                notice = launchFailureNotice(models[i], reason: "The model stopped unexpectedly.", state: states[i])
                render(); return
            }
            showStartRestriction(models[i], attempted: false)
        case .chat(let i):
            guard models.indices.contains(i), PanelModel.verifiedEndpointState(states[i]) else { return }
            landing = .model(models[i].id); render()
        case .selectChat(let id):
            guard !busy, let i = models.firstIndex(where: { $0.id == id }) else { return }
            if PanelModel.verifiedEndpointState(states[i]) { perform(.chat(i)) }
            else if states[i] == "stopped" {
                if models[i].needsSetup { browse() }
                else { start(i, openChat: true) }
            }
        case .workspace(let i):
            guard WorkspaceFolder.accessEnabled, models.indices.contains(i), PanelModel.verifiedEndpointState(states[i]) else { return }
            let model = models[i]
            if workspace?.id != model.id || workspace?.port != model.port {
                closeWorkspace()
                let chat = ChatSession(port: model.port, modelID: model.id, modelName: model.name, mode: .workspace,
                                       isSplash: model.isSplash)
                workspace = (model.id, model.port, model.workerPID, chat)
            }
            navigate(.workspace)
        case .copy(let i): copyURL(i)
        case .confirmStart(let id):
            guard !busy, let i = models.firstIndex(where: { $0.id == id }), states[i] == "stopped" else { return }
            if PlanContract.decision(models[i].plan) != "start" { start(i, openChat: false); return }
            notice = PanelNotice(title: "Start \(models[i].name)?", detail: "Load the model into memory and serve it on this Mac.", button: "Start", action: { [weak self] in
                guard let self, !self.busy, let current = self.models.firstIndex(where: { $0.id == id }), self.states[current] == "stopped" else { return }
                self.start(current, openChat: false)
            })
            render()
        case .start(let id):
            if let i = models.firstIndex(where: { $0.id == id }) { start(i, openChat: activeIndex == nil) }
            else { ModelActivity.shared.record("Start blocked: model is no longer available.", model: displayName(forID: id), error: true) }
        case .stop(let id):
            if let i = models.firstIndex(where: { $0.id == id }), PanelModel.registered(states[i]) {
                let model = models[i]
                let canRequestLaunch = UserDefaults.standard.bool(forKey: LocalModelRouter.enabledKey)
                let nextLaunch = canRequestLaunch ? "You can start it again, or a request to Roster’s unified API can start it." : "It stays stopped until you start it again."
                notice = PanelNotice(title: "Stop \(model.name)?", detail: "This ends its active requests and disconnects its chats. \(nextLaunch)", button: "Stop", action: { [weak self] in
                    guard let self else { return }
                    guard let current = self.models.firstIndex(where: { $0.id == id }), PanelModel.registered(self.states[current]),
                          self.models[current].workerPID == model.workerPID, self.models[current].port == model.port else {
                        self.notice = PanelNotice(title: "Server changed", detail: "Review its current status before stopping.")
                        return
                    }
                    self.pendingContextReloads.removeValue(forKey: id)
                    self.mutate(self.models[current], verb: "stop", openChat: false)
                })
                render()
            } else { ModelActivity.shared.record("Stop blocked: no running server.", model: displayName(forID: id), error: true) }
        case .restart(let id): restartModel(id)
        case let .setPort(id, port):
            guard !busy, let i = models.firstIndex(where: { $0.id == id }) else { return }
            let mode = port.map(String.init) ?? "auto"
            if PanelModel.registered(states[i]) { restartForSettingChange(id, label: "port", portMode: mode) }
            else if states[i] == "stopped" { mutate(models[i], verb: "set-port", openChat: false, argument: mode) }
        case .log(let i): showLog(i)
        case .addModel: browse()
        case .addModelURL(let url): browse(url)
        case let .reviewRepository(id, search):
            catalog.review(id, from: search)
            navigate(.catalog)
        case .modelSettings(let id): navigate(.modelSettings(id))
        case .settings: navigate(.settings)
        case .deleteModel(let id): confirmDeleteModel(id)
        case .removeFolderSource(let id): confirmRemoveFolderSource(id)
        }
    }

    private struct RemovalWorker {
        let pid: Int, port: Int
        func matches(_ token: String) -> Bool {
            if pid == 0 { return token == "stopped" }
            let parts = token.split(separator: ":", omittingEmptySubsequences: false)
            return parts.count == 3 && Int(parts[0]) == pid && Int(parts[1]) == port && (Int64(parts[2]) ?? 0) > 0
        }
    }

    private func reviewedWorker(at index: Int) -> RemovalWorker? {
        let state = states[index], pid = models[index].workerPID, port = models[index].port
        guard !registrationCheckFailed else { return nil }
        if state == "stopped", pid == 0 { return .init(pid: 0, port: 0) }
        guard !state.hasPrefix("unknown"), !state.hasPrefix("not running"), PanelModel.registered(state),
              pid > 0, (1...65535).contains(port) else { return nil }
        return .init(pid: pid, port: port)
    }

    private func confirmDeleteModel(_ id: String) {
        guard !busy, let i = models.firstIndex(where: { $0.id == id }) else { return }
        let model = models[i], page = route
        guard let worker = reviewedWorker(at: i) else {
            notice = PanelNotice(title: "Cannot verify server registration", detail: "Wait for an updated model status. If a registration has no live worker, stop it explicitly before removing this model.")
            render(); refresh(); return
        }
        guard !Downloads.shared.hasDownload(for: id) else {
            notice = PanelNotice(title: "This model is in the download queue", detail: "Finish the download, or pause and dismiss it before removing this model.")
            render(); return
        }
        busy = true; render()
        queue.async { [self] in
            let result = Result {
                let (ok, token) = control("delete-identity", model)
                guard ok, worker.matches(token) else {
                    throw NSError(domain: "Roster", code: 1, userInfo: [NSLocalizedDescriptionKey: "The server changed or its identity could not be verified. Wait for updated status and review removal again."])
                }
                return (try Hub.removalPlan(for: id, weightsPath: model.weightsPath, sourceRoot: model.sourceRoot, root: root), token)
            }
            DispatchQueue.main.async { [self] in
                self.busy = false
                guard self.route == page else { self.render(); return }
                switch result {
                case .failure(let error):
                    self.notice = PanelNotice(title: "Cannot delete \(model.name)", detail: error.localizedDescription)
                case .success(let (plan, token)):
                    let sizeLine = plan.weightCount == 0 ? "No weight files were found on disk." :
                        "\(SizeText.bytes(plan.totalBytes)) across \(plan.weightCount + plan.packageFileCount) model files in \(plan.location)."
                    let stop = worker.pid > 0
                    let detail = "\(sizeLine)\n\nThe reviewed weights, settings, cache files and log will be moved together to the macOS Trash." +
                        (plan.packageFileCount > 0 ? "\nIncludes \(plan.packageFileCount) verified prepared Splash files and their preparation receipt." : "") +
                        (stop ? "\n\nThe running model (port \(worker.port)) will be stopped first." : "")
                    self.notice = PanelNotice(title: "Move \(model.name) to Trash?", detail: detail,
                        button: stop ? "Stop & Move to Trash" : "Move to Trash", action: { [weak self] in
                            self?.performDeleteModel(model, worker: token, plan: plan)
                        })
                }
                self.render()
            }
        }
    }

    private func performDeleteModel(_ model: LocalModel, worker: String, plan: Hub.ModelRemovalPlan) {
        let id = model.id
        guard !busy, canRunModelControls() else { return }
        guard let i = models.firstIndex(where: { $0.id == id }), reviewedWorker(at: i)?.matches(worker) == true,
              models[i].weightsPath == model.weightsPath, models[i].sourceRoot == model.sourceRoot else {
            notice = PanelNotice(title: "Model changed", detail: "Review model removal again."); render(); return
        }
        guard Downloads.shared.reserveRemoval(id) else {
            notice = PanelNotice(title: "Cannot remove this model", detail: "Finish the download, or pause and dismiss it before removing this model.")
            render(); return
        }
        let requestPage = route
        pendingContextReloads.removeValue(forKey: id)
        busy = true
        states[i] = "Unavailable" // Withdraw routing and invalidate chat sessions before touching launchd.
        render()
        queue.async {
            do {
                if let starter = StarterModel.defaults.first(where: { $0.id == id }), let cache = DownloadActivity.cache(starter),
                   ExternalTransfer.state(modelDirectory: cache.directory, partialFiles: cache.files) != nil {
                    throw NSError(domain: "Roster", code: 1, userInfo: [NSLocalizedDescriptionKey: "An external download is using this model. Finish it before removing the model."])
                }
                try Hub.trashManagedModel(plan, drain: { lock in
                    let (ok, text) = control("delete-drain", model, argument: worker, input: lock)
                    guard ok else { throw NSError(domain: "Roster", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
                })
                DispatchQueue.main.async {
                    Downloads.shared.finishRemoval()
                    UserDefaults.standard.removeObject(forKey: PanelModel.aliasKey(id))
                    ModelToolAccess.forget(id)
                    if UserDefaults.standard.string(forKey: Self.autoStartKey) == id {
                        UserDefaults.standard.removeObject(forKey: Self.autoStartKey)
                    }
                    WorkspaceFolder.forget(modelID: id)
                    self.submitted.removeValue(forKey: id)
                    self.path.removeAll { $0 == .modelSettings(id) }
                    ModelActivity.shared.record("Moved model to Trash.", model: model.name)
                    self.busy = false
                    self.toast("Moved \(model.name) to Trash")
                    self.refresh()
                }
            } catch {
                DispatchQueue.main.async {
                    Downloads.shared.finishRemoval()
                    ModelActivity.shared.record("Could not move model to Trash.", model: model.name, error: true)
                    self.reportFailure(self.failureNotice("Could not move \(model.name) to Trash", detail: error.localizedDescription), on: requestPage)
                    self.busy = false; self.render(); self.refresh()
                }
            }
        }
    }

    private func confirmRemoveFolderSource(_ id: String) {
        guard !busy, let model = models.first(where: { $0.id == id }), let folderPath = model.sourceRoot else { return }
        notice = PanelNotice(title: "Stop scanning this folder?",
                             detail: "\(folderPath)\n\nRoster will stop indexing models from this folder. No files on disk will be deleted.",
                             button: "Remove folder", action: { [weak self] in
            guard let self, !self.busy, self.models.contains(where: { $0.id == id && $0.sourceRoot == folderPath }) else { return }
            self.busy = true
            self.catalog.removeModelFolder(URL(fileURLWithPath: folderPath, isDirectory: true)) { [weak self] issue in
                guard let self else { return }
                self.busy = false
                if let issue {
                    self.notice = PanelNotice(title: "Could not finish removing the folder", detail: issue)
                } else {
                    self.path.removeAll { $0 == .modelSettings(id) }
                    self.toast("Removed folder source")
                }
                self.render(); self.refresh()
            }
            self.render()
        })
        render()
    }
    private func closeWorkspace() {
        workspace?.chat.invalidate(); workspace = nil; path.removeAll { $0 == .workspace }
    }
    private func showStartRestriction(_ model: LocalModel, attempted: Bool) {
        let reason = Self.explainDetail(humanizePlan(model.plan))
        let explanation = controlFailure("Cannot start \(displayName(for: model))", detail: reason, model: model, rawText: model.plan)
        if attempted {
            ModelActivity.shared.record("Start: " + Self.failureCategory(model.plan), model: displayName(for: model), error: true)
            reportFailure(explanation, on: route)
        } else { notice = explanation }
        render()
    }
    private static func explainDetail(_ plan: String) -> String {
        let reason = PlanContract.detail(plan)
        // Admission joins its facts with "; ". One per line reads far better in a notice.
        return reason.split(separator: "; ").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
    }

    // Activity persists across launches: classify the failure, never journal a
    // command's output, a filename, a URL, or a server log excerpt.
    private static func failureCategory(_ detail: String) -> String {
        let text = detail.lowercased()
        if ["memory", "budget", "gib", "metal"].contains(where: text.contains) { return "Memory admission check did not pass." }
        if ["port", "endpoint", "listener"].contains(where: text.contains) { return "Server endpoint unavailable." }
        if ["runtime", "launcher", "admission helper"].contains(where: text.contains) { return "Required runtime or helper unavailable." }
        if ["gguf", "weights", "model files", "model record", "model location", "shard"].contains(where: text.contains) { return "Model files or installation record could not be verified." }
        if ["stopping", "shutdown", "remove", "previous stop"].contains(where: text.contains) { return "Previous server shutdown not verified." }
        if text.contains("lifecycle lock") || text.contains("lock is unavailable") || text.contains("in progress") { return "Model operation lock unavailable." }
        if text.contains("log") { return "Model log unavailable." }
        if text.contains("launchd") || text.contains("managed jobs") { return "Launch service request failed." }
        return "Model controller could not complete the operation."
    }

    private func failureNotice(_ title: String, detail: String, button: String? = nil, action: (() -> Void)? = nil) -> PanelNotice {
        let inventoryReport = ToolInventory.shared.report
        return PanelNotice(title: title, detail: detail, button: button, action: action, copyReport: { [weak self] in
            guard let self else { return }
            let report = [title, detail, inventoryReport].filter { !$0.isEmpty }.joined(separator: "\n\n")
            self.pasteboard.clearContents()
            self.toast(self.pasteboard.setString(report, forType: .string) ? "Copied report" : "Couldn’t copy report")
        })
    }
    private func controlFailure(_ title: String, detail: String, model: LocalModel, rawText: String? = nil) -> PanelNotice {
        let source = rawText ?? detail
        let friendly = humanizeText(detail)
        if source.contains("is already in use"), source.contains("Port ") {
            return failureNotice(title, detail: friendly, button: "Use available port") { [weak self] in
                self?.perform(.setPort(model.id, nil))
            }
        }
        if (source.contains("Cannot verify the memory reserved") || source.contains("Cannot verify the endpoint")),
           let peerID = PlanContract.referencedModelID(in: source),
           let peerIndex = models.indices.first(where: { models[$0].id == peerID && PanelModel.registered(states[$0]) }) {
            let peerName = displayName(for: models[peerIndex])
            return failureNotice(title, detail: friendly, button: "Stop \(peerName)") { [weak self] in
                self?.perform(.stop(peerID))
            }
        }
        if source.hasPrefix("blocked needs about "), source.contains(", budget is ") {
            return failureNotice(title, detail: friendly, button: "Find a smaller model") { [weak self] in
                self?.perform(.addModel)
            }
        }
        return failureNotice(title, detail: friendly)
    }

    private func reportFailure(_ failure: PanelNotice, on requestPage: PanelRoute) {
        lastControlFailure = failure
        if notice == nil, route == requestPage, !hadRequiredFailure { notice = failure }
    }
    private func showLog(_ i: Int) {
        let model = models[i]
        navigate(.log(name: model.name, url: root.appendingPathComponent(model.logPath)))
    }
    private func copyURL(_ i: Int) {
        guard models.indices.contains(i), PanelModel.verifiedEndpointState(states[i]) else { return }
        let base = "http://127.0.0.1:\(models[i].port)/v1"
        pasteboard.clearContents()
        pasteboard.setString(base, forType: .string)
        toast("Copied \(base)")
    }
    private func toast(_ message: String) {
        banner = message
        render()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if self.banner == message { self.banner = nil; self.render() }
        }
    }
    private func recordInspections(_ snapshots: [(LocalModel, String)]) {
        let activity = ModelActivity.shared
        var previous = Dictionary(uniqueKeysWithValues: models.indices.map { (models[$0].id, $0) })
        for (model, state) in snapshots {
            if state == "ready" || state == "sleeping" || state == "stopped" {
                activity.clearStatusVerificationError(for: model.name)
            }
            let index = previous.removeValue(forKey: model.id)
            let old = index.map { inspectedStates[$0] }
            let replaced = index.map { models[$0].workerPID > 0 && model.workerPID > 0 && models[$0].workerPID != model.workerPID } ?? false
            let requestPage = submitted[model.id]
            let afterSubmission = requestPage != nil
            let finished = state == "ready" || state == "sleeping" || state == "stopped" || state.hasPrefix("not running")
            guard state != old || replaced || (afterSubmission && finished) else { continue }
            if finished { submitted.removeValue(forKey: model.id) }
            switch state {
            case "ready":
                activity.record(replaced ? "Replacement server verified ready." : "Server verified ready.", model: model.name)
                #if !PANEL_TEST
                if let old, !PanelModel.verifiedEndpointState(old) { notifier.notify("\(model.name) ready", "http://127.0.0.1:\(model.port)/v1") }
                #endif
            case "sleeping":
                activity.record("Model sleeping; the next request wakes it.", model: model.name)
            case "checking":
                activity.record("Server reachable; checking model readiness.", model: model.name)
            case "stopped":
                if afterSubmission {
                    launchFailed(model, reason: "The model stopped before it finished loading.", state: state, requestPage: requestPage)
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
                if loading {
                    launchFailed(model, reason: message, state: state, requestPage: requestPage)
                } else {
                    activity.record(message + Self.exitDetail(state), model: model.name, error: true)
                }
                #if !PANEL_TEST
                if old == "ready" || loading { notifier.notify("\(model.name) is not running", "Check its log in Roster.") }
                #endif
            default:
                activity.record("Could not verify server status.", model: model.name, error: true)
            }
        }
        for i in previous.values where PanelModel.registered(inspectedStates[i]) || submitted[models[i].id] != nil {
            let model = models[i]
            if let page = submitted.removeValue(forKey: model.id) {
                launchFailed(model, reason: "The submitted model disappeared from the managed model list before readiness could be verified.", state: nil, requestPage: page)
            } else { activity.record("Server no longer visible in the managed model list.", model: model.name) }
        }
        if let pending = activity.pendingError,
           pending.message == "Could not verify server status.",
           let missingModel = pending.model,
           !snapshots.contains(where: { $0.0.name == missingModel }) {
            activity.clearStatusVerificationError(for: missingModel)
        }
    }
    private static func exitDetail(_ state: String) -> String {
        // Only persist validated numeric facts, never a command's output.
        for (prefix, label) in [("not running (last exit status ", "Exit status"), ("not running (terminated by signal ", "Signal")] where state.hasPrefix(prefix) {
            if let code = UInt32(state.dropFirst(prefix.count).prefix(while: \.isNumber)) { return " \(label) \(code)." }
        }
        return ""
    }
    private func launchFailed(_ model: LocalModel, reason: String, state: String?, requestPage: PanelRoute?) {
        ModelActivity.shared.record(reason + (state.map(Self.exitDetail) ?? ""), model: model.name, error: true)
        reportFailure(launchFailureNotice(model, reason: reason, state: state), on: requestPage ?? .dashboard)
    }
    private func launchFailureNotice(_ model: LocalModel, reason: String, state: String?) -> PanelNotice {
        let detail = state.map { reason + "\nController status: " + $0 } ?? reason
        var failure = failureNotice("Could not start \(model.name)", detail: detail)
        failure.logURL = root.appendingPathComponent(model.logPath)
        return failure
    }
    private func canRunModelControls() -> Bool {
        let inventory = ToolInventory.shared
        guard inventory.healthy && !inventory.checking else {
            if inventory.hasChecked && !inventory.healthy {
                selectLocalServices()
            } else {
                notice = PanelNotice(title: "Checking local services", detail: "Wait for verification to finish before using model controls.")
            }
            if panel.isShown { render() } else { presentPanel() }
            return false
        }
        return true
    }
    @objc private func refresh() {
        guard exitIntent == nil else { return }
        guard ToolInventory.shared.healthy && !ToolInventory.shared.checking else { return }
        if filePicker == nil { catalog.refreshModelFolders() }
        guard !busy && !refreshing else { return }; refreshing = true
        let scanExternal = route == .settings && panel.isShown
        let measuredAtStart = benchmarkRevision
        queue.async {
            let external = scanExternal ? control("external") : nil
            let observed = external.map { ok, text in ok ? (text.isEmpty ? "None detected" : text) : "Detection unavailable" }
            let (listed, registrations) = control("registered")
            let snapshots = LocalModel.candidates(in: root, registeredHubIDs: listed ? registrations.split(separator: "\n") : []).compactMap { entry -> (LocalModel, String)? in
                var m = entry
                let (ok, output) = control("inspect-library-kv", m)
                // Incomplete staging isn't a library entry. A registered server remains
                // manageable even if its weights are moved after launch (or the UI restarts).
                guard ok, let info = LibraryContract.parseInspection(output) else { return m.needsSetup ? nil : (m, "Unavailable") }
                let port = info.port
                m.port = port
                m.workerPID = info.workerPID
                m.portMode = info.portMode
                m.slotContext = info.slotContext
                m.isSplash = info.backend == "splash"
                m.hasVision = info.hasVision
                if info.port > 0 { m.isMLX = info.backend == "mlx" }
                switch info.budget {
                case "default": m.submittedReasoningBudget = .runtimeDefault
                case "0": m.submittedReasoningBudget = .off
                case "-1": m.submittedReasoningBudget = .unlimited
                default: m.submittedReasoningBudget = Int(info.budget).map(ReasoningBudget.tokens)
                }
                let state = info.state
                var plannedSlots: Int?
                if m.needsSetup {
                    guard PanelModel.registered(state) else { return nil }
                }
                if state == "stopped" && !m.needsSetup {
                    let (known, output) = control("plan-library-kv", m)
                    if known, let planned = LibraryContract.parsePlan(output) {
                        m.slotContext = planned.slotContext
                        plannedSlots = planned.slots
                        m.isSplash = planned.slotContext > 0 && planned.backend == "splash"
                        m.hasVision = planned.hasVision
                        m.isDraftHelper = planned.isDraftHelper
                        m.plan = planned.plan
                    } else { m.plan = "blocked Could not verify the launch profile." }
                }
                if !m.needsSetup, let path = m.weightsPath {
                    let controlRoot = root.appendingPathComponent("LocalModels")
                    let records = ModelBenchmarkResult.load(id: m.id, controlRoot: controlRoot)
                    if !records.isEmpty {
                        if PanelModel.verifiedEndpointState(state), let worker = ModelBenchmark.Worker.inspect(id: m.id, path: path, port: port, pid: m.workerPID) {
                            m.benchmark = records.first { $0.matches(worker.config) }
                        } else if m.isSplash, let plannedSlots,
                                  let artifact = Hub.benchmarkIdentity(path: path, mlx: false,
                                      projector: m.hasVision ? path + ".splash/" + SplashPackage.visionCompanion.destination : nil) {
                            var config = ModelBenchmarkResult.Config(modelID: m.id, artifact: artifact, backend: "splash",
                                contextTokens: m.slotContext, kvCache: "bf16", parallelSlots: plannedSlots,
                                draftPath: path + ".splash", mtp: false, generation: nil)
                            config.resolveSettings(controlRoot: controlRoot, publisher: records.contains { $0.config?.sampling != nil }
                                ? ModelBenchmarkResult.Config.publisherDefaults(id: m.id) : nil)
                            m.benchmark = records.first { $0.matches(config) }
                        }
                    }
                }
                if state == "ready" {
                    let (overflows, truncations) = LiveModelHealth.scanLog(root.appendingPathComponent(m.logPath))
                    if overflows > 0 { m.healthWarning = "Context limit hit" }
                    else if truncations > 0 { m.healthWarning = "Output limit hit" }
                }
                return (m, PanelModel.verifiedEndpointState(state) && (m.workerPID <= 0 || !(1...65535).contains(port)) ? "Unavailable" : state)
            }
            let list = snapshots.map(\.0), values = snapshots.map(\.1)
            DispatchQueue.main.async {
                self.refreshing = false
                guard !self.busy, ToolInventory.shared.healthy && !ToolInventory.shared.checking else { return }
                // A long wake or profile inspection can finish after a benchmark.
                // Reinspect rather than publishing the previous worker's receipt.
                guard measuredAtStart == self.benchmarkRevision else { self.refresh(); return }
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
                if initial || externalChanged || self.models != list || self.states != values || self.inspectedStates != values || !self.submitted.isEmpty || !self.pendingContextReloads.isEmpty || self.settings != latest {
                    self.recordInspections(snapshots)
                    self.models = list; self.states = values; self.inspectedStates = values; self.settings = latest
                    let reloadToast = self.restorePendingContextReloads()
                    self.render()
                    if let reloadToast, self.panel.isShown { self.toast(reloadToast) }
                }
                if !self.pendingContextReloads.isEmpty {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak controls = self] in
                        guard let controls, !controls.pendingContextReloads.isEmpty, !controls.busy, !controls.refreshing else { return }
                        controls.refresh()
                    }
                }
                self.maybeRunFirstStartBenchmark()
                // Startup is a one-shot decision, even if nothing was eligible.
                // Otherwise a later explicit Stop can trigger an immediate restart.
                // An automatic app update preserves deliberately stopped models, too.
                guard initial, !CommandLine.arguments.contains("--after-update") else { return }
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
    // A request for an already-submitted worker waits on the same inspections
    // as the panel. Approval, submission and loading all have an upper bound.
    private func startRouted(_ id: String) async throws {
        try Task.checkCancellation()
        guard exitIntent == nil, ToolInventory.shared.healthy, !ToolInventory.shared.checking else {
            throw StartFailure("Roster’s local services are unavailable.")
        }
        guard !busy, routedStart == nil else { throw StartFailure("Another model operation is in progress.") }
        guard let i = models.firstIndex(where: { $0.id == id }), !models[i].needsSetup else { throw StartFailure("The model is no longer installed.") }
        if PanelModel.verifiedEndpointState(states[i]) { return }
        let request = RoutedStart()
        routedStart = request
        defer {
            request.cancellation.cancel()
            routedStart = nil
            if routedReview === request { notice = nil; render() }
        }
        let deadline = ContinuousClock.now + .seconds(120)
        func check() throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw StartFailure("Timed out waiting for Roster to start the model.") }
            guard exitIntent == nil, ToolInventory.shared.healthy, !ToolInventory.shared.checking,
                  UserDefaults.standard.bool(forKey: LocalModelRouter.enabledKey) else { throw CancellationError() }
        }
        if states[i] == "stopped", submitted[id] == nil {
            let model = models[i]
            guard let decision = PlanContract.decision(model.plan), ["start", "start-anyway", "trial", "switch"].contains(decision) else {
                throw StartFailure("Roster did not clear the launch: \(humanizeText(PlanContract.detail(model.plan)))")
            }
            func candidate() throws -> LocalModel {
                guard !busy, let current = models.firstIndex(where: { $0.id == id }), states[current] == "stopped",
                      !models[current].needsSetup, submitted[id] == nil, models[current].weightsPath == model.weightsPath,
                      models[current].portMode == model.portMode, models[current].slotContext == model.slotContext,
                      PlanContract.decision(models[current].plan) == decision else {
                    throw StartFailure("The model or its admission plan changed. Retry the request.")
                }
                return models[current]
            }
            func submit(_ verb: String, argument: String? = nil) async throws -> RoutedStart.Submission {
                try check()
                request.submission = nil
                mutate(try candidate(), verb: verb, openChat: false, argument: argument, routed: request)
                while true {
                    try check()
                    if let result = request.submission { return try result.get() }
                    try await Task.sleep(for: .milliseconds(150))
                }
            }
            // Only the worker can arbitrate a direct API wake racing a switch.
            // A declined handoff never authorizes the ordinary switch verb.
            var needsReview = decision != "start"
            if decision == "switch" {
                guard notice == nil, filePicker == nil else { throw StartFailure("Finish the current review in Roster and retry.") }
                needsReview = try await submit("switch-sleeping") == .reviewSwitch
            }
            if needsReview {
                guard notice == nil, filePicker == nil else { throw StartFailure("Finish the current review in Roster and retry.") }
                var argument: String?
                let review = launchReview(model, decision: decision, plan: model.plan) { token in
                    argument = token; request.approved = true
                }
                guard review.action != nil else { throw StartFailure(review.detail) }
                notice = review; routedReview = request
                if panel.isShown { render() } else { presentPanel() }
                while !request.approved {
                    try check()
                    guard routedReview === request, panel.isShown else { throw StartFailure("The model launch was not approved.") }
                    _ = try candidate()
                    try await Task.sleep(for: .milliseconds(150))
                }
                _ = try await submit(decision, argument: argument)
            } else if decision == "start" {
                _ = try await submit("start")
            }
        }
        while true {
            try check()
            guard let current = models.firstIndex(where: { $0.id == id }), !models[current].needsSetup else { throw StartFailure("The model is no longer installed.") }
            let state = states[current]
            if PanelModel.verifiedEndpointState(state) { return }
            guard state == "checking" || state.hasPrefix("queued/loading") || (state == "stopped" && submitted[id] != nil) else {
                throw StartFailure("The model did not start. Check its status in Roster.")
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    private func start(_ i: Int, openChat: Bool = false) {
        guard submitted[models[i].id] == nil else { return }
        guard !busy, states[i] == "stopped", !models[i].needsSetup else {
            ModelActivity.shared.record(busy ? "Start blocked: another operation is in progress." : "Start blocked: model is not available for launch.", model: models[i].name, error: true)
            return
        }
        let model = models[i], decision = PlanContract.decision(models[i].plan)
        if let decision, decision == "start-anyway" || decision == "switch" {
            notice = launchReview(model, decision: decision, plan: model.plan) { [weak self] token in
                guard let self, let current = self.models.firstIndex(where: { $0.id == model.id }),
                      self.states[current] == "stopped", !self.models[current].needsSetup else { return }
                self.mutate(self.models[current], verb: decision, openChat: openChat, argument: token)
            }
            render(); return
        }
        if decision == "trial" {
            mutate(model, verb: "trial", openChat: openChat)
            return
        }
        if decision == "start" { mutate(model, verb: "start", openChat: openChat) }
        else { showStartRestriction(model, attempted: true) }
    }
    private func launchReview(_ model: LocalModel, decision: String, plan: String, approved: @escaping (String?) -> Void) -> PanelNotice {
        let name = displayName(for: model)
        if decision == "switch" {
            let running = models.indices.filter { models[$0].id != model.id && PanelModel.registered(states[$0]) }
            var identities = [String]()
            for i in running {
                guard let worker = reviewedWorker(at: i), let pid = pid_t(exactly: worker.pid), pid > 0 else {
                    return PanelNotice(title: "Cannot verify running models", detail: "Review the running models in Roster before switching.")
                }
                var info = proc_bsdinfo()
                let size = Int32(MemoryLayout.size(ofValue: info))
                guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_start_tvsec > 0 else {
                    return PanelNotice(title: "Server changed", detail: "Wait for updated model status and review the switch again.")
                }
                identities.append("\(models[i].id) \(pid):\(worker.port):\(info.pbi_start_tvsec)")
            }
            guard !identities.isEmpty else { return PanelNotice(title: "Server changed", detail: "Wait for updated model status and review the switch again.") }
            let token = identities.joined(separator: "\n")
            let names = running.map { displayName(for: models[$0]) }.joined(separator: ", ")
            return PanelNotice(title: "Switch to \(name)?", detail: "\(humanizeText(PlanContract.detail(plan)))\n\nStop other models as needed? Their active requests will end.\n\nCurrently running: \(names).", button: "Switch", action: { approved(token) })
        }
        if decision == "trial" {
            return PanelNotice(title: "Try starting \(name)?", detail: humanizeText(PlanContract.detail(plan)), button: "Start trial", action: { approved(nil) })
        }
        let estimate = PlanContract.detail(plan).prefix { $0 != ";" }
        return PanelNotice(title: "Low available memory", detail: "\(name) \(estimate). Starting it may slow down your Mac or fail.", button: "Start Anyway", action: { approved(nil) })
    }
    private func mutate(_ model: LocalModel, verb: String, openChat: Bool, argument: String? = nil, routed: RoutedStart? = nil) {
        guard canRunModelControls() else {
            routed?.submission = .failure(StartFailure("Roster’s local services are unavailable.")); return
        }
        let operation = verb == "switch-sleeping" ? "Sleep-only switch" : verb == "start-anyway" ? "Start Anyway" : verb == "set-port" ? "Port change" : verb == "restart-port" ? "Restart with new port" : verb.capitalized
        guard !busy else {
            ModelActivity.shared.record("\(operation) blocked: another operation is in progress.", model: model.name, error: true)
            routed?.submission = .failure(StartFailure("Another model operation is in progress."))
            return
        }
        ModelActivity.shared.record("\(operation) requested.", model: model.name)
        if openChat { landing = .model(model.id); path = [.dashboard] }
        let interruptsTarget = verb == "stop" || verb == "restart" || verb == "restart-port"
        if verb == "switch" || (interruptsTarget && workspace?.id == model.id) { closeWorkspace() }
        // These endpoints are no longer verified until the post-operation refresh.
        if interruptsTarget || verb == "switch" {
            for i in models.indices where PanelModel.verifiedEndpointState(states[i]) && (verb == "switch" || models[i].id == model.id) {
                states[i] = "Unavailable"
            }
        }
        if verb != "stop" && verb != "set-port" { submittingLaunchID = model.id }
        busy = true; render()
        let requestPage = route
        let cancellation = routed?.cancellation
        queue.async { [self] in
            let (ok, text) = cancellation?.isCancelled == true ? (false, "Launch cancelled.") : control(verb, model, argument: argument)
            DispatchQueue.main.async {
                self.submittingLaunchID = nil
                if verb == "switch-sleeping", !ok, PlanContract.decision(text) == "switch", let routed {
                    routed.submission = .success(.reviewSwitch)
                    self.busy = false
                    self.render()
                    return
                }
                routed?.submission = ok ? .success(.accepted) : .failure(StartFailure(Self.failureCategory(text)))
                if ok {
                    if verb == "stop" { self.submitted.removeValue(forKey: model.id) }
                    else if verb != "set-port" { self.submitted[model.id] = requestPage }
                    let message = verb == "set-port" ? "Port preference saved." : verb == "stop" ? "Stop accepted." : "\(operation) accepted; awaiting readiness check."
                    ModelActivity.shared.record(message, model: model.name)
                } else {
                    ModelActivity.shared.record(operation + ": " + Self.failureCategory(text), model: model.name, error: true)
                }
                if !ok {
                    self.landing = nil
                    let failure: PanelNotice
                    if routed == nil, PlanContract.decision(text) == "start-anyway" {
                        failure = self.launchReview(model, decision: "start-anyway", plan: text) { [weak self] _ in
                            guard let self, let i = self.models.firstIndex(where: { $0.id == model.id }),
                                  self.states[i] == "stopped", !self.models[i].needsSetup else { return }
                            self.mutate(self.models[i], verb: "start-anyway", openChat: openChat)
                        }
                    } else { failure = self.controlFailure("\(operation) failed for \(self.displayName(for: model))", detail: self.humanizeText(text), model: model, rawText: text) }
                    self.reportFailure(failure, on: requestPage)
                }
                else if ["start", "switch", "switch-sleeping"].contains(verb) && UserDefaults.standard.string(forKey: Self.autoStartKey) != nil {
                    // Follow the last accepted launch; readiness is checked separately.
                    UserDefaults.standard.set(model.id, forKey: Self.autoStartKey)
                }
                self.busy = false; self.render(); self.refresh()
            }
        }
    }
}
