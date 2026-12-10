import AppKit
import WebKit

@MainActor func checkWebChat(_ url: URL, session: ChatSession, host: NSView, capture: URL) async throws {
    struct Failure: LocalizedError { let errorDescription: String?; init(_ text: String) { errorDescription = text } }
    guard let nativeAnswer = session.entries.last, let token = url.fragment else { throw Failure("No native conversation to continue") }
    let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
    let page = WKWebView(frame: host.bounds, configuration: config)
    host.addSubview(page); defer { page.removeFromSuperview() }
    page.load(URLRequest(url: url))
    func containsAnswer(_ entry: ChatEntry, formatted: Bool) async throws {
        // WebChat.html polls every 12s when document.hidden (e.g. occluded test window).
        let end = ContinuousClock.now.advanced(by: .seconds(15))
        repeat {
            let ready = try? await page.callAsyncJavaScript("""
                const row = document.querySelector(`#transcript [data-id="${id}"]`);
                return row?.textContent.toLowerCase().includes('glacier') === true &&
                    (!formatted || (row.querySelector('h2') !== null && row.querySelector('pre code') !== null));
                """, arguments: ["id": entry.id.uuidString, "formatted": formatted], in: nil, contentWorld: .page)
            if ready as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < end
        throw Failure("Shared web transcript did not render the native answer; page: \((try? await page.evaluateJavaScript("document.body.innerText")) ?? "unavailable")")
    }
    try await containsAnswer(nativeAnswer, formatted: true)
    let message = "What word was inside the code block you just wrote? Reply with that one word."
    let draft = session.draft, count = session.entries.count
    _ = try await page.callAsyncJavaScript("""
        const field = document.querySelector('#message'); field.value = text;
        field.dispatchEvent(new Event('input', {bubbles:true})); document.querySelector('#composer').requestSubmit();
        """, arguments: ["text": message], in: nil, contentWorld: .page)
    let end = ContinuousClock.now.advanced(by: .seconds(18))
    while (session.entries.count < count + 2 || session.status != nil) && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(50)) }
    guard session.entries.count == count + 2, session.entries[count].text == message, let followup = session.entries.last,
          followup.kind == .assistant, followup.text.lowercased().contains("glacier"), session.draft == draft else {
        let visible = try? await page.evaluateJavaScript("document.body.innerText")
        throw Failure("Browser continuation failed. Native entries: \(session.entries.map(\.text)); browser: \(visible ?? "unavailable")")
    }
    try await containsAnswer(followup, formatted: false)
    let image = try await page.takeSnapshot(configuration: nil)
    if let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) { try png.write(to: capture) }
    let base = URL(string: "http://127.0.0.1:\(url.port!)/")!
    func status(_ path: String, method: String = "GET", origin: String? = nil, bearer: String? = nil) async throws -> Int {
        var req = URLRequest(url: base.appendingPathComponent(path)); req.httpMethod = method
        req.setValue("Bearer " + (bearer ?? token), forHTTPHeaderField: "Authorization")
        if let origin { req.setValue(origin, forHTTPHeaderField: "Origin") }
        if method == "POST" { req.setValue("application/json", forHTTPHeaderField: "Content-Type"); req.httpBody = Data("{}".utf8) }
        return (try await URLSession.shared.data(for: req).1 as! HTTPURLResponse).statusCode
    }
    guard try await status("state", bearer: UUID().uuidString) >= 400,
          try await status("stop", method: "POST", origin: "https://example.org") >= 400 else { throw Failure("Unauthorized browser request accepted") }
    // A short list can finish before llama.cpp emits its first cumulative timings.
    // Ask for more than the 1536-token response budget; clear as soon as the browser shows metrics.
    guard session.sendMessage("Write a field guide to 200 distinct animals. Number each entry and give two complete sentences about its habitat and diet. Begin immediately and keep going without summarizing.") else { throw Failure("Could not start telemetry check") }
    let deadline = ContinuousClock.now.advanced(by: .seconds(90))
    var displayed = ""
    repeat {
        displayed = try await page.evaluateJavaScript("document.querySelector('#status').textContent") as? String ?? ""
        if displayed.contains("tokens · "), displayed.contains("tok/s") { break }
        try await Task.sleep(for: .milliseconds(50))
    } while session.status != nil && ContinuousClock.now < deadline
    guard displayed.contains("tok/s") else { throw Failure("Browser did not show live generation metrics: \(displayed)") }
    print("Live web status: \(displayed)")
    session.clear()
    guard try await status("state") == 410 else { throw Failure("Old browser session followed New conversation") }
    print("Web chat continued native history in both directions, preserved the unsent draft, and expired on New conversation.")
}
