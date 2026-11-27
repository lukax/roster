import AppKit
import SwiftUI
import WebKit

@MainActor private var inspecting = false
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
    guard !inspecting, content.route == .dashboard, panel.isShown, let window = host.view.window, window.isVisible,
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
        @MainActor func webView(_ v: NSView) -> WKWebView? { if let web = v as? WKWebView { return web }; return v.subviews.lazy.compactMap { webView($0) }.first }
        do {
            verify(.dashboard); try capture("")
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
            try "folder grant verified".write(to: fixture.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
            chat.browse(fixture); chat.finishBrowsing(grant: true)
            let scoped = try chat.folder?.read("note.txt")
            require(scoped?.contains("folder grant verified") == true, "inline approval did not grant access")
            chat.revoke(); require(chat.folder == nil, "revocation failed")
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
            let firstOpen = ContinuousClock.now
            dashboard.act(.chat(index)); verify(.chat(id: expectedID, name: ready.name, port: expectedPort))
            var pageReady = false
            for _ in 0..<140 {
                if let web = webView(host.view), web.url?.port == expectedPort, !web.isLoading,
                   let text = try? await web.evaluateJavaScript("document.body.innerText") as? String, !text.isEmpty { pageReady = true; break }
                try await Task.sleep(for: .milliseconds(50))
            }
            require(pageReady, "browser chat did not render from the live endpoint")
            let firstTime = firstOpen.duration(to: .now)
            let original = webView(host.view)!
            if host.rootView.expanded { host.rootView.toggleSize() }
            let compact = panel.contentSize
            let origin = try await original.evaluateJavaScript("performance.timeOrigin") as! Double
            host.rootView.back(); verify(.dashboard)
            let reopen = ContinuousClock.now
            dashboard.act(.chat(index)); host.view.layoutSubtreeIfNeeded()
            for _ in 0..<100 where webView(host.view) == nil { try await Task.sleep(for: .milliseconds(5)) }
            guard let reused = webView(host.view), reused === original else { require(false, "chat recreated the browser on Back"); return }
            let samePage = try await reused.evaluateJavaScript("performance.timeOrigin") as? Double
            let visible = try await reused.evaluateJavaScript("document.body.innerText") as? String
            require(samePage == origin && !(visible ?? "").isEmpty && !reused.isLoading, "chat reloaded the document")
            print("Open to readable chat: first \(firstTime); reopen \(reopen.duration(to: .now)) without reloading.")
            host.rootView.toggleSize()
            try await Task.sleep(for: .milliseconds(300))
            host.view.layoutSubtreeIfNeeded()
            verify(.chat(id: expectedID, name: ready.name, port: expectedPort))
            let large = panel.contentSize
            require(large.width > compact.width && large.height >= compact.height && reused.bounds.width > compact.width, "chat viewport did not expand")
            let paint = "getComputedStyle(document.body).backgroundColor"
            let canvas = try await reused.evaluateJavaScript(paint) as! String
            let opacity = try await reused.evaluateJavaScript("getComputedStyle(document.body).opacity") as? String
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            require(canvas.hasPrefix("rgba(") == !reduced && opacity == "1", "unexpected canvas or chat opacity: \(canvas), \(opacity ?? "nil")")
            try capture(".expanded-chat.png")
            let session = host.rootView.webChat!
            session.setReducedTransparency(!reduced)
            let alternate = try await reused.evaluateJavaScript(paint) as! String
            require(alternate.hasPrefix("rgba(") == reduced, "switching Reduce Transparency did not change the live canvas")
            session.setReducedTransparency(reduced)
            host.rootView.toggleSize()
            try await Task.sleep(for: .milliseconds(250))
            require(panel.contentSize == compact && webView(host.view) === original, "Restore changed the chat or failed to restore its size")
            let restored = try await original.evaluateJavaScript("performance.timeOrigin") as? Double
            require(restored == origin, "resizing reloaded the conversation")
            print("Expanded and restored chat in place: \(compact) → \(large); canvas \(canvas).")
            host.rootView.back(); verify(.dashboard)
            print("One popover verified: \(label); workspace, folder navigation, catalog, preferences, log, live web chat and Back.")
            exit(0)
        } catch { print(error); exit(1) }
    }
}
