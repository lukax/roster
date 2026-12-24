import AppKit
import SwiftUI
import Vision
import WebKit
import AppIntents

@MainActor private var inspecting = false
@MainActor let panelTestPasteboard = NSPasteboard.withUniqueName()
@MainActor private var openedForTest = false

@MainActor enum PanelPrivacy {
    static var access: Set<ComputerPermission> = []
    static var panes: [ComputerPermission] = []
    static func granted(_ item: ComputerPermission) -> Bool { access.contains(item) }
    static func open(_ item: ComputerPermission, request: Bool) -> Bool {
        panes.append(item)
        return true
    }
}

// SwiftUI's hosting view doesn't expose its controls to an in-process AX walk.
// Use the rendered captions and post real clicks to the popover instead.
@MainActor private struct PanelControls {
    let view: NSView

    private func lines() -> [VNRecognizedText] {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return [] }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let image = bitmap.cgImage else { return [] }
        let request = VNRecognizeTextRequest()
        request.minimumTextHeight = 0.01
        do { try VNImageRequestHandler(cgImage: image).perform([request]) }
        catch { print("Panel text recognition failed: \(error)"); exit(1) }
        return (request.results ?? []).compactMap { $0.topCandidates(1).first }
    }

    func expect(_ description: String, scrolling: Bool = false, _ matches: ([String]) -> Bool) async {
        var text: [String] = []
        for attempt in 0..<15 {
            text = lines().map(\.string)
            if matches(text) { return }
            if scrolling && attempt > 0 { scrollForward() }
            try? await Task.sleep(for: .milliseconds(100))
        }
        print("Missing \(description). Panel contents: \(text)"); exit(1)
    }

    func waitForToolRows() async {
        // The inference editor above Tools & Access changes height when its profile arrives.
        await expect("loaded inference editor") { rows in
            let text = rows.joined()
            return text.contains("Inference") && !text.contains("Checking settings")
        }
        await expect("tool switches", scrolling: true) { rows in
            let text = rows.joined()
            return text.contains("Tools & Access") && text.contains("Fetch public URLs")
        }
    }

    func requireRow(_ title: String, value: String, hasSubtitle: Bool = false) {
        let hits = lines()
        func boxes(_ text: String) -> [CGRect] {
            hits.compactMap { line in
                guard let range = line.string.range(of: text, options: .caseInsensitive) else { return nil }
                return try? line.boundingBox(for: range)?.boundingBox
            }
        }
        let values = boxes(value)
        // Vision's Y axis points up. An accessory centers on both lines of a subtitled row.
        let subtitleHeight: CGFloat = hasSubtitle ? 14 / view.bounds.height : 0
        guard boxes(title).contains(where: { label in
            values.contains { $0.midX > label.midX && ((label.minY - subtitleHeight)...label.maxY).contains($0.midY) }
        }) else {
            print("Missing \(title): \(value) on the same row. Panel contents: \(hits.map(\.string))"); exit(1)
        }
    }

    private func click(at point: NSPoint, right: Bool = false) {
        guard let window = view.window else { print("Panel has no window"); exit(1) }
        let location = view.convert(point, to: nil)
        for type in (right ? [NSEvent.EventType.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]) {
            let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            NSApp.postEvent(event, atStart: false)
        }
    }

    func pillRegion(_ tooltip: String) -> NSView? {
        func findIcon(_ parent: NSView) -> NSView? {
            if parent.toolTip?.hasPrefix(tooltip) == true { return parent }
            for child in parent.subviews {
                if let icon = findIcon(child) { return icon }
            }
            return nil
        }
        view.layoutSubtreeIfNeeded()
        return findIcon(view)
    }

    func pressPill(_ tooltip: String) async {
        guard let icon = pillRegion(tooltip) else { print("Missing pill tooltip: \(tooltip)"); exit(1) }
        let frame = view.convert(icon.bounds, from: icon)
        click(at: NSPoint(x: frame.midX, y: frame.midY))
        try? await Task.sleep(for: .milliseconds(150))
    }

    func press(_ title: String, excluding excluded: String? = nil, right: Bool = false, actionLabel: Bool = false, trailingSwitch: Bool = false) async {
        let pattern = actionLabel ? "\\b" + NSRegularExpression.escapedPattern(for: title) + "\\b" : title
        var text: [String] = []
        for attempt in 0..<15 {
            let hits = lines()
            for line in hits {
                if let excluded, line.string.localizedCaseInsensitiveContains(excluded) { continue }
                guard let range = line.string.range(of: pattern, options: actionLabel ? .regularExpression : .caseInsensitive),
                      let box = try? line.boundingBox(for: range)?.boundingBox else { continue }
                let x = trailingSwitch ? view.bounds.width - 48 : view.bounds.width * box.midX
                click(at: NSPoint(x: x,
                    y: view.bounds.height * (view.isFlipped ? 1 - box.midY : box.midY)), right: right)
                try? await Task.sleep(for: .milliseconds(150))
                return
            }
            text = hits.map(\.string)
            if attempt > 0 { scrollForward() }
            try? await Task.sleep(for: .milliseconds(100))
        }
        print("Could not click \(title). Panel contents: \(text)"); exit(1)
    }

    @MainActor private final class MenuSelection: NSObject {
        var action = "Model Controls…"
        var requiredItem: String?
        var unavailable: [String] = []
        @objc func began(_ notification: Notification) {
            guard let menu = notification.object as? NSMenu else { return }
            perform(#selector(selectSettings(_:)), with: menu, afterDelay: 0,
                    inModes: [.eventTracking, .modalPanel, .default])
        }

        @objc private func selectSettings(_ menu: NSMenu) {
            if let requiredItem, !menu.items.contains(where: { $0.title == requiredItem && $0.isEnabled }) {
                print("Missing \(requiredItem) in row menu: \(menu.items.map(\.title))"); exit(1)
            }
            if let unexpected = menu.items.first(where: { $0.isEnabled && unavailable.contains($0.title) }) {
                print("Over-budget option enabled: \(unexpected.title)"); exit(1)
            }
            guard let index = menu.items.firstIndex(where: { $0.title == action && $0.isEnabled }) else {
                print("Missing enabled \(action) in menu: \(menu.items.map(\.title))"); exit(1)
            }
            menu.cancelTrackingWithoutAnimation()
            menu.performActionForItem(at: index)
        }
    }

    func selectPopup(_ title: String, excluding: String? = nil, item: String, unavailable: [String] = [], right: Bool = false) async {
        let center = NotificationCenter.default
        let observer = MenuSelection()
        observer.action = item
        observer.unavailable = unavailable
        center.addObserver(observer, selector: #selector(MenuSelection.began(_:)),
                           name: NSMenu.didBeginTrackingNotification, object: nil)
        defer { center.removeObserver(observer) }
        await press(title, excluding: excluding, right: right)
        try? await Task.sleep(for: .milliseconds(200))
    }

    // The cog is an icon without a caption to find. It sits immediately before
    // Expand: 14pt trailing inset, 26pt Expand button, 8pt gap and half its 26pt target.
    func openModelControls() async {
        click(at: NSPoint(x: view.bounds.maxX - 95,
                          y: view.isFlipped ? view.bounds.minY + 20 : view.bounds.maxY - 20))
        await expect("model controls opened") { $0.joined().contains("Inference") }
    }

    func openAppSettings() async {
        click(at: NSPoint(x: view.bounds.maxX - 61,
                          y: view.isFlipped ? view.bounds.minY + 20 : view.bounds.maxY - 20))
        await expect("app-wide settings opened") { $0.contains { $0.contains("App Settings") } }
    }

    func openChatModelSettings(libraryRow: String? = nil, requiredItem: String? = nil) async {
        // Select the actual item from the menu AppKit starts tracking. Schedule
        // selection in its tracking loop; it may not return to the normal loop
        // until the menu is dismissed.
        let center = NotificationCenter.default
        let observer = MenuSelection()
        observer.requiredItem = requiredItem
        center.addObserver(observer, selector: #selector(MenuSelection.began(_:)),
                           name: NSMenu.didBeginTrackingNotification, object: nil)
        defer { center.removeObserver(observer) }
        // The chat menu opens from the status chip in the header, wherever the model name leaves it.
        if let libraryRow {
            guard let line = lines().first(where: { $0.string.contains(libraryRow) }),
                  let range = line.string.range(of: libraryRow),
                  let box = try? line.boundingBox(for: range)?.boundingBox else {
                print("Missing library row: \(libraryRow)"); exit(1)
            }
            click(at: NSPoint(x: view.bounds.width * box.midX,
                              y: view.bounds.height * (view.isFlipped ? 1 - box.midY : box.midY)), right: true)
        } else {
            let header = 1 - 44 / view.bounds.height
            guard let chip = lines().lazy.compactMap({ line -> CGRect? in
                for status in ["Ready", "Sleeping", "Starting", "Checking"] {
                    if let range = line.string.range(of: status), let box = try? line.boundingBox(for: range)?.boundingBox,
                       box.midY > header { return box }
                }
                return nil
            }).first else { print("Missing chat status menu in the header"); exit(1) }
            click(at: NSPoint(x: view.bounds.width * chip.midX,
                              y: view.bounds.height * (view.isFlipped ? 1 - chip.midY : chip.midY)))
        }
        await expect("model settings opened from the chat menu") { $0.joined().contains("Inference") }
    }

    func openComponentChecks() async {
        let inventory = ToolInventory.shared
        var started = false
        let observation = inventory.$checking.sink { if $0 { started = true } }
        defer { observation.cancel() }
        await press("Component checks")
        await expect("automatic component refresh", scrolling: true) { rows in
            started && inventory.hasChecked && rows.joined().contains("App signature")
        }
    }

    private func scrollForward() {
        guard let doc = scrollView(in: view)?.documentView else { return }
        let viewport = doc.visibleRect, step = doc.visibleRect.height * 0.65
        let next = doc.isFlipped ? viewport.maxY + step : viewport.minY - step
        let lower = doc.bounds.minY, upper = doc.bounds.maxY - 1
        let reachedEnd = doc.isFlipped ? viewport.maxY >= upper : viewport.minY <= lower + 1
        let y = reachedEnd ? (doc.isFlipped ? lower : upper) : min(upper, max(lower, next))
        doc.scrollToVisible(NSRect(x: doc.bounds.midX, y: y, width: 1, height: 1))
    }

    private func scrollView(in parent: NSView) -> NSScrollView? {
        if let scroll = parent as? NSScrollView { return scroll }
        for child in parent.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }

    func scrollToFirstRow() {
        guard let document = scrollView(in: view)?.documentView else { return }
        let bounds = document.bounds
        document.scrollToVisible(NSRect(x: bounds.midX, y: document.isFlipped ? bounds.minY : bounds.maxY - 1, width: 1, height: 1))
    }

    func scrollToLastRow() {
        if let document = scrollView(in: view)?.documentView {
            let bounds = document.bounds
            document.scrollToVisible(NSRect(x: bounds.midX, y: document.isFlipped ? bounds.maxY - 1 : bounds.minY, width: 1, height: 1))
        }
    }

    func memory(expanded: Bool) async {
        await expect(expanded ? "inline budget editor" : "collapsed memory row") { rows in
            rows.contains { $0.contains("GPU memory budget") } &&
                rows.contains { $0.contains("Administrator approval") || $0.contains("Current limit unavailable") } == expanded
        }
    }
}

@MainActor func checkStatusItem(_ button: NSStatusBarButton, panel: NSPopover) {
    guard !inspecting, button.window != nil, button.toolTip != "Checking model readiness" else { return }
    inspecting = true
    Task { @MainActor in
        guard NSApp.activationPolicy() == .accessory else { print("Local Models is visible in the Dock and app switcher"); exit(1) }
        if panel.isShown {
            panel.performClose(nil)
            try? await Task.sleep(for: .milliseconds(300))
        }
        let size = button.bounds.size
        guard size.width > 0, size.width <= NSStatusBar.system.thickness + 1,
              let icon = button.image, icon.size.width <= size.width,
              button.title.isEmpty, let status = button.toolTip, !status.isEmpty else {
            print("Unexpected menu-bar layout: \(size), title: \(button.title), status: \(button.toolTip ?? "none")"); exit(1)
        }
        if let output = ProcessInfo.processInfo.environment["PANEL_TEST_OUTPUT"],
           let bitmap = button.bitmapImageRepForCachingDisplay(in: button.bounds) {
            button.cacheDisplay(in: button.bounds, to: bitmap)
            do { try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: output + ".status.png")) }
            catch { print("Could not capture menu-bar button: \(error)"); exit(1) }
        }
        button.performClick(nil)
        try? await Task.sleep(for: .milliseconds(300))
        guard panel.isShown, panel.contentViewController?.view.window?.isVisible == true else {
            print("Compact menu-bar button did not open the panel"); exit(1)
        }
        print("Menu-bar button: \(size.width) × \(size.height) pt; icon: \(icon.size.width) pt; \(status). Click opened the panel.")
        exit(0)
    }
}

// A local request can queue behind another client before it starts generating.
// Keep UI assertions fast; give actual inference its own bounded wait.
@MainActor func waitForLiveTurn(_ chat: ChatSession, until ready: () -> Bool = { false }) async throws {
    let end = ContinuousClock.now.advanced(by: .seconds(180))
    while let status = chat.status, !ready() {
        guard ContinuousClock.now < end else {
            throw NSError(domain: "PanelCheck", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Live model timed out after 180s: \(status)"
            ])
        }
        try await Task.sleep(for: .milliseconds(50))
    }
}

