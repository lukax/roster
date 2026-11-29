import AppKit
import SwiftUI
import Vision
import WebKit

@MainActor private var inspecting = false
@MainActor let panelTestPasteboard = NSPasteboard.withUniqueName()
@MainActor private var openedForTest = false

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

    func expect(_ description: String, _ matches: ([String]) -> Bool) async {
        var text: [String] = []
        for _ in 0..<15 {
            text = lines().map(\.string)
            if matches(text) { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        print("Missing \(description). Panel contents: \(text)"); exit(1)
    }

    func press(_ title: String) async {
        var text: [String] = []
        for _ in 0..<15 {
            let hits = lines()
            for line in hits {
                guard let range = line.string.range(of: title, options: .caseInsensitive),
                      let box = try? line.boundingBox(for: range)?.boundingBox, let window = view.window else { continue }
                let point = view.convert(NSPoint(x: view.bounds.width * box.midX,
                    y: view.bounds.height * (view.isFlipped ? 1 - box.midY : box.midY)), to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                    NSApp.postEvent(event, atStart: false)
                }
                try? await Task.sleep(for: .milliseconds(150))
                return
            }
            text = hits.map(\.string)
            try? await Task.sleep(for: .milliseconds(100))
        }
        print("Could not click \(title). Panel contents: \(text)"); exit(1)
    }

    func scrollToLastRow() {
        func scrollView(in parent: NSView) -> NSScrollView? {
            if let scroll = parent as? NSScrollView { return scroll }
            for child in parent.subviews {
                if let scroll = scrollView(in: child) { return scroll }
            }
            return nil
        }
        if let document = scrollView(in: view)?.documentView {
            let bounds = document.bounds
            document.scrollToVisible(NSRect(x: bounds.midX, y: document.isFlipped ? bounds.maxY - 1 : bounds.minY, width: 1, height: 1))
        }
    }

    func memory(expanded: Bool) async {
        await expect(expanded ? "inline budget editor" : "collapsed memory row") { rows in
            rows.contains { $0.contains("GPU memory budget") } &&
                rows.contains { $0.contains("Proposed budget") } == expanded
        }
    }
}

@MainActor func checkStatusItem(_ button: NSStatusBarButton, panel: NSPopover) {
    guard !inspecting, button.window != nil, button.toolTip != "Checking model readiness" else { return }
    inspecting = true
    Task { @MainActor in
        panel.behavior = .applicationDefined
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
        // Automation is not a mouse click. Keep the popover open when the invoking terminal takes focus.
        panel.behavior = .applicationDefined; openPanel(); return
    }
    if ProcessInfo.processInfo.environment["PANEL_TEST_TOOLS"] == "1" {
        guard !inspecting, panel.isShown, host.view.window?.isVisible == true else { return }
        inspecting = true
        dashboard.act(.settings)
        host.rootView.guide.tools()
        Task { @MainActor in
            do {
                var text = ""
                for _ in 0..<20 {
                    try await Task.sleep(for: .milliseconds(250))
                    let view = host.view, bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let request = VNRecognizeTextRequest()
                    try VNImageRequestHandler(cgImage: bitmap.cgImage!).perform([request])
                    text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
                    if text.contains("Installation verified"), text.contains("embedded Web UI") {
                        print("Verified bundled tools screen:\\n\(text)"); exit(0)
                    }
                }
                print("Missing tool status or versions: \(text)"); exit(1)
            } catch { print(error); exit(1) }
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
                try visible("Settings")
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
        guard !inspecting, panel.isShown, host.view.window?.isVisible == true,
              label != "Checking model readiness" || !dashboard.models.isEmpty else { return }
        inspecting = true
        Task { @MainActor in
            let ui = PanelControls(view: host.view)
            if host.rootView.route == .dashboard, let index = dashboard.models.firstIndex(where: { $0.running }) {
                dashboard.act(.chat(index))
            }
            if case .chat = host.rootView.route {
                // The header actions are icon-only. Check the visible navigation
                // anchor and that the Activity button isn't rendered in the footer.
                await ui.expect("chat without Activity footer") { rows in
                    rows.contains { $0.contains("Back") } && !rows.contains { $0.contains("Activity") }
                }
            }
            if host.rootView.route != .dashboard { await ui.press("Back") }
            await ui.expect("library without exposed Stop, Restart or Why? buttons") { rows in
                rows.contains { $0.contains("Model library") } && !rows.contains { ["Stop", "Restart", "Why?"].contains($0) }
            }
            await ui.press("Settings")
            await ui.memory(expanded: false)
            await ui.press("Dependencies")
            await ui.press("Details and troubleshooting")
            await ui.expect("startup dependency checklist") { rows in
                rows.contains { $0.contains("Installation verified") } && rows.contains { $0.contains("Troubleshoot with a provider") }
            }
            await ui.press("Troubleshoot with a provider")
            await ui.press("Preview diagnostic")
            await ui.expect("unsent diagnostic preview") { $0.contains { $0.contains("Exactly what will be sent") } }
            await ui.press("Back")
            await ui.expect("Local services rows without details") { rows in
                rows.contains { $0.contains("Local services") } && rows.contains { $0.contains("Menu bar app") }
                    && !rows.contains { $0.contains("Right-click") || $0.contains("Quit Local Models") }
            }
            await ui.press("Menu bar app")
            await ui.expect("expanded menu bar service") { $0.contains { $0.contains("Right-click") } }
            await ui.press("Menu bar app")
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
            let tiers: [(Double, Double, String?)] = [
                (8, 5.4, "bartowski/SmolLM2-360M-Instruct-GGUF"), (8, 6, "bartowski/SmolLM2-1.7B-Instruct-GGUF"),
                (16, 10, "bartowski/Qwen2.5-3B-Instruct-GGUF"), (24, 16, "unsloth/Qwen3-8B-GGUF"),
                (32, 24, "unsloth/Qwen3-14B-GGUF"), (48, 32, "qwen"), (64, 48, "qwen"), (128, 96, "qwen"),
                (192, 144, "qwen"), (512, 384, "qwen"), (128, 6, "bartowski/SmolLM2-1.7B-Instruct-GGUF"), (8, 4, nil)
            ]
            for (ram, gpu, expected) in tiers {
                guard RecommendedModels.bestDefault(physicalGiB: ram, gpuGiB: gpu).id == expected else {
                    print("Unexpected recommendation for \(ram) GiB RAM / \(gpu) GiB GPU"); exit(1)
                }
            }
            await ui.press("Add model")
            await ui.expect("catalog recommendations") { rows in
                rows.contains { $0.contains("Recommended models") } && rows.contains { $0.contains("Model budget") } &&
                    !rows.contains { $0.contains("Starter models") || $0.contains("Browse catalog") }
            }
            print("Verified inline Settings editor, live Activity readings and model catalog.")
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
            }
            let stopped = await until(20) { row()?.stopped == true && !host.rootView.dashboard.busy }
            print("Native reply: \(reply); stopped: \(stopped)")
            exit(reply.range(of: #"\b43\b"#, options: .regularExpression) != nil && stopped ? 0 : 1)
        }
        return
    }
    guard !inspecting, panel.isShown, let window = host.view.window, window.isVisible,
          let ready = dashboard.models.first(where: { $0.id == expectedID && $0.running && $0.port == expectedPort }), label == "Serving " + ready.name else { return }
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
                host.rootView.guide.login(); verify(.login); try capture(".login.png"); host.rootView.back()
                host.rootView.guide.capabilities(); verify(.capabilities); try capture(".capabilities.png"); host.rootView.back()
                host.rootView.back(); dashboard.act(.addModel); verify(.catalog); try capture(".catalog.png")
                let catalog = host.rootView.catalog
                catalog.query = "ggml-org/models-moved"; catalog.search()
                for _ in 0..<100 where catalog.revision == nil && catalog.fileError == nil {
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard let file = catalog.revision?.files.first(where: { $0.path == "tinyllamas/stories260K.gguf" }) else {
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
            let models = [PanelModel(id: "a", name: "Model A", state: "ready", port: 8001),
                          PanelModel(id: "b", name: "Model B", state: "ready", port: 8002)]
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
                      let word = line.string.range(of: #"\bChat\b"#, options: .regularExpression),
                      let box = try line.boundingBox(for: word)?.boundingBox else { return nil }
                let y = view.isFlipped ? 1 - box.midY : box.midY
                return view.convert(NSPoint(x: box.midX * view.bounds.width, y: y * view.bounds.height), to: nil)
            }.sorted { $0.y > $1.y }
            require(hits.count == models.count, "expected two visible Chat buttons: \(request.results?.compactMap { $0.topCandidates(1).first?.string } ?? [])")
            for (index, point) in hits.enumerated() {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let click = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                    NSApp.postEvent(click, atStart: false)
                }
                for _ in 0..<50 where selected.count <= index { try await Task.sleep(for: .milliseconds(10)) }
            }
            require(selected == ["a", "b"], "Chat buttons targeted the wrong model: \(selected)")
            print("Verified native Chat buttons for two ready rows.")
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
                require(host.rootView.notice?.action == nil && host.rootView.notice != nil, "blocked model offered a launch")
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
            let until = ContinuousClock.now.advanced(by: .seconds(20))
            while chat.status != nil && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(50)) }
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
            let reviewDeadline = ContinuousClock.now.advanced(by: .seconds(18))
            while chat.pendingFile == nil && chat.status != nil && ContinuousClock.now < reviewDeadline { try await Task.sleep(for: .milliseconds(50)) }
            let outputFile = fixture.appendingPathComponent("receipt.txt")
            guard let proposed = chat.pendingFile, proposed.name == "receipt.txt", proposed.content.localizedCaseInsensitiveContains(receipt)
            else { require(false, "missing live file proposal: \(chat.entries.map(\.text))"); return }
            require(!FileManager.default.fileExists(atPath: outputFile.path), "file created before approval")
            try capture(".file-review.png")
            chat.decideFile(id: proposed.id, allow: true)
            let saveDeadline = ContinuousClock.now.advanced(by: .seconds(12))
            while chat.status != nil && ContinuousClock.now < saveDeadline { try await Task.sleep(for: .milliseconds(50)) }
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
            let catalog = host.rootView.catalog; catalog.query = "ggml-org/models-moved"; catalog.search()
            for _ in 0..<160 where catalog.revision == nil && catalog.fileError == nil { try await Task.sleep(for: .milliseconds(50)) }
            require(catalog.revision?.files.contains { $0.path == "tinyllamas/stories260K.gguf" } == true, "embedded catalog lookup failed")
            if let file = catalog.revision?.files.first(where: { $0.path == "tinyllamas/stories260K.gguf" }) {
                catalog.set(file, selected: true); catalog.confirming = true
                host.rootView.back(); require(!catalog.confirming && catalog.chosen.contains(file.path), "Back discarded the installation selection")
            }
            try capture(".catalog.png"); host.rootView.back(); verify(.catalog); require(catalog.repo == nil, "Back did not return to results")
            host.rootView.back(); verify(.dashboard); dashboard.act(.settings); verify(.settings)
            host.rootView.guide.login(); verify(.login); host.rootView.back(); verify(.settings); host.rootView.back(); verify(.dashboard)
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
            let deadline = ContinuousClock.now.advanced(by: .seconds(18))
            while conversation.status != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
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
