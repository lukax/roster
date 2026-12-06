import AppKit
import SwiftUI

@main @MainActor enum CatalogNavigationChecks {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            checkLinks()
            await checkNavigation()
            await checkNativeInput()
            print("Verified catalog link parsing, search navigation, and native library typing and paste.")
            exit(0)
        }
        app.run()
    }

    private static func checkLinks() {
        let id = "Qwen/Qwen4-35B-A3B"
        for link in [" HTTPS://HUGGINGFACE.CO/\(id)/\n", "hf.co:443/\(id)",
                     "https://www.huggingface.co/\(id)/tree/refs%2Fpr%2F3/folder/",
                     "hf.co/\(id)/blob/main/weights%20file:Q4.gguf?download=true#file",
                     "https://hf.co/Qwen/%51wen4-35B-A3B/resolve/main/model.gguf"] {
            precondition(Hub.repositoryID(from: link) == id, "Rejected valid model link: \(link)")
        }
        precondition(Hub.repositoryID(from: id) == nil && Hub.repositoryID(from: id, allowBareID: true) == id)
        for link in ["http://hf.co/\(id)", "https://hf.co.other.example/\(id)", "https://hf.co@other.example/\(id)",
                     "https://user:password@hf.co/\(id)", "https://hf.co:444/\(id)", "hf.co//\(id)",
                     "hf.co/Qwen//weights", "hf.co/\(id)/extra", "hf.co/\(id)/tree", "hf.co/\(id)/blob/main",
                     "hf.co/\(id)/tree/main/../../other", "hf.co/\(id)/resolve/main/%2E%2E/file",
                     "hf.co/Qwen%2Fother/model", "hf.co/datasets/example", "hf.co/orgs/example", "hf.co/oauth/authorize",
                     "other.example/model", "Qwen/..", "Qwen/bad--name", "Qwen/trailing.", "Qwen/name.git"] {
            precondition(Hub.repositoryID(from: link, allowBareID: true) == nil, "Accepted invalid link or ID: \(link)")
        }
    }

    private static func until(_ reason: String, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() {
            precondition(ContinuousClock.now < deadline, reason)
            try! await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor private final class Lookups {
        var searches = [String](), revisions = [String]()
        var stale: CheckedContinuation<[String], Never>?
        var returned = false

        func search(_ term: String) async throws -> [String] {
            searches.append(term)
            if term == "stale" {
                let result = await withCheckedContinuation { stale = $0 }
                returned = true
                return result
            }
            if term == "offline" && searches.filter({ $0 == term }).count == 1 { throw URLError(.notConnectedToInternet) }
            return ["found/" + term]
        }

        func revision(_ id: String) async throws -> HubRevision {
            revisions.append(id)
            return HubRevision(repo: id, sha: String(repeating: "a", count: 40), files: [])
        }
    }

    private static func checkNavigation() async {
        let probe = Lookups()
        let model = CatalogModel(searchRepositories: probe.search, loadRevision: probe.revision, onInstall: {}, requestScanFolder: {})
        for invalid in ["https://user:secret@hf.co/org/model", "other.example/org/model?token=secret",
                        "localhost/private?token=secret", "https://hf.co/org/model/not-a-view"] {
            model.query = invalid
            model.search()
            guard case .unsupportedLink? = model.searchError, !model.searching else { preconditionFailure("Unsupported URL reached remote search") }
        }
        model.updateQuery("typed/partial")
        model.select("starter/selected") // A recommendation can be selected before the debounce fires.
        await until("Live results were lost") { model.repos == ["typed/partial"] && !model.loading }
        precondition(model.repo == "starter/selected" && probe.revisions == ["starter/selected"])
        model.select(nil)
        precondition(model.repos == ["typed/partial"])
        model.search()
        model.openRepository("pasted/new") // Supersede the selection before its request starts.
        await until("Pasted repo did not load") { !model.loading }
        precondition(model.revision?.repo == "pasted/new" && !probe.revisions.contains("typed/partial"))

        model.query = "stale"
        model.search()
        await until("Old lookup never started") { probe.stale != nil }
        model.openRepository("direct/winner")
        probe.stale!.resume(returning: ["stale/loser"])
        await until("Direct repository did not finish") { probe.returned && !model.loading }
        precondition(model.repos == ["direct/winner"] && model.revision?.repo == "direct/winner")
        model.query = "offline"
        model.search()
        await until("Failed request did not finish") { !model.searching }
        guard case .request? = model.searchError else { preconditionFailure("Remote failures should be retryable") }
        model.search()
        await until("Retry did not finish") { !model.searching }
        precondition(model.searchError == nil && model.repos == ["found/offline"] && probe.searches == ["stale", "offline", "offline"])
    }

    private static func editableField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        for child in view.subviews { if let field = editableField(in: child) { return field } }
        return nil
    }

    private static func checkNativeInput() async {
        var opened = [URL]()
        let host = NSHostingView(rootView: Dashboard(models: [], busy: false) { action in
            if case .addModelURL(let url) = action { opened.append(url) }
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        await until("Library search field did not appear") { editableField(in: host) != nil }
        let field = editableField(in: host)!
        precondition(window.makeFirstResponder(field))
        guard let editor = field.currentEditor() as? NSTextView else { preconditionFailure("Missing native search editor") }
        let url = "https://huggingface.co/Qwen/Qwen4-35B-A3B"
        for part in ["https://huggingface.co/Qwen/", "Q", "wen4-35B-A3B"] {
            editor.insertText(part, replacementRange: editor.selectedRange())
        }
        precondition(opened.isEmpty && editor.string == url, "Ordinary edits navigated before submission")

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let misleading = NSPasteboardItem()
        misleading.setString("https://other.example/org/name", forType: .URL)
        misleading.setString(url, forType: .string)
        board.writeObjects([misleading])
        editor.selectAll(nil)
        _ = editor.readSelection(from: board, type: .string)
        precondition(opened.isEmpty, "A copied link's label overrode its destination")
        board.clearContents()
        board.setString(url, forType: .string)
        precondition(editor.readSelection(from: board, type: .string))
        precondition(opened.map(\.absoluteString) == [url], "A real library paste must open the whole repository exactly once")
    }
}