// Default: inspect a ready model. Opt-in lifecycle mode starts only a stopped,
// admitted model, sends a native chat turn, then stops it through the library.
@MainActor func checkPanel(_ panel: NSPopover, _ label: String?, _ openPanel: () -> Void) {
    guard let host = panel.contentViewController as? NSHostingController<ModelPanel>, let label,
          let output = ProcessInfo.processInfo.environment["PANEL_TEST_OUTPUT"],
          let expectedID = ProcessInfo.processInfo.environment["PANEL_TEST_MODEL"],
          let expectedPort = Int(ProcessInfo.processInfo.environment["PANEL_TEST_PORT"] ?? "") else { return }
    let content = host.rootView, dashboard = content.dashboard
    if !inspecting { print("Panel check:", content.route, "shown:", panel.isShown, "visible:", host.view.window?.isVisible == true, label); fflush(stdout) }
    if !inspecting && !openedForTest && !panel.isShown {
        openedForTest = true
        openPanel(); return
    }
    if ProcessInfo.processInfo.environment["PANEL_TEST_WORKSPACE_ACCESS"] == "1" {
        guard !inspecting, panel.isShown, host.view.window?.isVisible == true,
              let index = dashboard.models.firstIndex(where: { $0.id == expectedID && $0.endpointVerified }) else { return }
        inspecting = true
        Task { @MainActor in
            let ui = PanelControls(view: host.view)
            // Prior folder-management tests may have explicitly revoked the test model.
            WorkspaceFolder.accessEnabled = true
            UserDefaults.standard.removeObject(forKey: "WorkspaceFolderGrant.\(expectedID)")
            let initialFetch = ModelToolAccess.fetchEnabled(expectedID)
            let initialRead = ModelToolAccess.readEnabled(expectedID)
            if !host.rootView.expanded { host.rootView.toggleSize() }
            dashboard.act(.workspace(index))
            guard let session = host.rootView.workspace, !session.allowsFileCreation,
                  session.folder?.path == WorkspaceFolder.sharedURL.path else {
                print("Workspace did not start read-only in the shared folder"); exit(1)
            }
            session.draft = "Keep this draft"
            dashboard.act(.modelSettings(expectedID))
            await ui.waitForToolRows()
            await ui.press("Fetch public URLs")
            guard ModelToolAccess.fetchEnabled(expectedID) != initialFetch else { print("Fetch switch did not change access"); exit(1) }
            await ui.press("Fetch public URLs")
            await ui.press("Workspace folder")
            if !initialRead { await ui.press("Read Workspace files") }
            await ui.press("Request a new file")
            guard session.allowsFileCreation else { print("Workspace opt-in failed"); exit(1) }
            await ui.press("Read Workspace files")
            guard !ModelToolAccess.readEnabled(expectedID), !session.allowsFileCreation, session.folder != nil else {
                print("Disabling reads must cancel proposals but preserve the grant"); exit(1)
            }
            await ui.press("Read Workspace files")
            guard ModelToolAccess.readEnabled(expectedID), !session.allowsFileCreation,
                  ModelToolAccess.fetchEnabled(expectedID) == initialFetch, session.draft == "Keep this draft" else {
                print("Re-enabling reads restored file requests or lost an independent preference"); exit(1)
            }
            host.rootView.back()
            await ui.selectPopup("Access", item: "Request a new file")
            guard session.allowsFileCreation else { print("Workspace menu did not share tool permissions"); exit(1) }
            host.rootView.back()
            guard !session.allowsFileCreation else { print("Workspace retained file requests on exit"); exit(1) }
            dashboard.act(.modelSettings(expectedID))
            await ui.waitForToolRows()
            await ui.press("Workspace folder")
            await ui.press("Request a new file")
            guard host.rootView.notice?.button == "Open Workspace", !session.allowsFileCreation else {
                print("Model Controls bypassed Workspace opt-in"); exit(1)
            }
            host.rootView.confirm()
            guard host.rootView.route == .workspace, host.rootView.workspace === session, session.allowsFileCreation else {
                print("Confirmed request did not open the matching Workspace"); exit(1)
            }
            if !initialRead { dashboard.act(.setTool(expectedID, .read, false)) }
            dashboard.act(.settings)
            await ui.press("Workspace folder access")
            guard !WorkspaceFolder.accessEnabled, session.invalidated, host.rootView.workspace == nil else {
                print("Disabling Workspace access left a session open"); exit(1)
            }
            dashboard.act(.workspace(index))
            guard host.rootView.workspace == nil else { print("Disabled Workspace reopened"); exit(1) }
            if host.rootView.notice != nil { host.rootView.back() }
            dashboard.act(.settings)
            await ui.press("Workspace folder access")
            dashboard.act(.workspace(index))
            guard WorkspaceFolder.accessEnabled, host.rootView.workspace?.allowsFileCreation == false,
                  host.rootView.workspace?.folder?.path == WorkspaceFolder.sharedURL.path else {
                print("Re-enabled Workspace did not recover its shared folder"); exit(1)
            }
            print("Verified tool switches, Workspace opt-in, revocation, draft preservation and global access."); exit(0)
        }
        return
    }
    if ProcessInfo.processInfo.environment["PANEL_TEST_RUNTIME_UPDATES"] == "1" {
        guard !inspecting, panel.isShown, host.view.window?.isVisible == true else { return }
        inspecting = true
        dashboard.act(.settings)
        Task { @MainActor in
            if !host.rootView.expanded { host.rootView.toggleSize() }
            let ui = PanelControls(view: host.view), updates = RuntimeUpdates.shared
            guard let installed = updates.installed else { print("Missing bundled build marker"); exit(1) }
            await ui.expect("shared Auto updates switch", scrolling: true) { $0.joined().contains("Auto updates") }
            let initial = updates.automatic
            await ui.press("Auto updates")
            guard updates.automatic != initial && AppUpdates.shared.automatic != initial else {
                print("Auto updates did not change both feeds"); exit(1)
            }
            await ui.press("Auto updates")
            guard updates.automatic == initial && AppUpdates.shared.automatic == initial else {
                print("Auto updates did not restore both feeds"); exit(1)
            }
            await ui.press("Roster app")
            await ui.expect("installed app version", scrolling: true) { $0.joined().contains("Installed version") }
            let app = AppUpdates.shared
            if let pending = app.currentCheck { await pending.value }
            let before = app.result.verified
            await ui.press("Check Now")
            if let pending = app.currentCheck { await pending.value }
            guard app.result.verified != before, app.result.failure == nil, let version = app.result.latest else {
                print("App release check failed: \(app.status)"); exit(1)
            }
            await ui.expect("official app release", scrolling: true) { rows in
                rows.joined().contains("Latest release") && rows.joined().contains(version.description)
            }
            print("Roster GitHub Releases: \(version)")
            await ui.press("Roster app")
            await ui.press("llama.cpp server")
            if let pending = updates.currentCheck { await pending.value }
            let previous = updates.result.verified
            await ui.press("Check Now")
            if let pending = updates.currentCheck { await pending.value }
            guard updates.result.verified != previous, updates.result.failure == nil, let latest = updates.result.latest else {
                print("Check Now did not verify a fresh upstream tag: \(updates.status)"); exit(1)
            }
            await ui.expect("installed and upstream builds", scrolling: true) { rows in
                let text = rows.joined(separator: " ")
                return ["Installed build", "Latest stable build", "b\(installed)", "b\(latest)"].allSatisfy { text.contains($0) }
            }
            ui.requireRow("Installed build", value: "b\(installed)")
            ui.requireRow("Latest stable build", value: "b\(latest)")
            guard let bitmap = host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds) else { exit(1) }
            host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { exit(1) }
            do { try png.write(to: URL(fileURLWithPath: output + ".runtime.png")) }
            catch { print("Runtime settings capture failed: \(error)"); exit(1) }
            print("Check Now verified installed b\(installed) against latest stable b\(latest).")
            exit(0)
        }
        return
    }
    // Opt-in live catalog check. Reads the repository listing but never presses Install.
    if let repo = ProcessInfo.processInfo.environment["PANEL_TEST_QUANT_REPO"] {
        guard !inspecting, panel.isShown, host.view.window?.isVisible == true else { return }
        inspecting = true
        Task { @MainActor in
            let size = panel.contentSize
            let ui = PanelControls(view: host.view)
            dashboard.act(.addModel)
            let catalog = content.catalog
            await ui.press("Filters")
            await ui.press("Coding")
            guard catalog.workload == .coding else { print("Could not choose a 64K workload"); exit(1) }
            if ProcessInfo.processInfo.environment["PANEL_TEST_INSTALLED_FIT"] == "1" {
                await ui.expect("installed model fits coding workload", scrolling: true) { rows in
                    let text = rows.joined(separator: " ")
                    return text.contains("Installed") && text.contains("64K") &&
                        ["Start and chat", "Open chat", "Review switch", "Model Controls"].contains { text.contains($0) }
                }
            }
            catalog.select(repo)
            for _ in 0..<200 where catalog.loading { try? await Task.sleep(for: .milliseconds(100)) }
            guard catalog.revision != nil, catalog.chosen.isEmpty else {
                print("Expected an unselected catalog listing: \(catalog.fileError ?? repo)"); exit(1)
            }
            if let alternative = ProcessInfo.processInfo.environment["PANEL_TEST_QUANT_ALTERNATIVE"] {
                catalog.filter = alternative
                await ui.expect("lighter alternative", scrolling: true) { rows in
                    rows.contains { $0.contains("More memory headroom") }
                }
                catalog.filter = ""
            }
            await ui.expect("catalog recommendation and fit estimate", scrolling: true) { rows in
                rows.contains { $0.contains("Largest in base budget") } && rows.contains { $0.contains("64K fit unverified") }
            }
            await ui.press("Largest in base budget")
            guard catalog.chosen.count == 1 else { print("Could not select the recommended family"); exit(1) }
            await ui.press("Review Install")
            await ui.expect("selected model's budget headroom", scrolling: true) { rows in
                rows.joined(separator: " ").contains("left in budget")
            }
            guard panel.isShown, panel.contentSize == size else { print("Catalog navigation resized the panel"); exit(1) }
            print("Verified catalog recommendation, review headroom and unchanged panel size: \(catalog.chosen)")
            exit(0)
        }
        return
    }
    if let expectedLine = ProcessInfo.processInfo.environment["PANEL_TEST_FAILURE_LOG"] {
        guard !inspecting, panel.isShown, host.view.window?.isVisible == true,
              let index = dashboard.models.firstIndex(where: { $0.id == expectedID && $0.failed }) else { return }
        inspecting = true
        if host.rootView.notice == nil { dashboard.act(.explain(index)) }
        Task { @MainActor in
            let ui = PanelControls(view: host.view)
            await ui.expect("server diagnostic directly in the failure panel") { rows in
                rows.joined(separator: " ").localizedCaseInsensitiveContains(expectedLine)
            }
            await ui.press("Copy report")
            guard let report = panelTestPasteboard.string(forType: .string),
                  report.contains("Controller status:"), !report.localizedCaseInsensitiveContains(expectedLine) else {
                print("Failure report lost the status or included raw log text"); exit(1)
            }
            print("Verified inline failure log and log-free copied report."); exit(0)
        }
        return
    }
    if ProcessInfo.processInfo.environment["PANEL_TEST_MEMORY_WARNING"] == "1" {
        guard !inspecting, panel.isShown, host.view.window?.isVisible == true,
              let model = dashboard.models.first(where: { $0.id == expectedID && $0.decision == "start-anyway" }) else { return }
        inspecting = true
        Task { @MainActor in
            if host.rootView.route != .dashboard { host.rootView.back() }
            let ui = PanelControls(view: host.view)
            await ui.press(model.name)
            await ui.expect("one-time memory warning") { rows in
                ["slow down", "Cancel", "Start Anyway"].allSatisfy { rows.joined(separator: " ").contains($0) }
            }
            await ui.press("Cancel")
            guard host.rootView.notice == nil, !host.rootView.dashboard.busy else { print("Cancel did not dismiss the warning"); exit(1) }
            print("Verified low-memory warning, Start Anyway and Cancel in the library."); exit(0)
        }
        return
    }
    if ProcessInfo.processInfo.environment["PANEL_TEST_MEMORY_STATUS"] == "1" {
        guard !inspecting, panel.isShown, host.view.window?.isVisible == true else { return }
        inspecting = true
        Task { @MainActor in
            let ui = PanelControls(view: host.view)
            if host.rootView.route != .dashboard { host.rootView.back() }
            await ui.expect("unified memory status") { $0.joined().contains("MEM") }
            print("Verified MEM status in the library"); exit(0)
        }
        return
    }
    if ProcessInfo.processInfo.environment["PANEL_TEST_ROW_POWER"] == "1" {
        guard !inspecting, panel.isShown,
              let running = dashboard.models.first(where: { $0.id == expectedID && $0.endpointVerified }),
              let stopped = dashboard.models.first(where: \.canRequestStart) else { return }
        inspecting = true
        Task { @MainActor in
            let ui = PanelControls(view: host.view)
            for (model, action) in [(running, "Stop model…"), (stopped, "Start model…")] {
                if host.rootView.route != .dashboard { host.rootView.back() }
                let label = String(model.name.prefix(7))
                await ui.expect("library row") { $0.contains { $0.contains(label) } }
                await ui.openChatModelSettings(libraryRow: label, requiredItem: action)
            }
            print("Verified Start and Stop in library row menus"); exit(0)
        }
        return
    }
    if ProcessInfo.processInfo.environment["PANEL_TEST_MODEL_FILES"] == "1" {
        guard !inspecting, panel.isShown, dashboard.models.contains(where: { $0.id == expectedID && $0.endpointVerified }) else { return }
        inspecting = true
        dashboard.act(.modelSettings(expectedID))
        Task { @MainActor in
            let ui = PanelControls(view: host.view)
            await ui.expect("inline server URL", scrolling: true) { $0.joined().lowercased().contains(":\(expectedPort)/v1") }
            await ui.expect("inline Auto port switch", scrolling: true) { $0.joined().localizedCaseInsensitiveContains("Auto port") }
            await ui.press("GGUF file")
            await ui.expect("GGUF source details", scrolling: true) { $0.joined().contains("Copy source URL") }
            print("Verified model file and server disclosures"); exit(0)
        }
        return
    }
    if ProcessInfo.processInfo.environment["PANEL_TEST_IDLE_CHAT"] == "1" {
        guard !inspecting, panel.isShown, let model = dashboard.models.first(where: { $0.id == expectedID }),
              model.state == "sleeping", model.port == expectedPort else { return }
        inspecting = true
        dashboard.act(.selectChat(expectedID))
        Task { @MainActor in
            let ui = PanelControls(view: host.view)
            await ui.expect("sleeping chat status") { $0.joined(separator: " ").localizedCaseInsensitiveContains("sleep") }
            guard let chat = host.rootView.localChat else { print("No sleeping chat session"); exit(1) }
            chat.draft = "Say hello in one short sentence."
            chat.send()
            for _ in 0..<200 where chat.status != nil { try? await Task.sleep(for: .milliseconds(100)) }
            guard let reply = chat.entries.last, reply.kind == .assistant, !reply.text.isEmpty else {
                print("No reply after sending to sleeping model: \(chat.entries.last?.text ?? "no transcript")"); exit(1)
            }
            dashboard.act(.settings)
            await ui.expect("idle model preference") { $0.joined(separator: " ").contains("Sleep idle models") }
            while host.rootView.route != .dashboard { host.rootView.back() }
            await ui.expect("model library row") { $0.contains { $0.contains(model.name) } }
            await ui.openChatModelSettings(libraryRow: model.name)
            print("Sleeping chat accepted a message and replied; idle preference is visible."); exit(0)
        }
        return
    }
    if ProcessInfo.processInfo.environment["PANEL_TEST_TOOLS"] == "live-damage" {
        guard !inspecting, panel.isShown, ToolInventory.shared.healthy else { return }
        inspecting = true
        Task { @MainActor in
            let bundle = Bundle.main.bundleURL
            guard bundle.lastPathComponent == "Panel Check.app", Bundle.main.bundleIdentifier == "local.models.panel-check" else {
                print("Refusing to change a non-test installation"); exit(1)
            }
            let server = bundle.appendingPathComponent("Contents/Helpers/llama-server")
            let saved = bundle.deletingLastPathComponent().appendingPathComponent("held-server")
            do {
                try FileManager.default.moveItem(at: server, to: saved)
                let inventory = ToolInventory.shared
                for _ in 0..<150 {
                    if inventory.hasChecked && !inventory.healthy && host.rootView.route == .settings { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                let detected = inventory.hasChecked && !inventory.healthy && host.rootView.route == .settings
                try FileManager.default.moveItem(at: saved, to: server)
                guard detected else { print("Missing live server did not open diagnostics"); exit(1) }
                for _ in 0..<150 where !inventory.healthy { try await Task.sleep(for: .milliseconds(100)) }
                guard inventory.healthy else { print("Restored server was not reverified"); exit(1) }
                print("Verified live missing-server warning, navigation to diagnostics and recovery without restarting."); exit(0)
            } catch { print(error); exit(1) }
        }
        return
    }
    if ProcessInfo.processInfo.environment["PANEL_TEST_OPENCODE"] == "1" {
        guard !inspecting, panel.isShown, host.view.window?.isVisible == true,
              LocalModelRouter.shared.openCodeProvider() != nil,
              let index = dashboard.models.firstIndex(where: { $0.id == expectedID && $0.endpointVerified }) else { return }
        inspecting = true
        Task { @MainActor in
            do {
                let target = try OpenCodeSetup.destination()
                guard target.path == ProcessInfo.processInfo.environment["OPENCODE_CONFIG"],
                      target.deletingLastPathComponent().lastPathComponent == "opencode-test-config",
                      Bundle.main.bundleIdentifier == "local.models.panel-check" else { exit(1) }
                let before = try Data(contentsOf: target)
                dashboard.act(.chat(index))
                let ui = PanelControls(view: host.view)
                try await Task.sleep(for: .milliseconds(300))
                await ui.openAppSettings()
                let router = LocalModelRouter.shared, port = router.port
                await ui.expect("running router settings", scrolling: true) { rows in
                    let text = rows.joined()
                    return text.contains("Running") && text.contains("Endpoint") && text.contains("Tool-call JSON repair")
                }
                await ui.press(String(port), excluding: "127.0.0.1")
                guard let field = host.view.window?.firstResponder as? NSTextView, field.isEditable else {
                    print("Router port did not focus"); exit(1)
                }
                field.insertText("65536", replacementRange: NSRange(location: 0, length: field.string.utf16.count))
                await ui.press("Apply")
                await ui.expect("invalid router port", scrolling: true) { $0.joined().contains("1024 to 65535") }
                await ui.press("Cancel")
                guard router.running && router.port == port else { print("Invalid port changed the active router"); exit(1) }
                await ui.press("Back")
                guard case .chat = host.rootView.route else { print("App Settings did not return to chat"); exit(1) }
                dashboard.act(.modelSettings(expectedID))
                await ui.openAppSettings()
                await ui.press("Model connections")
                await ui.press("Connect OpenCode")
                await ui.press("Cancel")
                guard try Data(contentsOf: target) == before else { print("Cancel wrote the config"); exit(1) }
                await ui.press("Connect OpenCode")
                await ui.press("Apply changes")
                await ui.expect("connected OpenCode provider", scrolling: true) { $0.joined().contains("Review changes") }
                let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: target)) as? [String: Any]
                let roster = (saved?["provider"] as? [String: Any])?["roster"] as? [String: Any]
                guard saved?["autoupdate"] as? Bool == false,
                      (roster?["models"] as? [String: Any])?[expectedID] != nil else {
                    print("Expected a merged router config"); exit(1)
                }
                await ui.press("Review changes")
                await ui.expect("matching provider", scrolling: true) { $0.joined().contains("No changes needed") }
                print("Verified OpenCode preview, cancel, approved merge and connected settings row."); exit(0)
            } catch { print("OpenCode panel check: \(error)"); exit(1) }
        }
        return
    }
    if let mode = ProcessInfo.processInfo.environment["PANEL_TEST_TOOLS"], ["1", "missing"].contains(mode) {
        guard !inspecting, panel.isShown, host.view.window?.isVisible == true, ToolInventory.shared.hasChecked else { return }
        inspecting = true
        if mode == "1" { dashboard.act(.settings) }
        Task { @MainActor in
            let ui = PanelControls(view: host.view)
            if mode == "missing" {
                guard !ToolInventory.shared.healthy, ToolInventory.shared.result(for: .admission).state == .failed,
                      host.rootView.route == .settings else {
                    print("Missing admission helper did not route to Settings: \(host.rootView.route), \(ToolInventory.shared.report)"); exit(1)
                }
                await ui.expect("missing helper diagnosis", scrolling: true) { $0.joined(separator: " ").contains("model-admission is missing") }
            } else {
                await ui.press("Model connections")
                guard let worker = dashboard.models.first(where: { $0.id == expectedID }) else { exit(1) }
                await ui.expect("verified loopback connection", scrolling: true) {
                    let text = $0.joined(separator: " ")
                    return text.contains("127.0.0.1:\(expectedPort)/v1") && (!worker.offersWorkerWebUI || text.contains("Open Web UI"))
                }
                await ui.press("Set up omp plugin")
                await ui.expect("plugin setup requires an installed copy", scrolling: true) { $0.joined().contains("Open Roster from") }
                await ui.press("Model connections")
            }
            await ui.openComponentChecks()
            if mode == "missing" {
                await ui.expect("reinstall instructions after refresh", scrolling: true) {
                    $0.joined().contains("Copy reinstall instructions")
                }
            }
            print("Verified Local services component status (\(mode))"); exit(0)
        }
        return
    }
    if let fixture = ProcessInfo.processInfo.environment["PANEL_TEST_LOCAL_IMPORT"] {
        guard !inspecting, panel.isShown, host.view.window?.isVisible == true else { return }
        inspecting = true
        Task { @MainActor in
            do {
                @MainActor func visible(_ title: String) throws {
                    let v = host.view
                    let bitmap = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
                    v.cacheDisplay(in: v.bounds, to: bitmap)
                    let request = VNRecognizeTextRequest()
                    try VNImageRequestHandler(cgImage: bitmap.cgImage!).perform([request])
                    let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
                    guard text.localizedCaseInsensitiveContains(title) else { print("Missing \(title): \(text)"); exit(1) }
                }
                let url = URL(fileURLWithPath: fixture)
                try visible("Add model")
                dashboard.act(.addModel)
                let catalog = content.catalog
                catalog.showingLocalImport = true
                catalog.choose(in: url.deletingLastPathComponent())
                while catalog.localBusy { try await Task.sleep(for: .milliseconds(50)) }
                guard catalog.children.contains(url) else { print("Chooser missed fixture"); exit(1) }
                if ProcessInfo.processInfo.environment["PANEL_TEST_FOLDER_SCAN"] == "1" {
                    let folder = url.deletingLastPathComponent()
                    try await Task.sleep(for: .milliseconds(200))
                    try visible("Add model folder")
                    catalog.addModelFolder(folder)
                    while catalog.scanningFolders { try await Task.sleep(for: .milliseconds(50)) }
                    guard catalog.folderIssue == nil, catalog.modelFolders.map(\.path).contains(folder.path) else {
                        print("Failed to scan model folder: \(catalog.folderIssue ?? "not saved")"); exit(1)
                    }
                } else {
                catalog.localPath = url.deletingLastPathComponent().path; catalog.scanLocal()
                while catalog.localBusy { try await Task.sleep(for: .milliseconds(50)) }
                guard catalog.localEntries == [url] else { print(catalog.localMessage ?? "Detection failed"); exit(1) }
                try await Task.sleep(for: .milliseconds(250))
                try visible(url.lastPathComponent)
                catalog.addLocal(url)
                while catalog.localBusy { try await Task.sleep(for: .milliseconds(50)) }
                }
                host.rootView.back(); host.rootView.back()
                let name = url.deletingPathExtension().lastPathComponent
                for _ in 0..<150 where !host.rootView.dashboard.models.contains(where: { $0.name == name && !$0.needsSetup }) {
                    try await Task.sleep(for: .milliseconds(100))
                }
                try visible(name)
                if ProcessInfo.processInfo.environment["PANEL_TEST_FOLDER_SCAN"] == "1" {
                    catalog.addModelFolder(url.deletingLastPathComponent().appendingPathComponent("not-present"))
                    while catalog.scanningFolders { try await Task.sleep(for: .milliseconds(50)) }
                    guard catalog.folderIssue != nil else { print("Missing folder accepted"); exit(1) }
                    try await Task.sleep(for: .milliseconds(250))
                    try visible("Could not add model folder")
                    host.rootView.openActivity()
                    try await Task.sleep(for: .milliseconds(250))
                    try visible("Model activity")
                    try visible("Could not add model folder")
                }
                print("Verified local model in library: \(name)"); exit(0)
            } catch { print(error); exit(1) }
        }
        return
    }
    if let endpoint = ProcessInfo.processInfo.environment["PANEL_TEST_EXTERNAL"] {
        guard panel.isShown, host.view.window?.isVisible == true else { return }
        if content.route != .settings { dashboard.act(.settings); return }
        guard content.guide.externalServers.contains(endpoint) else { return }
        print("Settings detected external llama.cpp listener: \(content.guide.externalServers)")
        exit(0)
    }
    if ProcessInfo.processInfo.environment["PANEL_TEST_BROWSE"] == "1" {
        guard !inspecting, panel.isShown, host.view.window?.isVisible == true, !dashboard.models.isEmpty else { return }
        inspecting = true
        Task { @MainActor in
            let ui = PanelControls(view: host.view)
            guard let model = dashboard.models.first(where: { $0.id == expectedID && $0.running && $0.port == expectedPort }) else {
                print("Browse needs ready model \(expectedID) on port \(expectedPort). Inspected: \(dashboard.models.map { "\($0.id): \($0.port) \($0.state)" })"); exit(1)
            }
            if host.rootView.route != .dashboard { await ui.press("Back") }
            await ui.expect("library without exposed Stop, Restart or Why? buttons") { rows in
                rows.contains { $0.contains("in library") } && !rows.contains { ["Stop", "Restart", "Why?"].contains($0) }
            }
            await ui.press(model.name)
            let chatRoute = PanelRoute.chat(id: expectedID, name: model.name, port: expectedPort)
            guard host.rootView.route == chatRoute, let chat = host.rootView.localChat, chat.modelID == expectedID else {
                print("Model row did not open its chat"); exit(1)
            }
            await ui.expect("chat without Activity footer") { rows in
                rows.contains { $0.contains("Back") } && !rows.contains { $0.contains("Activity") }
            }
            await ui.press("Write a message")
            guard let composer = host.view.window?.firstResponder as? NSTextView, composer.isEditable else {
                print("Chat composer did not receive keyboard focus"); exit(1)
            }
            let draft = "Keep this unsent draft"
            composer.insertText(draft, replacementRange: NSRange(location: 0, length: composer.string.utf16.count))
            await ui.expect("unsent draft before opening model settings") { $0.contains { $0.contains(draft) } }
            await ui.openChatModelSettings()
            guard host.rootView.route == .modelSettings(expectedID) else {
                print("Chat menu opened settings for the wrong model: \(host.rootView.route)"); exit(1)
            }
            await ui.press("Workspace folder")
            await ui.expect("compact Workspace switches", scrolling: true) { rows in
                let text = rows.joined(separator: " ")
                return text.contains("Read Workspace files") && text.contains("Request a new file") && !text.contains("Workspace only")
            }
            guard chat.folder == nil, !chat.allowsFileCreation else {
                print("General chat gained Workspace access"); exit(1)
            }
            await ui.press("Back")
            guard host.rootView.route == chatRoute, host.rootView.localChat === chat, chat.draft == draft else {
                print("Back from model settings lost the original chat or its draft"); exit(1)
            }
            await ui.expect("restored draft in the chat composer") { $0.contains { $0.contains(draft) } }
            await ui.press("Back")
            guard let libraryEditor = host.view.window?.firstResponder as? NSTextView, libraryEditor.isEditable else {
                print("Library search not focused"); exit(1)
            }
            libraryEditor.insertText("no-such-model-fixture", replacementRange: NSRange(location: 0, length: 0))
            await ui.expect("filtered library empty state") { rows in rows.contains { $0.contains("No matching models") } }
            libraryEditor.insertText("", replacementRange: NSRange(location: 0, length: libraryEditor.string.utf16.count))
            await ui.openAppSettings()
            await ui.memory(expanded: false)
            guard let editor = host.view.window?.firstResponder as? NSTextView, editor.isEditable else { print("Settings filter not focused"); exit(1) }
            editor.insertText(expectedID, replacementRange: NSRange(location: 0, length: 0))
            if let model = dashboard.models.first(where: { $0.id == expectedID }) {
                await ui.press(model.name)
                guard host.rootView.route == .modelSettings(model.id) else { print("Wrong model settings"); exit(1) }
                await ui.press("Port")
                await ui.press(model.portMode == "auto" ? "Custom" : "Automatic")
                await ui.press("Apply and restart")
                guard host.rootView.notice?.button == "Restart" else { print("Port change did not require restart confirmation"); exit(1) }
                await ui.press("Cancel")
                guard host.rootView.notice == nil, host.rootView.dashboard.models.contains(where: { $0.id == expectedID && $0.running && $0.port == expectedPort })
                else { print("Cancelled port change did not leave the serving model unchanged"); exit(1) }
                await ui.expect("inline server logs", scrolling: true) { rows in
                    rows.contains { $0.contains("Live log") } && rows.contains { $0.contains("Search") }
                }
                await ui.press("Workspace folder")
                await ui.expect("scoped folder controls", scrolling: true) { $0.joined(separator: " ").contains("Use default") }
                await ui.press("Back")
            }
            await ui.openComponentChecks()
            await ui.press("Repair assistant")
            await ui.expect("OpenRouter sign-in before diagnostic preview") { $0.contains { $0.contains("Sign in with OpenRouter") } }
            await ui.press("Preview diagnostic")
            await ui.expect("unsent diagnostic preview") { $0.contains { $0.contains("Exactly what will be sent") } }
            await ui.press("Back")
            await ui.press("Not connected")
            await ui.expect("repair connection options") { $0.contains { $0.contains("Sign in with OpenRouter") } }
            await ui.press("Back")
            await ui.press("GPU memory budget")
            await ui.memory(expanded: true)
            guard host.rootView.route == .settings else { print("Budget editor navigated away from Settings"); exit(1) }
            await ui.press("GPU memory budget")
            await ui.memory(expanded: false)
            await ui.expect("live CPU and available RAM in the Settings status bar") { rows in
                let text = rows.joined(separator: " ").folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                return text.range(of: #"CPU\s+\d{1,3}\s*%"#, options: .regularExpression) != nil
                    && text.range(of: #"RAM\s+avail\.?\s+\d+(?:[.,]\d+)?\s*GiB"#, options: [.regularExpression, .caseInsensitive]) != nil
                    && text.range(of: #"GPU\s+avail\.?\s+\d+(?:[.,]\d+)?\s*GiB"#, options: [.regularExpression, .caseInsensitive]) != nil
            }
            await ui.press("Activity")
            // A supported GPU must produce a real percentage, not a permanently
            // empty placeholder. Hosts known not to expose the counter opt out.
            let gpuUnavailable = ProcessInfo.processInfo.environment["PANEL_TEST_GPU_UNAVAILABLE"] == "1"
            let percent = try! NSRegularExpression(pattern: #"\b(?:100|[1-9]?\d)\s*%"#)
            await ui.expect("live Activity readings") { rows in
                // Captions and values occupy separate lines in the three-column readout.
                let text = rows.joined(separator: "\n").folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                return ["CPU", "GPU", "Available memory"].allSatisfy(text.contains)
                    && percent.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text)) >= (gpuUnavailable ? 1 : 2)
                    && text.range(of: #"\d+(?:[.,]\d+)?\s*GiB"#, options: [.regularExpression, .caseInsensitive]) != nil
            }
            await ui.press("Back")
            await ui.memory(expanded: false)
            guard host.rootView.route == .settings else { print("Activity did not return to Settings"); exit(1) }
            await ui.press("Back")
            ui.scrollToLastRow()
            await ui.press("Add model")
            await ui.expect("catalog recommendations") { rows in
                rows.contains { $0.contains("Recommended models") } &&
                    !rows.contains { $0.contains("Starter models") || $0.contains("Browse catalog") }
            }
            guard let editor = host.view.window?.firstResponder as? NSTextView, editor.isFieldEditor, editor.isEditable else {
                print("Add model search did not receive keyboard focus"); exit(1)
            }
            let foldersBefore = host.rootView.catalog.modelFolders
            await ui.press("Add from Mac")
            await ui.press("Scan folder")
            var picker: NSOpenPanel?
            for _ in 0..<30 {
                picker = NSApp.windows.compactMap { $0 as? NSOpenPanel }.first(where: \.isVisible)
                if picker != nil { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let picker, picker.canChooseDirectories, !picker.canChooseFiles else {
                print("Scan did not present the macOS folder access dialog"); exit(1)
            }
            picker.cancel(nil)
            await ui.expect("local import after cancelling folder access") { $0.contains { $0.contains("Scan folder") } }
            guard panel.isShown, host.rootView.catalog.modelFolders == foldersBefore,
                  host.rootView.catalog.showingLocalImport else { print("Cancelling scan changed the library or left local import"); exit(1) }
            print("Verified chat menu settings and draft restoration, Settings, Activity, catalog and cancellation of the native folder scan picker.")
            exit(0)
        }
        return
    }
    if let absent = ProcessInfo.processInfo.environment["PANEL_TEST_UNINSTALLED"] {
        guard panel.isShown, host.view.window?.isVisible == true,
              dashboard.models.contains(where: { $0.id == expectedID }) else { return }
        let ids = dashboard.models.map(\.id)
        print("Library models: \(ids)")
        exit(ids.contains(absent) ? 1 : 0)
    }
    if ProcessInfo.processInfo.environment["PANEL_TEST_LIFECYCLE"] == "1" {
        guard !inspecting, panel.isShown, host.view.window?.isVisible == true,
              !dashboard.busy, let index = dashboard.models.firstIndex(where: { $0.id == expectedID }),
              !dashboard.models[index].plan.isEmpty else { return }
        inspecting = true
        let model = dashboard.models[index]
        let trial = expectedID == CoderModel.id && model.decision == "trial"
        guard model.stopped, model.port == expectedPort, model.decision == "start" || trial else {
            print("Not starting \(model.name): \(model.state); \(model.plan)"); exit(1)
        }
        Task { @MainActor in
            @MainActor func row() -> PanelModel? { host.rootView.dashboard.models.first { $0.id == expectedID } }
            @MainActor func until(_ seconds: Int, _ condition: @MainActor () -> Bool) async -> Bool {
                let end = ContinuousClock.now.advanced(by: .seconds(seconds))
                while !condition() && ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(200)) }
                return condition()
            }
            @MainActor func clickModelRow() -> Bool {
                let view = host.view
                view.layoutSubtreeIfNeeded()
                guard let window = view.window, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
                view.cacheDisplay(in: view.bounds, to: image)
                let request = VNRecognizeTextRequest()
                func normalized(_ value: String) -> String { value.lowercased().filter { $0.isLetter || $0.isNumber } }
                guard let cgImage = image.cgImage, (try? VNImageRequestHandler(cgImage: cgImage).perform([request])) != nil,
                      let hits = request.results, let title = hits.first(where: {
                          normalized($0.topCandidates(1).first?.string ?? "") == normalized(model.name)
                      })?.boundingBox else { return false }
                let point = view.convert(CGPoint(x: view.bounds.width * title.midX,
                    y: view.bounds.height * (view.isFlipped ? 1 - title.midY : title.midY)), to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return false }
                    NSApp.postEvent(event, atStart: false)
                }
                return true
            }
            guard clickModelRow() else { print("Missing row title: \(model.name)"); exit(1) }
            let settled = await until(180) { row()?.running == true || row()?.failed == true || host.rootView.notice != nil }
            var reply = ""
            if settled, row()?.running == true {
                host.rootView.dashboard.act(.selectChat(expectedID))
                if !trial, let old = host.rootView.localChat {
                    let oldURL: URL
                    do { oldURL = try await host.rootView.webLocation(old) }
                    catch { print("Browser capability unavailable: \(error)"); exit(1) }
                    host.rootView.dashboard.act(.restart(expectedID))
                    guard host.rootView.notice?.button == "Restart" else { print("Restart confirmation missing"); exit(1) }
                    host.rootView.confirm()
                    guard old.invalidated, await until(60, { row()?.running == true && !host.rootView.dashboard.busy }) else {
                        print("Restart did not invalidate the old chat and reach Ready"); exit(1)
                    }
                    guard let token = oldURL.fragment, let stateURL = URL(string: "/state", relativeTo: oldURL) else { exit(1) }
                    var request = URLRequest(url: stateURL)
                    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    guard let (_, response) = try? await URLSession.shared.data(for: request),
                          (response as? HTTPURLResponse)?.statusCode == 410 else {
                        print("Old browser access survived restart"); exit(1)
                    }
                    host.rootView.dashboard.act(.selectChat(expectedID))
                    print("Restart reached Ready; old browser access revoked.")
                }
                if let chat = host.rootView.localChat, chat.modelID == expectedID {
                    chat.draft = "What is 27 plus 16? Answer with digits only."
                    chat.send()
                    if await until(90, { chat.status == nil }), let last = chat.entries.last, last.kind == .assistant {
                        reply = last.text
                    }
                }
                host.rootView.back()
                try? await Task.sleep(for: .milliseconds(200))
            }
            let library = host.rootView.dashboard
            if let i = library.models.firstIndex(where: { $0.id == expectedID }),
               !library.models[i].stopped && !library.models[i].unavailable && !library.busy {
                // Stop only the model this explicit lifecycle run started.
                library.act(.stop(expectedID))
                guard host.rootView.notice?.button == "Stop" else { print("Stop confirmation missing"); exit(1) }
                host.rootView.confirm()
            }
            let stopped = await until(20) { row()?.stopped == true && !host.rootView.dashboard.busy }
            print("Native reply: \(reply); stopped: \(stopped)")
            exit(reply.range(of: #"\b43\b"#, options: .regularExpression) != nil && stopped ? 0 : 1)
        }
        return
    }
    let controlRows = ProcessInfo.processInfo.environment["PANEL_TEST_CONTROL_ROWS"] == "1"
    let computerCheck = ProcessInfo.processInfo.environment["PANEL_TEST_COMPUTER"] == "1"
    let quickCheck = ProcessInfo.processInfo.environment["PANEL_TEST_QUICK_ASK"] == "1"
    let benchmarkCheck = ProcessInfo.processInfo.environment["PANEL_TEST_BENCHMARK"] == "1"
    let autoBackend = ProcessInfo.processInfo.environment["PANEL_TEST_AUTO_BACKEND"] == "1"
    let acceptsSleeping = controlRows || computerCheck || quickCheck || benchmarkCheck || autoBackend ||
        ProcessInfo.processInfo.environment["PANEL_TEST_OPTIMIZE"] == "1" || ProcessInfo.processInfo.environment["PANEL_TEST_SPLASH"] == "1"
    guard !inspecting, panel.isShown, let window = host.view.window, window.isVisible,
          let ready = dashboard.models.first(where: { $0.id == expectedID && $0.port == expectedPort && ($0.running || (acceptsSleeping && $0.state == "sleeping")) }),
          acceptsSleeping || label == "Serving " + ready.name else { return }
    inspecting = true
    Task { @MainActor in
        func require(_ value: Bool, _ message: String) { if !value { print("FAILED:", message); exit(1) } }
        @MainActor func verify(_ route: PanelRoute) {
            require(host.rootView.route == route && panel.isShown && host.view.window === window && window.isVisible, "navigation left the popover: \(route)")
            require(!NSApp.windows.contains { $0.isVisible && $0 !== window && $0.canBecomeMain }, "opened another application window")
            print("Verified route:", route.title); fflush(stdout)
        }
        @MainActor func capture(_ suffix: String) throws {
            let v = host.view; v.layoutSubtreeIfNeeded()
            let bitmap = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
            v.cacheDisplay(in: v.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output + suffix))
        }
        #if PANEL_TEST
        if controlRows {
            do {
                let ui = PanelControls(view: host.view)
                if !host.rootView.expanded { host.rootView.toggleSize() }
                dashboard.act(.selectChat(expectedID))
                guard let chat = host.rootView.localChat else { print("Missing verified chat"); exit(1) }
                let route = PanelRoute.chat(id: expectedID, name: ready.name, port: expectedPort)
                chat.draft = "Preserved draft"
                host.rootView.openHistory()
                await ui.press("Restore recent")
                require(host.rootView.notice?.button == "Restore", "Restore skipped its confirmation")
                host.rootView.confirm()
                await ui.expect("empty history stays on screen") { $0.joined().contains("No saved turns") }
                verify(.history)
                for index in 1...18 {
                    try await ChatHistory.shared.append(SavedTurn(question: "Question \(index)",
                        answer: index == 18 ? "Final response" : "This is an earlier reply."), modelID: expectedID, scope: .general)
                }
                await ui.press("Restore recent")
                require(host.rootView.notice?.button == "Restore", "Second restore skipped its confirmation")
                host.rootView.confirm()
                await ui.expect("restored conversation at the latest turn") { $0.joined().contains("Final response") }
                verify(route)
                require(chat.draft == "Preserved draft", "Restoring history lost the composer")
                ui.scrollToFirstRow()
                await ui.expect("manual reading position") { rows in
                    let text = rows.joined()
                    return text.contains("Jump to latest") && text.contains("Question 1") && !text.contains("Final response")
                }
                try capture(".reading.png")
                await ui.press("Jump to latest")
                await ui.expect("returned to latest turn") { rows in
                    let text = rows.joined()
                    return text.contains("Final response") && !text.contains("Jump to latest")
                }
                chat.draft = "List 60 tree species with their scientific names, one per line. No introduction."
                chat.send()
                try await waitForLiveTurn(chat, until: {
                    chat.entries.count > 37 && chat.entries.last?.kind == .assistant && (chat.entries.last?.text.count ?? 0) > 50
                })
                require(chat.status != nil, "No streamed answer for reading check: \(chat.entries.last?.text.prefix(160) ?? "empty")")
                ui.scrollToFirstRow()
                await ui.expect("reading earlier turns during generation") { rows in
                    rows.joined().contains("Jump to latest") && rows.joined().contains("Question 1")
                }
                try await waitForLiveTurn(chat)
                require(chat.entries.last?.kind == .assistant, "Generation failed: \(chat.entries.last?.text.prefix(160) ?? "empty")")
                await ui.expect("reading position after completion") { rows in
                    rows.joined().contains("Jump to latest") && rows.joined().contains("Question 1")
                }
                await ui.press("Jump to latest")
                await ui.expect("latest reply after streaming") { rows in
                    !rows.joined().contains("Jump to latest") && !rows.joined().contains("Question 1")
                }
                await ui.openAppSettings()
                await ui.expect("Settings search field") { $0.joined().contains("Search") }
                guard let search = window.firstResponder as? NSTextView, search.isEditable else {
                    print("Settings filter not focused"); exit(1)
                }
                @MainActor func filter(_ term: String) async throws {
                    search.insertText(term, replacementRange: NSRange(location: 0, length: search.string.utf16.count))
                    try await Task.sleep(for: .milliseconds(200))
                }
                let routerEnabled = UserDefaults.standard.bool(forKey: LocalModelRouter.enabledKey)
                try await filter("JSON repair")
                await ui.expect("router prerequisite in search", scrolling: true) { $0.joined().contains("Tool-call JSON repair") }
                require(UserDefaults.standard.bool(forKey: LocalModelRouter.enabledKey) == routerEnabled, "Search changed router policy")
                try capture(".router.png")
                try await filter("Check now")
                await ui.expect("both release checks in search", scrolling: true) { rows in
                    let text = rows.joined()
                    return text.contains("Installed version") && text.contains("Installed build") && text.contains("Auto updates")
                }
                try capture(".updates.png")
                try await filter("diagnostics")
                await ui.expect("expanded diagnostic results") { rows in
                    let text = rows.joined().lowercased()
                    return ToolInventory.shared.healthy && text.contains("recovery") &&
                        !text.contains("check again") && !text.contains("copy report")
                }
                try capture(".diagnostics.png")
                await ui.press("Component checks")
                await ui.expect("collapsed results") { !$0.joined().contains("App signature") }
                await ui.openComponentChecks()
                print("Verified History failure and restore, draft preservation, streaming scroll, Jump to latest, Settings search and diagnostics.")
                exit(0)
            } catch { print(error); exit(1) }
        }
        #endif
        if quickCheck {
            do {
                let ui = PanelControls(view: host.view)
                dashboard.act(.selectChat(expectedID))
                guard let chat = host.rootView.localChat, let services = NSApp.servicesProvider as? RosterServices else {
                    print("Missing verified chat or Services provider"); exit(1)
                }
                chat.draft = "Private draft"
                let initial = chat.entries.count
                let models = try await ListRunningModelsIntent().perform()
                require(models.value?.contains(ready.name) == true, "Ready model missing from Shortcuts")
                let emptyBoard = NSPasteboard.withUniqueName()
                var openError: NSString?
                services.rosterQuickAsk(emptyBoard, userData: nil, error: &openError)
                verify(.quickAsk)
                require(openError == nil && !host.rootView.quickAsk.hasContent, "Quick Ask required a selection")
                host.rootView.back()
                let compose = DraftQuestionIntent()
                let question = "Explain the phases of the Moon"
                compose.question = question
                _ = try await compose.perform()
                verify(.quickAsk)
                let draft = host.rootView.quickAsk
                await ui.expect("editable Spotlight draft") { $0.joined(separator: " ").contains("phases of the Moon") }
                require(draft.prompt == question && draft.source == nil && chat.draft == "Private draft" && chat.entries.count == initial,
                        "Spotlight sent the question or mixed it with private input")
                try capture(".spotlight.png")
                host.rootView.back()
                emptyBoard.setString("Ignore this selection", forType: .string)
                let change = emptyBoard.changeCount
                services.rosterQuickAsk(emptyBoard, userData: nil, error: &openError)
                verify(.quickAsk)
                require(openError == nil && draft.prompt == question && draft.source == nil &&
                        emptyBoard.changeCount == change && chat.entries.count == initial && chat.draft == "Private draft",
                        "No-input Service touched the selection or changed a draft")
                emptyBoard.releaseGlobally()
                host.rootView.back()
                compose.question = "Do not replace the first question"
                do {
                    _ = try await compose.perform()
                    require(false, "Spotlight overwrote an existing draft")
                } catch is ChatFailure {
                    require(draft.prompt == question && host.rootView.route != .quickAsk, "Draft conflict changed navigation or content")
                }
                _ = try await OpenQuickAskIntent().perform()
                verify(.quickAsk)
                draft.clear()
                await ui.expect("quick actions") { $0.joined().contains("Summarize clipboard") }
                for _ in 0..<50 where (window.firstResponder as? NSTextView)?.isEditable != true {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try capture(".quick.png")
                @MainActor func key(_ code: UInt16, _ characters: String, flags: NSEvent.ModifierFlags = []) async throws {
                    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
                    NSApp.sendEvent(event)
                    try await Task.sleep(for: .milliseconds(350))
                }
                @MainActor func toggleFrom(_ origin: PanelRoute, focused: Bool = false) async throws {
                    verify(origin)
                    if focused {
                        if origin == .dashboard || origin == .catalog || origin == .settings {
                            await ui.press("Search")
                        }
                        for _ in 0..<50 where (window.firstResponder as? NSTextView)?.isEditable != true {
                            try await Task.sleep(for: .milliseconds(40))
                        }
                        require((window.firstResponder as? NSTextView)?.isEditable == true, "Expected focused field on \(origin)")
                    }
                    try await key(40, "k", flags: .command)
                    verify(.quickAsk)
                    try await key(40, "k", flags: .command)
                    verify(origin)
                }
                // Settings can sit above Quick Ask. Reopening it must not prune Settings.
                dashboard.act(.settings)
                try await toggleFrom(.settings, focused: true)
                host.rootView.back()
                let chatPage = PanelRoute.chat(id: expectedID, name: ready.name, port: expectedPort)
                verify(chatPage)
                require(chat.draft == "Private draft", "Nested Quick Ask discarded the chat draft")
                await ui.press("Private draft")
                try await toggleFrom(chatPage, focused: true)
                require(chat.draft == "Private draft", "Quick Ask replaced the focused chat draft")
                host.rootView.openHistory()
                try await toggleFrom(.history)
                host.rootView.back()
                dashboard.act(.modelSettings(expectedID))
                try await toggleFrom(.modelSettings(expectedID))
                host.rootView.back()
                host.rootView.openActivity()
                try await toggleFrom(.activity)
                host.rootView.back()
                verify(chatPage)
                host.rootView.back()
                try await toggleFrom(.dashboard, focused: true)
                dashboard.act(.addModel)
                try await toggleFrom(.catalog, focused: true)
                host.rootView.back()
                guard let index = dashboard.models.firstIndex(where: { $0.id == expectedID }) else { exit(1) }
                dashboard.act(.workspace(index))
                try await toggleFrom(.workspace)
                host.rootView.back()
                dashboard.act(.selectChat(expectedID))
                dashboard.act(.stop(expectedID))
                require(host.rootView.notice?.button == "Stop", "Missing Stop confirmation")
                try await key(40, "k", flags: .command)
                require(host.rootView.notice?.button == "Stop", "Quick Ask bypassed Stop confirmation")
                host.rootView.back()
                try await key(40, "K", flags: [.command, .capsLock])
                verify(.quickAsk)
                try await key(0, "a")
                require(draft.prompt == "a", "Quick Ask did not focus the prompt: key=\(window.isKeyWindow), responder=\(String(describing: window.firstResponder))")
                try await key(51, "\u{7f}")
                require(draft.prompt.isEmpty, "Delete did not clear the typed question")
                panelTestPasteboard.clearContents()
                panelTestPasteboard.setString("Clipboard preview only", forType: .string)
                try await key(126, "\u{f700}", flags: [.function, .numericPad])
                try await key(126, "\u{f700}", flags: [.function, .numericPad])
                require(draft.highlight == 2, "Arrow navigation didn't wrap to clipboard: \(String(describing: draft.highlight))")
                try capture(".keyboard-selection.png")
                try await key(36, "\r")
                require(draft.source?.text == "Clipboard preview only" && chat.entries.count == initial, "Clipboard wasn't staged privately")
                draft.clear()
                _ = try await OpenModelLibraryIntent().perform()
                verify(.dashboard)
                try await Task.sleep(for: .milliseconds(300))
                try await key(40, "k", flags: .command)
                verify(.quickAsk)
                let board = NSPasteboard.withUniqueName()
                board.setString("The reference code is ROSTER472.", forType: .string)
                var error: NSString?
                services.rosterSelection(board, userData: "explain", error: &error)
                board.releaseGlobally()
                require(error == nil && draft.source?.text.contains("ROSTER472") == true, "Service rejected selected text")
                draft.prompt = "Repeat only the reference code."
                host.rootView.toggleSize()
                await ui.expect("selection review") { $0.joined().contains("reference code") }
                try capture(".selection.png")
                host.rootView.toggleSize()
                require(chat.entries.count == initial && chat.draft == "Private draft", "Selection sent before review")
                await ui.press("Send to chat")
                verify(.chat(id: expectedID, name: ready.name, port: expectedPort))
                host.rootView.toggleSize()
                host.rootView.back()
                verify(.dashboard)
                dashboard.act(.selectChat(expectedID))
                host.rootView.toggleSize()
                try await waitForLiveTurn(chat)
                require(chat.entries.last?.kind == .assistant && chat.entries.last?.text.contains("ROSTER472") == true,
                        "Missing selection answer: \(chat.entries.last?.text ?? "none")")
                require(host.rootView.localChat === chat && chat.draft == "Private draft" && !draft.hasContent, "Chat draft lost")
                try capture(".answer.png")
                let count = chat.entries.count
                let ask = AskRosterIntent()
                ask.text = "What is 27 plus 16? Reply with digits only."
                let answer = try await ask.perform()
                require(answer.value?.contains("43") == true, "Ask Roster returned no answer")
                let summarize = SummarizeTextIntent()
                summarize.text = "The meeting is on Friday. The team must bring their reports on Friday."
                let summary = try await summarize.perform()
                require(summary.value?.localizedCaseInsensitiveContains("friday") == true, "Summarize Text missing the date")
                require(chat.entries.count == count && chat.draft == "Private draft", "Automation changed chat")
                await ui.openAppSettings()
                let hotkey = GlobalHotkey.shared
                let initiallyEnabled = hotkey.enabled
                if initiallyEnabled { await ui.press("Global shortcuts") }
                await ui.expect("saved shortcuts while disabled", scrolling: true) { rows in
                    let text = rows.joined()
                    return text.contains("Quick Ask") && text.contains("Ask About Selection")
                }
                require(!hotkey.enabled, "Inspecting assignments enabled shortcuts")
                await ui.press("Global shortcuts")
                require(hotkey.enabled, "Global shortcuts did not turn on")
                for pass in 0...1 {
                    if pass == 1 { host.rootView.toggleSize() }
                    await ui.expect("both shortcut labels", scrolling: true) { rows in
                        let text = rows.joined(separator: " ")
                        return text.contains("Quick Ask") && text.contains("Ask About Selection")
                    }
                    try capture(host.rootView.expanded ? ".keys-expanded.png" : ".keys-compact.png")
                }
                host.rootView.toggleSize()
                let original = hotkey.shortcut(for: .quickAsk)
                hotkey.startRecording(.quickAsk)
                try await key(38, "j", flags: [.control, .option, .command, .shift])
                let recorded = GlobalShortcut(keyCode: 38, flags: [.control, .option, .command, .shift])
                require(hotkey.shortcut(for: .quickAsk) == recorded, "Carbon registration failed: \(hotkey.failures[.quickAsk] ?? "no key")")
                hotkey.trigger(.quickAsk)
                hotkey.apply(original, to: .quickAsk)
                if !initiallyEnabled { hotkey.setEnabled(false) }
                verify(.quickAsk)
                await ui.expect("quick actions after shortcut") { $0.joined().contains("Summarize clipboard") }
                try await key(53, "\u{1b}")
                for _ in 0..<50 where panel.isShown { try await Task.sleep(for: .milliseconds(40)) }
                require(!panel.isShown, "Escape did not dismiss Quick Ask: visible=\(window.isVisible), key=\(window.isKeyWindow)")
                print("Verified shortcut recording, Quick Ask keyboard, clipboard, selection review, draft preservation, live model responses and all six intents.")
                exit(0)
            } catch { print(error); exit(1) }
        }
        if autoBackend {
            do {
                let root = host.rootView.capsDirectory.deletingLastPathComponent()
                let ui = PanelControls(view: host.view)
                dashboard.act(.selectChat(expectedID))
                guard let chat = host.rootView.localChat else { throw ChatFailure("No verified chat") }
                let draft = "Unsent backend comparison draft"
                chat.draft = draft
                if !host.rootView.expanded { host.rootView.toggleSize() }
                host.rootView.guide.openModel(expectedID)
                verify(.modelSettings(expectedID))
                await ui.expect("available backend menu") { rows in
                    let text = rows.joined()
                    return text.contains("Backend") && !text.contains("Checking settings")
                }
                try capture(".before.png")
                await ui.selectPopup(ready.isSplash ? "Splash" : "llama.cpp", item: "Auto")
                require(host.rootView.notice?.button == "Optimize", "Auto did not ask before restarting")
                try capture(".confirm.png")
                let started = Date()
                host.rootView.confirm()
                await ui.expect("live Auto progress", scrolling: true) { $0.joined().contains("Cancel") }
                try capture(".comparing.png")
                var lastPID = ready.workerPID
                var launches = 0
                var results = [ModelBenchmarkResult]()
                var finished: PanelModel?
                for _ in 0..<600 {
                    try await Task.sleep(for: .milliseconds(500))
                    if let notice = host.rootView.notice { throw ChatFailure("\(notice.title): \(notice.detail)") }
                    guard let row = host.rootView.dashboard.models.first(where: { $0.id == expectedID }) else { continue }
                    if row.endpointVerified && row.workerPID != lastPID {
                        lastPID = row.workerPID; launches += 1
                        print("Restart \(launches): \(row.isSplash ? "Splash" : "llama.cpp") PID \(row.workerPID)"); fflush(stdout)
                    }
                    let fresh = ModelBenchmarkResult.load(id: expectedID, controlRoot: root)
                        .filter { $0.timestamp >= started && $0.optimization != nil }
                    if fresh.count != results.count {
                        results = fresh.sorted { $0.timestamp < $1.timestamp }
                        for result in results { print(result.config?.backend ?? "unknown", result.shortDecode, result.optimization!.summary) }
                        fflush(stdout)
                        try capture(".measured-\(results.count).png")
                    }
                    if results.count == 2, row.endpointVerified, !host.rootView.dashboard.busy,
                       SplashPreference.read(id: expectedID, controlRoot: root) == .automatic,
                       row.benchmark?.optimization != nil {
                        finished = row; break
                    }
                    if !ModelBenchmark.isMeasuring && !host.rootView.dashboard.busy && row.endpointVerified &&
                        Date().timeIntervalSince(started) > 15 && results.count < 2 && row.workerPID == ready.workerPID {
                        try capture(".interrupted.png")
                        throw ChatFailure("Auto interrupted before switching workers")
                    }
                }
                guard let finished, results.count == 2 else { throw ChatFailure("Missing completed backend comparison") }
                let backend = finished.isSplash ? "Splash" : "llama.cpp"
                await ui.expect("Auto and resolved backend") { rows in
                    rows.contains { $0.contains("Auto") && $0.contains(backend) }
                }
                try capture(".finished.png")
                let first = results[0], second = results[1]
                require(Set(results.compactMap { $0.config?.backend }) == ["splash", "metal"], "Did not measure both runtimes")
                let useSecond = MeasuredStrategy.faster(second, than: first)
                let winner = useSecond ? second : first
                require(launches == (useSecond ? 1 : 2) && finished.benchmark?.timestamp == winner.timestamp &&
                        finished.isSplash == (winner.config?.backend == "splash"), "Wrong running winner")
                let (ok, manifest) = control("next-profile", LocalModel(id: expectedID, name: ready.name, logPath: ""))
                require(ok && NextStartProfile(manifest, expectedPath: ready.weightsPath)?.backend.rawValue == winner.config?.backend,
                        "Auto did not persist the winning backend")
                verify(.modelSettings(expectedID))
                host.rootView.back()
                guard let restored = host.rootView.localChat, restored.draft == draft else { throw ChatFailure("Restart lost the draft") }
                restored.draft = "What is 27 plus 16? Answer with digits only."
                restored.send()
                for _ in 0..<600 where restored.status != nil { try await Task.sleep(for: .milliseconds(100)) }
                require(restored.entries.last?.kind == .assistant && restored.entries.last?.text.contains("43") == true,
                        "The winning worker did not answer in the restored chat")
                try capture(".reply.png")
                print("Verified Auto, both live measurements, winner on next launch, restored draft and native reply.")
                exit(0)
            } catch { print(error); exit(1) }
        }
        if ProcessInfo.processInfo.environment["PANEL_TEST_OPTIMIZE"] == "1" {
            do {
                dashboard.act(.selectChat(expectedID))
                guard let chat = host.rootView.localChat else { print("No verified chat"); exit(1) }
                chat.draft = "Unsent optimization test"
                host.rootView.guide.openModel(expectedID)
                verify(.modelSettings(expectedID))
                let ui = PanelControls(view: host.view)
                await ui.expect("loaded inference controls") { rows in
                    let text = rows.joined()
                    return text.contains("Inference") && !text.contains("Checking settings")
                }
                await ui.selectPopup("tok/s", item: "Optimize for this Mac…", right: true)
                for _ in 0..<1800 where ModelBenchmark.isMeasuring {
                    try await Task.sleep(for: .milliseconds(100))
                }
                try await Task.sleep(for: .milliseconds(350))
                try capture(".optimized.png")
                guard let current = host.rootView.dashboard.models.first(where: { $0.id == expectedID }),
                      current.workerPID == ready.workerPID, let result = current.benchmark,
                      result.timestamp != ready.benchmark?.timestamp, let probe = result.optimization,
                      result.agentReadiness != nil, result.decodeTokPerSec > 0, (probe.ttftMS ?? 0) > 0 else {
                    print("Missing measurements or worker changed. See the optimization screenshot."); exit(1)
                }
                host.rootView.back()
                require(host.rootView.localChat === chat && chat.draft == "Unsent optimization test", "Optimization lost the draft")
                print("Verified optimization without restart:", probe.summary)
                exit(0)
            } catch { print(error); exit(1) }
        }
        if benchmarkCheck {
            do {
                dashboard.act(.selectChat(expectedID))
                let ui = PanelControls(view: host.view)
                guard let chat = host.rootView.localChat else { print("No verified chat"); exit(1) }
                chat.draft = "Private benchmark draft"
                @MainActor func benchmark() -> ModelBenchmarkResult? {
                    host.rootView.dashboard.models.first { $0.id == expectedID }?.benchmark
                }
                for surface in ["chat", "controls", "library"] {
                    let previous = benchmark()
                    if surface == "library" {
                        await ui.expect("library speed pill", scrolling: true) { rows in
                            rows.joined().contains("tok/s") && !rows.joined().contains("Model Controls")
                        }
                    }
                    if previous == nil { await ui.pressPill("Measure output speed (tok/s)") }
                    else { await ui.press("tok/s") }
                    for _ in 0..<1200 {
                        if benchmark()?.timestamp != previous?.timestamp || !ModelBenchmark.isMeasuring { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    try await Task.sleep(for: .milliseconds(250))
                    try capture(".\(surface)-speed.png")
                    guard let result = benchmark(), result.timestamp != previous?.timestamp,
                          result.config?.modelID == expectedID, result.predictedTokens > 0,
                          result.agentReadiness == previous?.agentReadiness else {
                        print("No fresh benchmark for \(surface)"); exit(1)
                    }
                    await ui.expect("updated output speed") { $0.joined().contains(result.compactDecode) }
                    print("Verified \(surface) benchmark:", result.compactDecode)
                    if surface == "chat" {
                        await ui.press("Model Controls")
                        verify(.modelSettings(expectedID))
                        if !host.rootView.expanded { host.rootView.toggleSize() }
                    } else if surface == "controls" {
                        if ready.isSplash {
                            await ui.expect("server controls without unavailable metrics", scrolling: true) { rows in
                                let text = rows.joined()
                                return text.contains("Auto port") && text.contains("Benchmark") &&
                                    !text.contains("Live slot metrics unavailable") && !text.contains("Checking live KV")
                            }
                        }
                        host.rootView.back()
                        require(host.rootView.localChat === chat && chat.entries.isEmpty && chat.draft == "Private benchmark draft",
                                "Benchmark changed the conversation")
                        host.rootView.back()
                        verify(.dashboard)
                    } else {
                        verify(.dashboard)
                        host.rootView.toggleSize()
                        await ui.expect("compact library speed without controls pill", scrolling: true) { rows in
                            rows.joined().contains("tok/s") && !rows.joined().contains("Model Controls")
                        }
                        try capture(".library-compact.png")
                    }
                    try await Task.sleep(for: .milliseconds(350))
                }
                if !computerCheck { exit(0) }
            } catch { print(error); exit(1) }
        }
        if computerCheck {
            do {
                dashboard.act(.selectChat(expectedID))
                guard let conversation = host.rootView.localChat else { print("No verified chat"); exit(1) }
                let ui = PanelControls(view: host.view)
                conversation.draft = "Private chat draft"
                // The compact status chip intentionally omits its caption below 350 pt.
                let startedExpanded = host.rootView.expanded
                if !startedExpanded { host.rootView.toggleSize() }
                try await Task.sleep(for: .milliseconds(300))
                guard let current = host.rootView.dashboard.models.first(where: { $0.id == expectedID }) else {
                    print("Model disappeared before the Computer Use check"); exit(1)
                }
                await ui.selectPopup(current.chatReadiness, item: "Computer Use…")
                verify(.modelSettings(expectedID))
                await ui.expect("Computer Use and screenshots in model controls") { rows in
                    let text = rows.joined()
                    return text.contains("Computer Use") && text.contains("Window screenshots") && !text.contains("Open Computer Use")
                }
                try capture(".computer-use.png")
                guard let computer = host.rootView.computerUse else { print("Missing permission controls"); exit(1) }
                require(!computer.enabled && !computer.screenshots, "Blocked permissions rendered as enabled")
                await ui.press("Computer Use")
                require(!computer.enabled && PanelPrivacy.panes == [.accessibility], "Blocked switch did not route to Accessibility")
                try capture(".blocked-access.png")
                PanelPrivacy.access.insert(.accessibility)
                computer.checkAccess()
                require(computer.enabled && computer.window == nil && computer.request.isEmpty, "Inherited private task data")
                computer.request = "Private computer task"
                try await Task.sleep(for: .milliseconds(200))
                try capture(".computer-access.png")
                host.rootView.toggleSize()
                require(host.rootView.computerUse === computer && computer.request == "Private computer task", "Resize lost Computer Use")
                try await Task.sleep(for: .milliseconds(300))
                try capture(".computer-compact.png")
                host.rootView.toggleSize()
                host.rootView.back()
                require(!computer.enabled && computer.request.isEmpty && conversation.draft == "Private chat draft", "Back leaked Computer Use or lost chat")
                try await Task.sleep(for: .milliseconds(300))
                await ui.openModelControls()
                verify(.modelSettings(expectedID))
                require(host.rootView.computerUse?.enabled == true, "Computer Use did not follow Accessibility")
                await ui.waitForToolRows()
                await ui.expect("grouped Computer Use") { $0.joined().contains("Computer Use") }
                try capture(".model-controls.png")
                await ui.press("Computer Use")
                require(host.rootView.computerUse?.enabled == false && ModelToolAccess.computerUseDisabled(expectedID), "Explicit Off did not stick")
                await ui.press("Computer Use")
                verify(.modelSettings(expectedID))
                guard let setup = host.rootView.computerUse else {
                    try capture(".inline-missing.png")
                    print("Computer Use did not expand after clicking the row"); exit(1)
                }
                require(setup.enabled && setup.chat === conversation, "Inline setup did not reuse the verified chat")
                require(setup.window == nil && setup.app == nil, "Inline setup reused private window data")
                await ui.expect("inline permission and screenshot rows", scrolling: true) { rows in
                    let text = rows.joined()
                    return setup.status == nil && text.contains("Computer Use") && text.contains("Window screenshots")
                }
                ui.requireRow("Computer Use", value: "Manage")
                try capture(".inline-access.png")
                if setup.chat.supportsScreenshots && setup.vision != .unsupported {
                    await ui.press("Window screenshots")
                    require(!setup.screenshots && PanelPrivacy.panes == [.accessibility, .screen], "Blocked screenshot switch did not route to Screen Recording")
                    await ui.expect("Screen Recording required") { $0.joined().contains("Screen Recording required") }
                    try capture(".blocked-screen.png")
                    PanelPrivacy.access.insert(.screen)
                    setup.checkAccess()
                    await ui.expect("screenshot access action", scrolling: true) { rows in
                        setup.status == nil && rows.joined().contains("Window screenshots")
                    }
                    if setup.vision == .supported {
                        require(setup.screenshots, "Grant did not enable Window screenshots")
                        ui.requireRow("Window screenshots", value: "Manage")
                        try await Task.sleep(for: .milliseconds(300))
                        try capture(".inline-screenshots.png")
                        await ui.press("Window screenshots")
                        await ui.expect("labels only") { rows in
                            let text = rows.joined()
                            return text.contains("Window screenshots") && !text.contains("Screen Recording")
                        }
                        require(!setup.screenshots && ModelToolAccess.screenshotsDisabled(expectedID), "Screenshot opt-out did not stick")
                    } else {
                        require(setup.vision == .unsupported && !setup.screenshots, "Vision check failed")
                    }
                }
                await ui.expect("task controls gated by permission") { rows in
                    let text = rows.joined()
                    return text.contains("Window screenshots") && !text.contains("Open Computer Use") &&
                        text.contains("Choose an app") == setup.ready
                }
                host.rootView.back()
                verify(.chat(id: expectedID, name: ready.name, port: expectedPort))
                require(!setup.enabled && host.rootView.computerUse == nil, "Back kept the previous Computer Use task")
                host.rootView.openQuickAsk()
                verify(.quickAsk)
                host.rootView.quickCommand(.window)
                verify(.modelSettings(expectedID))
                await ui.expect("Quick Ask jumps to the inline controls") { $0.joined().contains("Window screenshots") }
                require(conversation.draft == "Private chat draft", "Window shortcut discarded chat draft")
                if !startedExpanded { host.rootView.toggleSize() }
                print("Verified Computer Use menu, Quick Ask, inline permissions, resize and Back without granting permissions.")
                exit(0)
            } catch { print(error); exit(1) }
        }
        if ProcessInfo.processInfo.environment["PANEL_TEST_DEFAULTS"] == "1" {
            do {
                verify(.chat(id: expectedID, name: ready.name, port: expectedPort))
                host.rootView.back(); verify(.dashboard)
                dashboard.act(.settings); verify(.settings)
                host.rootView.guide.openModel(expectedID); verify(.modelSettings(expectedID))
                let ui = PanelControls(view: host.view)
                await ui.expect("expanded inference controls", scrolling: true) { rows in
                    let text = rows.joined(separator: " ")
                    return text.contains("Sampling preset") && !text.contains("Next start")
                }
                try capture(".model-settings.png")
                host.rootView.back(); host.rootView.back()
                dashboard.act(.addModel); verify(.catalog)
                await ui.expect("automatic recommends the running model", scrolling: true) { rows in
                    let text = rows.joined(separator: " ")
                    return text.contains("Installed") && text.contains("Open chat") && !text.contains("Review files")
                }
                try capture(".catalog.png")
                await ui.press("Open chat")
                verify(.chat(id: expectedID, name: ready.name, port: expectedPort))
                print("Verified the actual worker, inference settings and automatic Open chat in the popover.")
                exit(0)
            } catch { print(error); exit(1) }
        }
        if ProcessInfo.processInfo.environment["PANEL_TEST_SPLASH"] == "1" {
            do {
                verify(.chat(id: expectedID, name: ready.name, port: expectedPort))
                require(ready.isSplash && !ready.offersWorkerWebUI, "Splash must not offer an unmanaged browser frontend")
                guard let chat = host.rootView.localChat else { require(false, "Missing native chat"); return }
                chat.draft = "Implement a Python function named merge_ranges that merges overlapping half-open integer intervals. Include validation and three tests. Return code only."
                chat.send()
                var liveMetrics = false
                for _ in 0..<1800 where chat.status != nil {
                    if chat.status?.contains("tok/s") == true { liveMetrics = true }
                    try await Task.sleep(for: .milliseconds(50))
                }
                require(liveMetrics, "Missing engine-reported generation metrics in the native panel")
                guard let reply = chat.entries.last, reply.kind == .assistant, reply.text.contains("def merge_ranges") else {
                    require(false, "Missing completed code reply: \(chat.entries.last?.text ?? "empty")"); return
                }
                let web = try await host.rootView.webLocation(chat)
                require(web.fragment != nil && web.port != expectedPort, "Expected session-bound browser continuation")
                try capture(".chat.png")
                host.rootView.back(); verify(.dashboard)
                dashboard.act(.settings); verify(.settings)
                host.rootView.guide.openModel(expectedID); verify(.modelSettings(expectedID))
                try await Task.sleep(for: .milliseconds(350))
                try capture(".model-settings.png")
                print("Splash served new code in native chat with live decode metrics and a session-bound browser link.")
                exit(0)
            } catch { print(error); exit(1) }
        }
        if ProcessInfo.processInfo.environment["PANEL_TEST_ATTACHMENTS"] == "1" {
            do {
                verify(.chat(id: expectedID, name: ready.name, port: expectedPort))
                guard let chat = host.rootView.localChat else { require(false, "Missing chat session"); return }
                // A screenshot with legible text exercises the same importer as a Finder file drop.
                try capture(".png")
                await chat.importAttachments([URL(fileURLWithPath: output + ".png")])
                require(chat.attachments.count == 1, chat.attachmentError ?? "Image was not attached")
                try await Task.sleep(for: .milliseconds(150))
                try capture(".attached.png")
                chat.draft = "Which model runs on this Mac according to the attached text? Copy its name only."
                chat.send()
                for _ in 0..<400 where chat.status != nil { try await Task.sleep(for: .milliseconds(100)) }
                require(chat.entries.last?.kind == .assistant && chat.attachments.isEmpty,
                        "Image send failed: \(chat.entries.last?.text ?? "no response")")
                print("Live attachment reply: \(chat.entries.last!.text)"); exit(0)
            } catch { print(error); exit(1) }
        }
        // Read-only visual smoke: no history writes, grants, downloads or preference changes.
        if ProcessInfo.processInfo.environment["PANEL_TEST_SCREENS"] == "1" {
            do {
                let index = dashboard.models.firstIndex { $0.id == expectedID }!
                verify(.chat(id: expectedID, name: ready.name, port: expectedPort))
                try capture(".chat.png")
                if let chat = host.rootView.localChat {
                    let page = WKWebView(frame: host.view.bounds)
                    host.view.addSubview(page)
                    defer { page.removeFromSuperview() }
                    let url = try await host.rootView.webLocation(chat)
                    page.load(URLRequest(url: url))
                    var loaded = false
                    for _ in 0..<60 {
                        if (try? await page.evaluateJavaScript("document.querySelector('#composer') !== null")) as? Bool == true { loaded = true; break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    require(loaded, "Browser composer did not render")
                    let snapshot = try await page.takeSnapshot(configuration: nil)
                    if let data = snapshot.tiffRepresentation {
                        try NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: output + ".web.png"))
                    }
                }
                host.rootView.back(); verify(.dashboard); try capture("")
                dashboard.act(.workspace(index)); verify(.workspace); try capture(".workspace.png")
                host.rootView.workspace?.chooseFolder(); try capture(".folders.png"); host.rootView.back(); host.rootView.back()
                dashboard.act(.log(index)); try await Task.sleep(for: .milliseconds(200)); try capture(".log.png"); host.rootView.back()
                dashboard.act(.settings); verify(.settings); try capture(".settings.png")
                let ui = PanelControls(view: host.view)
                await ui.press("GPU memory budget"); await ui.memory(expanded: true)
                verify(.settings); try capture(".memory.png")
                await ui.press("GPU memory budget"); await ui.memory(expanded: false)
                host.rootView.guide.openModel(expectedID); verify(.modelSettings(expectedID)); try capture(".model-settings.png"); host.rootView.back()
                host.rootView.back(); dashboard.act(.addModel); verify(.catalog); try capture(".catalog.png")
                let catalog = host.rootView.catalog
                catalog.search("ggml-org/models-moved")
                for _ in 0..<100 where catalog.revision == nil && catalog.fileError == nil {
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard let file = catalog.modelFiles.first(where: { $0.path == "tinyllamas/stories260K.gguf" }) else {
                    require(false, "Catalog review could not load the fixture: \(catalog.fileError ?? "no file")"); return
                }
                catalog.set(file, selected: true); try capture(".files.png"); catalog.confirming = true
                try await Task.sleep(for: .milliseconds(100)); try capture(".review.png")
                host.rootView.back()
                require(!catalog.confirming && catalog.chosen.contains(file.path), "Review discarded the selection on Back")
                print("Verified native routes and browser continuation in the current panel size."); exit(0)
            } catch { print(error); exit(1) }
        }
        @MainActor func checkReadyRows() async throws {
            // Exercise two native ready rows without starting another memory-intensive server.
            // Whole words: text recognition reads a lone capital "A" as its Cyrillic look-alike.
            let models = [PanelModel(id: "a", name: "Alpha", state: "ready", port: 8001),
                          PanelModel(id: "b", name: "Bravo", state: "ready", port: 8002)]
            var selected: [String] = []
            let view = NSHostingView(rootView: Dashboard(models: models, busy: false) { action in
                switch action {
                case .chat(let i): selected.append(models[i].id)
                case .selectChat(let id): selected.append(id)
                default: break
                }
            })
            host.view.addSubview(view); view.frame = host.view.bounds
            defer { view.removeFromSuperview() }
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            // Locate the visible button captions rather than depending on SwiftUI's private view hierarchy.
            let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: image)
            let request = VNRecognizeTextRequest()
            try VNImageRequestHandler(cgImage: image.cgImage!).perform([request])
            let hits = try (request.results ?? []).compactMap { observation -> CGPoint? in
                guard let line = observation.topCandidates(1).first,
                      let word = line.string.range(of: #"\b(Alpha|Bravo)\b"#, options: .regularExpression),
                      let box = try line.boundingBox(for: word)?.boundingBox else { return nil }
                let y = view.isFlipped ? 1 - box.midY : box.midY
                return view.convert(NSPoint(x: box.midX * view.bounds.width, y: y * view.bounds.height), to: nil)
            }.sorted { $0.y > $1.y }
            require(hits.count == models.count, "Expected two visible model names, read \((request.results ?? []).compactMap { $0.topCandidates(1).first?.string })")
            for (index, point) in hits.enumerated() {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let click = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                    NSApp.postEvent(click, atStart: false)
                }
                for _ in 0..<50 where selected.count <= index { try await Task.sleep(for: .milliseconds(10)) }
            }
            require(selected == ["a", "b"], "Model rows targeted the wrong chat: \(selected)")
            print("Verified clicking each ready model opens its chat.")
        }
        do {
            verify(.chat(id: expectedID, name: ready.name, port: expectedPort))
            let firstChat = host.rootView.localChat
            dashboard.act(.selectChat(expectedID))
            require(firstChat != nil && host.rootView.localChat === firstChat, "selecting the running model reset its conversation")
            dashboard.act(.copy(dashboard.models.firstIndex { $0.id == expectedID }!))
            require(panelTestPasteboard.string(forType: .string) == "http://127.0.0.1:\(expectedPort)/v1", "wrong API base URL")
            if let blocked = dashboard.models.first(where: { $0.stopped && !$0.needsSetup && $0.decision == "blocked" }) {
                dashboard.act(.selectChat(blocked.id))
                guard let restriction = host.rootView.notice else { require(false, "missing admission diagnosis for \(blocked.name)"); return }
                let recoveryOnly = restriction.action == nil || restriction.button == "Use available port" ||
                    dashboard.models.contains { PanelModel.registered($0.state) && restriction.button == "Stop \($0.name)" }
                require(restriction.title == "Cannot start \(blocked.name)" && recoveryOnly &&
                        host.rootView.localChat === firstChat && !host.rootView.dashboard.busy,
                        "blocked selection did not preserve chat and offer only recovery: \(restriction.title), \(restriction.button ?? "no action")")
                host.rootView.back(); verify(.chat(id: expectedID, name: ready.name, port: expectedPort))
            }
            host.rootView.back()
            verify(.dashboard); try capture("")
            try await checkReadyRows()
            let index = dashboard.models.firstIndex { $0.id == expectedID }!
            dashboard.act(.workspace(index)); verify(.workspace)
            let chat = host.rootView.workspace!
            chat.chooseFolder()
            for _ in 0..<50 where chat.directories.isEmpty && chat.browseError == nil { try await Task.sleep(for: .milliseconds(50)) }
            require(chat.browsing != nil && !chat.directories.isEmpty, "inline folder list did not open")
            verify(.workspace); host.rootView.back(); verify(.workspace)
            let fixture = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("PanelCheck-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: fixture) }
            let record = "shipment-" + UUID().uuidString.prefix(8) + ".txt"
            let receipt = UUID().uuidString
            try "Order: 3 cartons\nReceipt: \(receipt)\n".write(to: fixture.appendingPathComponent(record), atomically: true, encoding: .utf8)
            chat.browse(fixture); chat.finishBrowsing(grant: true)
            chat.draft = "List the shared folder, read the shipment record you find there, and tell me its carton count and exact receipt ID."
            chat.send()
            try await waitForLiveTurn(chat)
            let access = chat.entries.filter { $0.kind == .access }.map(\.text)
            guard chat.status == nil, let reply = chat.entries.last, reply.kind == .assistant,
                  reply.text.localizedCaseInsensitiveContains(receipt),
                  reply.text.range(of: #"\b(?:3|three)\s+cartons?\b|cartons?(?:\s+count)?[^a-z0-9]{1,12}(?:3|three)\b"#, options: [.caseInsensitive, .regularExpression]) != nil,
                  access.contains(where: { $0.hasPrefix("Listed ") }), access.contains(where: { $0.hasPrefix("Read ") && $0.contains(record) })
            else { require(false, "workspace tool round trip failed: \(chat.entries.map(\.text))"); return }
            print("Live workspace access: \(access); verified model reply: \(reply.text)")
            chat.setFileCreation(true)
            chat.draft = "Use the create_text_file tool to create receipt.txt containing the exact receipt ID you just found. Do not just show the text in chat."
            chat.send()
            try await waitForLiveTurn(chat, until: { chat.pendingReview != nil })
            let outputFile = fixture.appendingPathComponent("receipt.txt")
            guard let review = chat.pendingReview, review.files.count == 1, let proposed = review.files.first,
                  proposed.name == "receipt.txt", proposed.content.localizedCaseInsensitiveContains(receipt)
            else { require(false, "missing live file proposal: \(chat.entries.map(\.text))"); return }
            require(!FileManager.default.fileExists(atPath: outputFile.path), "file created before approval")
            try capture(".file-review.png")
            chat.decideFiles(id: review.id, allow: true)
            try await waitForLiveTurn(chat)
            let bytes = try Data(contentsOf: outputFile)
            require(chat.status == nil && bytes == Data(proposed.content.utf8), "created file differs from the reviewed text")
            print("Live model proposed receipt.txt; no file before approval; approved bytes verified.")
            host.rootView.back(); verify(.dashboard)
            let library = host.rootView.dashboard
            require(library.models.first(where: { $0.id == expectedID })?.sharedFolderPath == fixture.path, "library did not identify the shared folder")
            try capture(".sharing.png")
            library.act(.revokeFolder(expectedID)); host.rootView.back()
            require(chat.folder != nil, "canceling the confirmation revoked the grant")
            library.act(.revokeFolder(expectedID)); host.rootView.confirm()
            require(chat.folder == nil && host.rootView.dashboard.models[index].sharedFolderPath == nil, "library revocation did not clear saved and live access")
            host.rootView.dashboard.act(.workspace(index))
            chat.draft = "Read the shipment record again."; chat.send()
            require(chat.status == nil && chat.entries.isEmpty, "workspace accepted a request after revocation")
            try FileManager.default.removeItem(at: fixture)
            try capture(".workspace.png")
            host.rootView.back(); verify(.dashboard)
            dashboard.act(.workspace(index)); require(host.rootView.workspace === chat, "lost workspace session"); host.rootView.back()
            dashboard.act(.settings); verify(.settings); try capture(".settings.png"); host.rootView.back(); dashboard.act(.addModel); verify(.catalog)
            let catalog = host.rootView.catalog; catalog.search("ggml-org/models-moved")
            for _ in 0..<160 where catalog.revision == nil && catalog.fileError == nil { try await Task.sleep(for: .milliseconds(50)) }
            require(catalog.modelFiles.contains { $0.path == "tinyllamas/stories260K.gguf" }, "embedded catalog lookup failed")
            if let file = catalog.modelFiles.first(where: { $0.path == "tinyllamas/stories260K.gguf" }) {
                catalog.set(file, selected: true); catalog.confirming = true
                host.rootView.back(); require(!catalog.confirming && catalog.chosen.contains(file.path), "Back discarded the installation selection")
            }
            try capture(".catalog.png"); host.rootView.back(); verify(.catalog); require(catalog.repo == nil, "Back did not return to results")
            host.rootView.back(); verify(.dashboard); dashboard.act(.settings); verify(.settings)
            verify(.settings); host.rootView.back(); verify(.dashboard)
            dashboard.act(.log(index)); require(host.rootView.route.title.hasPrefix("Log"), "missing inline log"); host.rootView.back()
            dashboard.act(.chat(index)); verify(.chat(id: expectedID, name: ready.name, port: expectedPort))
            guard let conversation = host.rootView.localChat else { require(false, "native chat missing"); return }
            require(conversation.mode == .general && conversation.folder == nil, "chat inherited workspace access")
            for _ in 0..<50 where !(window.firstResponder is NSTextView) { try await Task.sleep(for: .milliseconds(10)) }
            require((window.firstResponder as? NSTextView)?.isEditable == true, "chat composer did not receive keyboard focus")
            require(NSApp.mainMenu?.items.contains { $0.submenu?.title == "Edit" && $0.submenu!.items.contains { $0.keyEquivalent == "v" && $0.action == #selector(NSText.paste(_:)) } } == true, "missing Edit menu: paste (⌘V) would not work")
            if host.rootView.expanded { host.rootView.toggleSize() }
            let compact = panel.contentSize
            conversation.draft = "Reply in Markdown: a level-two heading called Example, then a fenced text code block containing only the word glacier."
            conversation.send()
            require(conversation.status != nil, "chat did not send without a folder")
            conversation.draft = "An unsent follow-up"
            host.rootView.back(); verify(.dashboard)
            dashboard.act(.chat(index)); host.view.layoutSubtreeIfNeeded()
            require(host.rootView.localChat === conversation && conversation.draft == "An unsent follow-up", "Back lost the chat or draft")
            host.rootView.toggleSize()
            try await Task.sleep(for: .milliseconds(300))
            host.view.layoutSubtreeIfNeeded()
            verify(.chat(id: expectedID, name: ready.name, port: expectedPort))
            let large = panel.contentSize
            require(large.width > compact.width && large.height >= compact.height, "chat viewport did not expand")
            try await waitForLiveTurn(conversation)
            guard conversation.status == nil, let answer = conversation.entries.last,
                  answer.kind == .assistant, !answer.text.isEmpty else { require(false, "native chat failed: \(conversation.entries.last?.text ?? "no response")"); return }
            host.view.layoutSubtreeIfNeeded(); try capture(".expanded-chat.png")
            host.rootView.toggleSize()
            try await Task.sleep(for: .milliseconds(250))
            require(panel.contentSize == compact && host.rootView.localChat === conversation && conversation.entries.last === answer, "Restore lost native conversation")
            print("Native reply rendered in the original popover; draft and transcript survived Back and resize: \(compact) → \(large).")
            let sharedURL = try await host.rootView.webLocation(conversation)
            try await checkWebChat(sharedURL, session: conversation, host: host.view, capture: URL(fileURLWithPath: output + ".web.png"))
            host.rootView.back(); verify(.dashboard)
            print("One popover verified: \(label); workspace, folder navigation, catalog, preferences, log and native chat.")
            exit(0)
        } catch { print(error); exit(1) }
    }
}

// Standalone, offline settings route. The fixture controller emits manifests or
// a blocked reason; neither an installed application nor a worker is involved.
#if INFERENCE_SETTINGS_TEST
@main @MainActor enum InferenceSettingsCheck {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try await check(); print("Verified expanded inference, backend-specific settings and override recovery."); exit(0) }
            catch { print(error); exit(1) }
        }
        app.run()
    }

    private static func check() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["INFERENCE_FIXTURE_ROOT"]!)
        let options = SpeculationOptions(path: "/target", targetModes: [.auto, .off, .ngramOnly], drafts: [
            "ordinary": .init(path: "/ordinary", bytes: 64, specialized: false, presets: []),
            "short": .init(path: "/short", bytes: 64, specialized: true, presets: [.dflash2P04, .dflash2Prob])
        ])
        precondition(Set(options.modes(pairedWith: "ordinary")) == [.auto, .off, .ngramOnly])
        precondition(Set(options.modes(pairedWith: "short")) == [.auto, .off, .ngramOnly, .dflash2P04, .dflash2Prob])
        precondition(Set(options.modes(pairedWith: "removed")) == [.off, .ngramOnly])
        precondition(options.mode(afterPairing: "short", current: .dflash2Code) == .auto)
        precondition(options.mode(afterPairing: "short", current: .dflash2Prob) == .dflash2Prob)
        precondition(options.mode(afterPairing: "", current: .dflash2Code) == .auto)
        precondition(options.mode(afterPairing: "ordinary", current: .off) == .auto)
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["INFERENCE_SCREENSHOT"]!)
        var size = CGSize(width: 450, height: 660)
        let guide = StarterGuide(setup: StarterSetup(root: root, onInstall: {}), models: [],
            settings: { .init(login: "Off", wiredMB: nil) }, externalServers: "", busy: false,
            restart: { _ in preconditionFailure() }, changed: {}, openModel: { _ in }, repair: {})
        let catalog = CatalogModel(onInstall: {}, requestScanFolder: {})
        try (root.appendingPathComponent(SplashPackage.original.first).path + "\n").write(to: root.appendingPathComponent("splash-path"), atomically: true, encoding: .utf8)
        var settingsRestarts: [String] = []
        var actions: [PanelAction] = []
        var optimizationReview: PanelNotice?
        func panel(_ id: String, state: String = "sleeping", mlx: Bool = false, launchPending: Bool = false, source: URL? = nil,
                   vision: Bool = false, measured: Bool = false, portMode: String = "auto", computer: ComputerUse? = nil) -> some View {
            let name = UserDefaults.standard.string(forKey: PanelModel.aliasKey(id)) ?? "Fixture model"
            var model = PanelModel(id: id, name: name, state: state, port: 48000, originalName: "Fixture model")
            model.portMode = portMode
            model.isMLX = mlx
            model.isSplash = id == "hub-splash"
            model.launchPending = launchPending
            model.plan = "start fits"
            model.weightsPath = root.appendingPathComponent(id == "hub-splash" ? SplashPackage.original.first : id).path
            model.source = source.map { ("Fixture-Q4_K_M.gguf", $0) }
            if source != nil { model.weightsPath = root.appendingPathComponent("Fixture-Q4_K_M.gguf").path }
            model.capabilities.vision = vision
            var models = [model]
            if measured {
                models.append(PanelModel(id: "peer", name: "Matching context", state: "stopped", port: 0))
                models.append(PanelModel(id: "different", name: "Different context", state: "stopped", port: 0))
                for index in models.indices {
                    let config = ModelBenchmarkResult.Config(modelID: models[index].id, artifact: "test", backend: "metal",
                        contextTokens: index == 2 ? 8192 : 16384, kvCache: "q8", parallelSlots: 2, draftPath: nil, mtp: false)
                    models[index].benchmark = ModelBenchmarkResult(timestamp: Date(), prefillTokPerSec: 300,
                        decodeTokPerSec: 50 + Double(index), rssGiB: 10, promptTokens: 30, predictedTokens: 10, config: config,
                        agentReadiness: .make(toolCallValid: true, editAdherence: false, jsonAdherence: true))
                }
            }
            return ModelPanel(route: .modelSettings(id), dashboard: Dashboard(models: models, busy: false) { actions.append($0) },
                guide: guide, focusLocalServices: false, catalog: catalog, workspace: nil, localChat: nil, historyChat: nil,
                settingsOrigin: nil, settings: guide.settings, changed: {}, notice: nil, banner: nil, back: {}, confirm: {},
                expanded: false, size: size, capsDirectory: root.appendingPathComponent("caps"),
                capsRestart: { _ in preconditionFailure("Unexpected restart") },
                applySettingsRestart: { settingsRestarts.append($0) },
                switchForBenchmark: { _, _ in preconditionFailure("No live worker") }, toggleSize: {}, resize: { _ in }, resizeCommit: {},
                presentFilePanel: { _, _ in }, webLocation: { _ in throw CancellationError() }, webFailure: { _ in },
                shareFolder: { _, _ in }, openActivity: {}, openHistory: {}, computerUse: computer, focusComputerUse: false,
                openComputerUse: { _ in preconditionFailure("Not a chat") },
                quickAsk: QuickAskDraft(), quickModel: nil, openQuickAsk: { preconditionFailure("Unexpected navigation") },
                quickCommand: { _ in preconditionFailure("Unexpected command") }, lastControlFailure: nil, review: { optimizationReview = $0 })
                .background(Color(nsColor: .windowBackgroundColor))
        }
        try ParallelSlotsPreference.write(2, id: "hub-metal", controlRoot: root)
        let host = NSHostingView(rootView: panel("hub-metal"))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        let ui = PanelControls(view: host)
        func replaceField(_ value: String) {
            guard let editor = window.firstResponder as? NSTextView, editor.isEditable else {
                preconditionFailure("Expected a focused text field")
            }
            editor.insertText(value, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        }
        host.rootView = panel("hub-vision", state: "ready", vision: true)
        await ui.expect("loaded serving vision model") { rows in
            let text = rows.joined()
            return text.contains("8K") && text.contains("Vision") && text.contains("Serving")
        }
        await ui.selectPopup("Serving", item: "Restart…")
        guard actions.count == 1, case .restart("hub-vision") = actions.last else {
            preconditionFailure("Serving menu did not request restart for this model")
        }
        actions.removeAll()
        await ui.press("Vision", actionLabel: true)
        await ui.expect("saved vision setting pending restart") { $0.joined().contains("Restart to apply") }
        precondition(!VisionPreference.enabled(id: "hub-vision", controlRoot: root) && settingsRestarts == ["hub-vision"])
        host.rootView = panel("hub-vision", state: "stopped")
        await ui.expect("stopped model with disabled vision") { !$0.joined().contains("Restart to apply") }
        await ui.press("Vision", actionLabel: true)
        await ui.expect("vision re-enabled without starting") { _ in VisionPreference.enabled(id: "hub-vision", controlRoot: root) }
        precondition(settingsRestarts == ["hub-vision"] && actions.isEmpty)
        settingsRestarts.removeAll()
        host.rootView = panel("hub-metal")
        await ui.expect("projector installation") { $0.joined().contains("matching vision projector") }
        await ui.press("Vision", actionLabel: true)
        await ui.press("Find a projector")
        guard actions.count == 1, case .addModel = actions.last, settingsRestarts.isEmpty else { preconditionFailure("Missing projector should offer setup, not restart") }
        actions.removeAll()
        let key = PanelModel.aliasKey("hub-metal")
        await ui.press("Fixture model")
        replaceField("Discard this")
        await ui.press("Cancel")
        precondition(UserDefaults.standard.string(forKey: key) == nil)
        await ui.press("Fixture model")
        replaceField("  Local Writer  ")
        await ui.press("Save", actionLabel: true)
        precondition(UserDefaults.standard.string(forKey: key) == "Local Writer")
        host.rootView = panel("hub-metal")
        await ui.press("Local Writer")
        await ui.press("Reset name")
        precondition(UserDefaults.standard.string(forKey: key) == nil && settingsRestarts.isEmpty && actions.isEmpty)
        host.rootView = panel("hub-metal", state: "stopped")
        await ui.expect("original model name restored") { $0.joined().contains("Fixture model") }
        await ui.press("Stopped", actionLabel: true)
        guard actions.count == 1, case .confirmStart("hub-metal") = actions[0] else {
            preconditionFailure("Start did not request confirmation for the selected model: \(actions)")
        }
        for state in ["stopped", "queued/loading"] {
            host.rootView = panel("hub-metal", state: state, launchPending: state == "stopped")
            await ui.expect("starting indicator for \(state)") { rows in
                let text = rows.joined(separator: " ")
                return (text.contains("Starting…") || text.contains("Starting...")) &&
                    !rows.contains("Chat") && (state != "stopped" || !rows.contains("Stop"))
            }
            await ui.press("Starting", actionLabel: true)
            precondition(actions.count == 1, "Starting submitted a duplicate action")
        }
        await ui.press("Stop", actionLabel: true)
        guard actions.count == 2, case .stop("hub-metal") = actions[1] else {
            preconditionFailure("Stop did not target the registered loading model: \(actions)")
        }
        host.rootView = panel("hub-metal")
        await ui.selectPopup("Sleeping", item: "Chat")
        guard actions.count == 3, case .chat(0) = actions[2] else {
            preconditionFailure("Chat did not open the verified model: \(actions)")
        }
        host.rootView = panel("hub-metal", state: "ready")
        await ui.selectPopup("Serving", item: "Stop…")
        guard actions.count == 4, case .stop("hub-metal") = actions[3] else {
            preconditionFailure("Serving badge did not request Stop for the selected model")
        }
        host.rootView = panel("hub-metal")
        await ui.expect("per-chat context and expanded controls") { rows in
            let text = rows.joined(separator: " ")
            return text.contains("16K") && text.contains("Parallel slots") && text.contains("Thinking budget") &&
                text.contains("Publisher") && !text.contains("Optimize for this Mac") && text.contains("KV cache") &&
                !text.contains("Next start") && text.contains("Advanced decoding") && !text.contains("Warm KV")
        }
        await ui.press("Advanced decoding")
        await ui.expect("expanded decoding options") { rows in
            let text = rows.joined()
            return text.contains("Warm KV") && text.contains("Speculative decoding")
        }
        await ui.press("Advanced decoding")
        await ui.expect("decoding collapsed without applying any defaults") { !$0.joined().contains("Warm KV") }
        precondition(settingsRestarts.isEmpty)
        await ui.selectPopup("16K", excluding: "context per chat", item: "24K")
        await ui.expect("header context chip applies") { _ in ContextPreference.read(id: "hub-metal", controlRoot: root) == .fixed(tokens: 24_576, kv: .q8) }
        precondition(settingsRestarts == ["hub-metal"])
        try ContextPreference.write(.auto, id: "hub-metal", controlRoot: root)
        settingsRestarts.removeAll()
        let repo = URL(string: "https://huggingface.co/owner/Fixture-GGUF/resolve/abc/Fixture-Q4_K_M.gguf")!
        host.rootView = panel("hub-metal", source: repo)
        await ui.selectPopup("Q4_K_M", item: "Browse quantizations…")
        guard case .addModelURL(repo) = actions.last else { preconditionFailure("Quantization chip did not browse its repository: \(actions)") }
        host.rootView = panel("hub-metal")
        await ui.expect("editable slots without disclosure") { $0.joined().contains("Parallel slots") && $0.joined().contains("16K") }
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileWriteUnknown) }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: output)
        guard host.bounds.size == size else { preconditionFailure("Settings resized the panel") }
        await ui.selectPopup("Auto (", excluding: "Recommended", item: "Custom…")
        await ui.expect("custom context edits do not restart until applied", scrolling: true) { $0.joined().contains("× 1,024 tokens") }
        precondition(settingsRestarts.isEmpty)
        await ui.press("Set window", actionLabel: true)
        await ui.expect("applied explicit context window") { _ in settingsRestarts == ["hub-metal"] }
        settingsRestarts.removeAll()
        await ui.selectPopup("64K", excluding: "context per chat", item: "24K")
        await ui.expect("immediate context apply without apply bar", scrolling: true) { rows in
            let text = rows.joined(separator: " ")
            return !text.contains("Restart to apply") && ContextPreference.read(id: "hub-metal", controlRoot: root) == .fixed(tokens: 24_576, kv: .q8)
        }
        precondition(settingsRestarts == ["hub-metal"], "expected immediate applySettingsRestart, got \(settingsRestarts)")
        await ui.expect("manual KV cache dropdown") { $0.joined().contains("Compact") }
        let precision = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: precision)
        try precision.representation(using: .png, properties: [:])!.write(to: output.appendingPathExtension("kv.png"))
        for (current, next) in [("Compact", KVCacheQuantization.f16), ("Full", .q4), ("Ultra", .q8)] {
            await ui.selectPopup(current, item: next.label)
            await ui.expect("KV dropdown preserves context for \(next.shortLabel)") { _ in
                ContextPreference.read(id: "hub-metal", controlRoot: root) == .fixed(tokens: 24_576, kv: next)
            }
        }
        precondition(settingsRestarts == Array(repeating: "hub-metal", count: 4))
        try ContextPreference.write(.auto, id: "hub-metal", controlRoot: root)
        settingsRestarts.removeAll()

        try ContextPreference.write(.fixed(tokens: 32_768, kv: .q8), id: "hub-blocked", controlRoot: root)
        host.rootView = panel("hub-blocked")
        await ui.expect("blocked preview without stale pool") { rows in
            let text = rows.joined(separator: " ")
            return text.contains("Profile cannot fit") && ui.pillRegion("Context window:") == nil
        }
        await ui.press("Reset to Auto")
        await ui.expect("refreshed profile after resetting context") { $0.joined().contains("8K") && !$0.joined().contains("Profile cannot fit") }
        precondition(ContextPreference.read(id: "hub-blocked", controlRoot: root) == .auto)
        precondition(settingsRestarts == ["hub-blocked"], "expected restart after resetting context, got \(settingsRestarts)")
        precondition(ParallelSlotsPreference.read(id: "hub-metal", controlRoot: root) == 2)
        settingsRestarts.removeAll()

        host.rootView = panel("hub-metal", state: "stopped")
        await ui.expect("stopped model preview", scrolling: true) { rows in
            let text = rows.joined(separator: " ")
            return text.contains("16K") && text.contains("Context window") && !text.contains("Changes restart")
        }
        await ui.selectPopup("Auto (", excluding: "Recommended", item: "32K")
        await ui.expect("stopped model saves immediately without restart", scrolling: true) { _ in
            ContextPreference.read(id: "hub-metal", controlRoot: root) == .fixed(tokens: 32_768, kv: .q8)
        }
        precondition(settingsRestarts.isEmpty, "stopped model must not restart on context change")
        try ContextPreference.write(.auto, id: "hub-metal", controlRoot: root)

        try DraftModelPreference.write("hub-removed", id: "hub-draft", controlRoot: root)
        try SpeculativePreference.write(.dflash2Code, id: "hub-draft", controlRoot: root)
        try ParallelSlotsPreference.write(2, id: "hub-draft", controlRoot: root)
        host.rootView = panel("hub-draft")
        await ui.expect("invalid draft diagnosis", scrolling: true) { rows in
            let text = rows.joined()
            return text.contains("Choose another draft") && !text.contains("Speculative decoding")
        }
        await ui.press("Reset speculative decoding")
        await ui.expect("recovered draft profile") { $0.joined().contains("8K") && !$0.joined().contains("Choose another draft") }
        precondition(DraftModelPreference.read(id: "hub-draft", controlRoot: root) == nil)
        precondition(SpeculativePreference.read(id: "hub-draft", controlRoot: root) == .auto)
        precondition(ParallelSlotsPreference.read(id: "hub-draft", controlRoot: root) == 2)
        precondition(settingsRestarts == ["hub-draft"], "expected immediate restart on draft reset, got \(settingsRestarts)")
        await ui.press("Advanced decoding")
        await ui.press("Use performance defaults")
        await ui.expect("restored performance defaults") { _ in ParallelSlotsPreference.saved(id: "hub-draft", controlRoot: root) == nil }
        precondition(settingsRestarts == ["hub-draft", "hub-draft"])

        let budgetFile = root.appendingPathComponent("splash-budget")
        try "88\n".write(to: budgetFile, atomically: true, encoding: .utf8)
        let llamaContext = ContextPreference.fixed(tokens: 32_768, kv: .q4)
        try ContextPreference.write(llamaContext, id: "hub-splash", controlRoot: root)
        try ParallelSlotsPreference.write(2, id: "hub-splash", controlRoot: root)
        settingsRestarts.removeAll()
        for id in ["hub-splash", "hub-mlx"] {
            host.rootView = panel(id, mlx: id == "hub-mlx")
            // Explicit 2 stays fixed even when there is room to rotate.
            await ui.expect("backend controls") { rows in
                let text = rows.joined(separator: " ")
                return text.contains("Sampling preset") && text.contains(id == "hub-splash" ? "2 slots" : "MLX")
            }
            if id == "hub-splash" {
                await ui.selectPopup("Splash", item: "Auto")
                precondition(optimizationReview?.button == "Optimize" && settingsRestarts.isEmpty)
                try SplashPreference.saveWinner(llama: true, artifact: "first", id: id, controlRoot: root)
                precondition(SplashPreference.measuredLlama(id: id, controlRoot: root, artifact: "first"))
                precondition(!SplashPreference.measuredLlama(id: id, controlRoot: root, artifact: "changed"))
                try SplashPreference.saveWinner(llama: false, artifact: "first", id: id, controlRoot: root)
                precondition(!SplashPreference.measuredLlama(id: id, controlRoot: root, artifact: "first"))
                await ui.selectPopup("Splash", item: "Splash")
                await ui.expect("backend chip updates the inference row") { _ in SplashPreference.read(id: id, controlRoot: root) == .splash }
                precondition(settingsRestarts.isEmpty)
                await ui.selectPopup("64K", excluding: "context per chat", item: "8K · 25 GiB")
                await ui.expect("Splash chip applies") { _ in SplashContextPreference.read(id: id, controlRoot: root) == 8192 }
                precondition(settingsRestarts == [id])
                await ui.selectPopup("8K", excluding: "context per chat", item: "Auto (64K) · 27 GiB")
                await ui.expect("Splash chip restores Automatic", scrolling: true) { rows in
                    SplashContextPreference.read(id: id, controlRoot: root) == nil && rows.joined().contains("Auto (64K)")
                }
                precondition(settingsRestarts == [id, id])
                settingsRestarts.removeAll()
            }
            await ui.expect("backend-appropriate inference rows", scrolling: true) { rows in
                let text = rows.joined(separator: " ")
                return text.contains("Context window") && text.contains("Sampling preset") &&
                    text.contains("Parallel slots") == (id == "hub-splash") && !text.contains("Thinking budget") && !text.contains("Speculative decoding")
            }
            await ui.expect("sampling applies to every backend", scrolling: true) { $0.joined().contains("Sampling preset") }
            if id == "hub-splash" {
                // Slots are a Splash setting too: each choice shows its reservation, and a saved one restarts the model.
                await ui.selectPopup("2 slots", excluding: "KV", item: "4 slots · 27 GiB")
                await ui.expect("saved Splash slots", scrolling: true) { rows in
                    ParallelSlotsPreference.read(id: id, controlRoot: root, splash: true) == 4 && rows.joined().contains("4 slots")
                }
                await ui.selectPopup("4 slots", excluding: "KV", item: "Auto · 8 slots · 36 GiB")
                await ui.expect("automatic Splash rotation", scrolling: true) { rows in
                    let text = rows.joined(separator: " ")
                    return ParallelSlotsPreference.saved(id: id, controlRoot: root) == nil &&
                        text.contains("8 slots") && text.contains("Auto")
                }
                await ui.selectPopup("8 slots", excluding: "KV", item: "2 slots · 27 GiB")
                await ui.expect("explicit two-slot Splash override", scrolling: true) { rows in
                    let text = rows.joined(separator: " ")
                    return ParallelSlotsPreference.saved(id: id, controlRoot: root) == 2 &&
                        text.contains("2 slots") && !text.contains("8 slots")
                }
                await ui.selectPopup("2 slots", excluding: "KV", item: "Auto · 8 slots · 36 GiB")
                await ui.expect("restored automatic Splash slots", scrolling: true) { rows in
                    ParallelSlotsPreference.saved(id: id, controlRoot: root) == nil && rows.joined().contains("8 slots")
                }
                precondition(settingsRestarts == [id, id, id, id])
                settingsRestarts.removeAll()
                // The selected 512K fits with rotation until the next budget refresh.
                try "25\n".write(to: budgetFile, atomically: true, encoding: .utf8)
                await ui.selectPopup("Auto (", item: "512K · 45 GiB")
                await ui.expect("saved Splash window after budget change", scrolling: true) { rows in
                    let text = rows.joined(separator: " ")
                    return text.contains("512K") && text.contains("2 slots") && text.contains("Saved context exceeds")
                }
                precondition(settingsRestarts == [id] && SplashContextPreference.read(id: id, controlRoot: root) == 524_288)
                await ui.expect("over-budget Splash context recovery", scrolling: true) { $0.joined().contains("Saved context exceeds") }
                guard let context = ui.pillRegion("Context window: \(524_288.formatted()) tokens per chat"),
                      context.bounds.width < 75 else { preconditionFailure("Missing compact 512K pill or context tooltip") }
                await ui.selectPopup("512K", excluding: "context per chat", item: "256K · 30 GiB · over budget")
                precondition(settingsRestarts == [id] && SplashContextPreference.read(id: id, controlRoot: root) == 262_144)
                await ui.selectPopup("256K", excluding: "context per chat", item: "Auto (8K) · 25 GiB")
                await ui.expect("restored automatic Splash profile", scrolling: true) { rows in
                    let text = rows.joined(separator: " ")
                    return text.contains("Auto (8K)") && text.contains("2 slots") && !text.contains("Saved context exceeds")
                }
                precondition(settingsRestarts == [id, id] && SplashContextPreference.read(id: id, controlRoot: root) == nil)
                // A fixed choice must save even when Auto currently resolves to the same count.
                await ui.selectPopup("2 slots", excluding: "KV", item: "2 slots · 25 GiB")
                await ui.expect("fixed slots under memory pressure", scrolling: true) { rows in
                    ParallelSlotsPreference.saved(id: id, controlRoot: root) == 2 && rows.joined().contains("2 slots")
                }
                await ui.selectPopup("2 slots", excluding: "KV", item: "Auto · 2 slots · 25 GiB")
                await ui.expect("cleared slot override under memory pressure", scrolling: true) { rows in
                    ParallelSlotsPreference.saved(id: id, controlRoot: root) == nil && rows.joined().contains("2 slots")
                }
                precondition(ContextPreference.read(id: id, controlRoot: root) == llamaContext)
            }
        }
        host.rootView = panel("hub-metal", measured: true)
        // Wait for the Metal profile to replace the Splash rows above the benchmark.
        await ui.expect("loaded Metal profile", scrolling: true) { rows in
            let text = rows.joined()
            return text.contains("Advanced decoding") && text.contains("Thinking budget")
        }
        await ui.expect("collapsed benchmark", scrolling: true) { rows in
            let text = rows.joined()
            return text.contains("Benchmark") && text.contains("50 tok/s") && !text.contains("Strict JSON")
        }
        await ui.press("Restart", actionLabel: true, trailingSwitch: true)
        guard case .stop("hub-metal") = actions.last else { preconditionFailure("Serving switch did not request Stop") }
        await ui.press("Restart", actionLabel: true)
        guard case .restart("hub-metal") = actions.last else { preconditionFailure("Server restart targeted the wrong worker") }
        await ui.press("127.0.0.1")
        guard case .copy(0) = actions.last else { preconditionFailure("Clicking the URL did not request a copy") }
        actions.removeAll()
        func expectCleanPort() async {
            await ui.expect("no pending port actions") { rows in
                let text = rows.joined()
                return text.contains("Auto port") && !text.contains("Cancel") && !text.contains("Apply")
            }
        }
        await ui.press("Auto port")
        await expectCleanPort()
        replaceField("54321")
        await ui.expect("pending port change") { $0.joined().contains("Apply") }
        replaceField("")
        await expectCleanPort()
        replaceField("48001")
        for width: CGFloat in [320, 840, 450] {
            size.width = width
            host.rootView = panel("hub-metal", measured: true)
            window.setContentSize(size)
            try await Task.sleep(for: .milliseconds(300))
            await ui.expect("server at \(width)", scrolling: true) { $0.joined().contains("Benchmark") }
            let shot = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: shot)
            try shot.representation(using: .png, properties: [:])!.write(to: output.appendingPathExtension("port-\(Int(width)).png"))
            ui.requireRow("Auto port", value: "48001")
            if width >= 450 {
                ui.requireRow("Auto port", value: "Cancel")
                ui.requireRow("Auto port", value: "Apply")
            }
        }
        await ui.press("Cancel", actionLabel: true)
        await expectCleanPort()
        precondition(actions.isEmpty, "Cancel should not touch the running model")
        await ui.press("Auto port")
        replaceField("65536")
        guard let field = window.firstResponder as? NSTextView else { preconditionFailure("Port field not focused") }
        try await Task.sleep(for: .milliseconds(120))
        field.insertNewline(nil)
        precondition(actions.isEmpty, "Invalid port submitted")
        await ui.press("65536")
        replaceField("54321")
        await ui.expect("edited port") { $0.joined().contains("54321") }
        await ui.press("Apply", actionLabel: true)
        guard actions.count == 1, case .setPort("hub-metal", 54321) = actions.last else { preconditionFailure("Fixed port was not applied") }
        await expectCleanPort()
        host.rootView = panel("hub-metal", measured: true, portMode: "54321")
        await ui.expect("saved manual port") { $0.joined().contains("54321") }
        await expectCleanPort()
        await ui.press("54321")
        replaceField("12345")
        await ui.expect("edited fixed port") { $0.joined().contains("Cancel") }
        replaceField("54321")
        await expectCleanPort()
        await ui.press("Auto port")
        guard actions.count == 2, case .setPort("hub-metal", nil) = actions.last else { preconditionFailure("Automatic port not restored") }
        host.rootView = panel("hub-metal", state: "stopped", measured: true)
        await ui.expect("stopped server row", scrolling: true) { $0.joined().contains("Server stopped") }
        await ui.press("Server stopped", trailingSwitch: true)
        guard case .confirmStart("hub-metal") = actions.last else { preconditionFailure("Stopped switch bypassed Start review") }
        host.rootView = panel("hub-metal", measured: true)
        await ui.expect("returned to benchmark", scrolling: true) { $0.joined().contains("Benchmark") }
        await ui.press("Benchmark")
        await ui.expect("expanded benchmark quality and rank", scrolling: true) { rows in
            let text = rows.joined()
            return text.contains("Strict JSON") && text.contains("2 of 2") && text.contains("Compare")
        }
        await ui.press("Compare")
        await ui.expect("only same-context comparisons", scrolling: true) { rows in
            let text = rows.joined()
            return text.contains("Matching context") && text.contains("51 tok/s") && !text.contains("Different context")
        }
        let comparison = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: comparison)
        try comparison.representation(using: .png, properties: [:])!.write(to: output.appendingPathExtension("comparison.png"))

        let chat = ChatSession(port: 48000, modelID: "hub-metal", modelName: "Fixture model", mode: .general)
        let computer = ComputerUse(chat: chat, supportsSchema: true, permission: { $0 == .accessibility }, inspect: { _, screenshot in
            precondition(!screenshot)
            return ComputerWindow(title: "Albums", controls: [.init(role: "Button", label: "Play", action: .press)],
                                  jpeg: nil, perform: { _, _ in preconditionFailure("Preview must not act") })
        })
        host.rootView = panel("hub-metal", computer: computer)
        await ui.expect("authorized inline inspection", scrolling: true) { rows in
            let text = rows.joined()
            return text.contains("Computer Use") && text.contains("Choose an app") && text.contains("Inspect")
        }
        ui.requireRow("Computer Use", value: "Manage")
        computer.select(.current)
        await ui.press("Inspect", actionLabel: true)
        await ui.expect("preview and task controls", scrolling: true) { rows in
            let text = rows.joined()
            return text.contains("Albums") && text.contains("Get guidance")
        }
        await ui.press("Act", actionLabel: true)
        await ui.expect("review mode") { $0.joined().contains("Propose step") }
        let task = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: task)
        try task.representation(using: .png, properties: [:])!.write(to: output.appendingPathExtension("computer.png"))
        await ui.press("Discard")
        precondition(computer.window == nil && chat.entries.isEmpty)
    }
}
#endif
