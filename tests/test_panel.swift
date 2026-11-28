import AppKit
import SwiftUI
import Vision

@MainActor private var inspecting = false
@MainActor let panelTestPasteboard = NSPasteboard.withUniqueName()
@MainActor private var openedForTest = false

// Compiled into a temporary copy of the app with -D PANEL_TEST. Does not mutate server jobs.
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
        @MainActor func checkReadyRows() async throws {
            // Exercise two native ready rows without starting another memory-intensive server.
            let models = [PanelModel(id: "a", name: "Model A", state: "ready", port: 8001),
                          PanelModel(id: "b", name: "Model B", state: "ready", port: 8002)]
            var selected: [String] = []
            let view = NSHostingView(rootView: Dashboard(models: models, busy: false, settings: dashboard.settings) { action in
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
            dashboard.act(.settings); verify(.settings); try capture(".settings.png"); host.rootView.guide.browse(); verify(.catalog)
            let catalog = host.rootView.catalog; catalog.query = "ggml-org/models-moved"; catalog.search()
            for _ in 0..<160 where catalog.revision == nil && catalog.fileError == nil { try await Task.sleep(for: .milliseconds(50)) }
            require(catalog.revision?.files.contains { $0.path == "tinyllamas/stories260K.gguf" } == true, "embedded catalog lookup failed")
            if let file = catalog.revision?.files.first(where: { $0.path == "tinyllamas/stories260K.gguf" }) {
                catalog.set(file, selected: true); catalog.confirming = true
                host.rootView.back(); require(!catalog.confirming && catalog.chosen.contains(file.path), "Back discarded the installation selection")
            }
            try capture(".catalog.png"); host.rootView.back(); verify(.catalog); require(catalog.repo == nil, "Back did not return to results")
            host.rootView.back(); verify(.settings)
            host.rootView.guide.login(); verify(.login); host.rootView.back(); verify(.settings); host.rootView.back(); verify(.dashboard)
            dashboard.act(.memory); verify(.memory); host.rootView.back()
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
