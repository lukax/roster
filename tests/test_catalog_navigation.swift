import AppKit
import SwiftUI

@main @MainActor enum CatalogNavigationChecks {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            checkLinks()
            checkQualityEvidence()
            await checkNavigation()
            await checkCatalogFit()
            await checkNativeInput()
            print("Verified catalog link parsing, search navigation, pre-download fit, and native library typing and paste.")
            exit(0)
        }
        app.run()
    }

    private static func checkQualityEvidence() {
        let stockRepo = "unsloth/Qwen4-35B-A3B-GGUF", stockSHA = "3260a77d6f04ad2a5b227b1915b6a1d148140fad"
        let iq = "UD-IQ4_XS/Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf"
        let xl = "UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf"
        let stockFiles = [HubFile(path: iq, bytes: 32_000_000_000), HubFile(path: xl, bytes: 36_200_000_000)]
        func captions(_ repo: String, _ sha: String, _ files: [HubFile]) -> [String: String] {
            CatalogQuality.captions(for: HubRevision(repo: repo, sha: sha, files: files), files: files)
        }
        let stock = captions(stockRepo, stockSHA, stockFiles)
        precondition(stock[iq]!.contains("95.2% vs 95.0%") && stock[iq]!.contains("smaller"))
        precondition(stock[xl]!.contains("95.0% vs 95.2%") && stock[xl]!.contains("larger"))
        for unverified in [captions(stockRepo, "main", stockFiles), captions("fork/Qwen4-35B-A3B-GGUF", stockSHA, stockFiles)] {
            precondition(unverified[xl]!.contains("No verified quality advantage") && !unverified[xl]!.contains("%"))
        }
        let root = "Qwen4-35B-A3B-Uncensored-AD-IQ4_XS-00001-of-00002.gguf"
        let nested = "recompute-20261205/gguf/" + root
        let atomic = captions("AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF", "220263cd4e7087d6f95292b1facd6445b2326a07",
                              [HubFile(path: root, bytes: 32_000_000_000), HubFile(path: nested, bytes: 31_000_000_000)])
        precondition(atomic[root]!.contains("top-1 agreement") && atomic[root]!.contains("88.029%"))
        precondition(atomic[nested]!.contains("No verified quality advantage") && !atomic[nested]!.contains("%"))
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

    private static func checkCatalogFit() async {
        let gib: Int64 = 1 << 30
        let firstShard = "a-00001-of-00002.gguf"
        let files = [
            HubFile(path: "z.gguf", bytes: 6 * gib),
            HubFile(path: "small.gguf", bytes: 3 * gib),
            HubFile(path: "a-00002-of-00002.gguf", bytes: 4 * gib),
            HubFile(path: firstShard, bytes: 2 * gib),
            HubFile(path: "large.gguf", bytes: 7 * gib),
            HubFile(path: "mmproj.gguf", bytes: 8 * gib),
            HubFile(path: "incomplete-00001-of-00002.gguf", bytes: 8 * gib),
            HubFile(path: "unknown.gguf", bytes: 0)
        ]
        let model = CatalogModel(loadRevision: { id in
            HubRevision(repo: id, sha: String(repeating: "a", count: 40),
                        files: id == "org/ladder" ? files : [HubFile(path: "other.gguf", bytes: gib)])
        }, onInstall: {}, requestScanFolder: {})
        model.openRepository("org/ladder")
        await until("Quant ladder did not load") { !model.loading }
        func winners(_ budget: Double?) -> [String] {
            model.modelFiles.compactMap { file in
                model.badges(for: file.path, budget: budget).contains(.largest) ? file.path : nil
            }
        }
        precondition(winners(11) == [firstShard], "A split family must win an exact-fit tie by path, not revision order")
        precondition(winners(13) == ["large.gguf"], "Auxiliary files and incomplete shards cannot win")
        precondition(model.rankedVisibleFiles(budget: 13).map(\.path) ==
                     ["large.gguf"] + model.visibleFiles.map(\.path).filter { $0 != "large.gguf" })
        precondition(winners(nil).isEmpty && winners(7).isEmpty && model.chosen.isEmpty,
                     "Missing budget or no fit should not recommend a file, and advice must not select anything")
        model.filter = "small"
        precondition(model.visibleFiles.map(\.path) == ["small.gguf"] && winners(11) == [firstShard],
                     "Filtering must not promote a smaller file when the best fit is hidden")
        precondition(model.rankedVisibleFiles(budget: 11).map(\.path) == ["small.gguf"])

        let split = model.modelFiles.first { $0.path == firstShard }!
        let fit = CatalogFit(bytes: split.bytes, budget: 11, workload: .chat)
        precondition(fit.caption().contains("needs about \(SizeText.gib(11)) · within base budget · 8K fit unverified") &&
                     fit.caption(showHeadroom: true).contains("\(SizeText.gib(0)) left in budget"),
                     "Base estimate and headroom must use the bytes of every shard")
        let smaller = model.visibleFiles[0]
        precondition(CatalogFit(bytes: smaller.bytes, budget: 11, workload: .coding).caption(showHeadroom: true)
            .contains("\(SizeText.gib(3)) left in budget"), "Review should show the unused base budget")
        let large = model.modelFiles.first { $0.path == "large.gguf" }!
        model.set(large, selected: true)
        model.set(split, selected: true)
        precondition(model.chosen == [large.path, split.path], "Fit advice must not prevent an over-budget selection")
        let over = CatalogFit(bytes: large.bytes, budget: 11, workload: .coding)
        precondition(over.caption().contains("needs about \(SizeText.gib(12)) · over budget") &&
                     over.caption(showHeadroom: true).contains("\(SizeText.gib(1)) over budget"))
        let unknown = CatalogFit(bytes: split.bytes, budget: nil, workload: .coding)
        precondition(unknown.caption().contains("needs about \(SizeText.gib(11)) · budget unknown") &&
                     unknown.caption(showHeadroom: true) == unknown.caption())
        precondition(unknown.caption().contains("64K fit unverified"))
        precondition(CatalogFit(bytes: 0, budget: 11, workload: .chat).caption().contains("estimate unavailable"))
        model.select("org/next")
        await until("Second ladder did not load") { !model.loading }
        precondition(winners(11) == ["other.gguf"], "A new revision must discard the previous best-fit pick")

        let names = ["other-Q4_K_M.gguf", "model-AD-Q5_K_M.gguf", "nested/AD-Q6_K/model-AD-Q6_K.gguf",
                     "nested/Q8_0/model-Q8_0.gguf", "model-AD-Q4_K_M.gguf"]
        let ladder = CatalogModel(loadRevision: { id in
            HubRevision(repo: id, sha: String(repeating: "b", count: 40), files:
                zip(names, [9, 5, 7, 10, 4]).map { HubFile(path: $0.0, bytes: Int64($0.1) * gib) })
        }, onInstall: {}, requestScanFolder: {})
        ladder.select("org/quants")
        await until("Quant scenarios did not load") { !ladder.loading }
        precondition(ladder.rankedVisibleFiles(budget: 16).prefix(2).map(\.path) == [names[3], names[2]])
        precondition(ladder.badges(for: names[2], budget: 16) == [.smaller])
        precondition(ladder.badges(for: names[0], budget: 16).isEmpty)
        precondition(ladder.badges(for: names[1], budget: 10) == [.largest])
        precondition(ladder.badges(for: names[4], budget: 10) == [.smaller])
        precondition(ladder.badges(for: names[4], budget: 9) == [.largest])
        precondition(ladder.badges(for: names[4], budget: 8).isEmpty)
        precondition(ladder.rankedVisibleFiles(budget: 9).map(\.path).filter { $0 == names[4] }.count == 1)

        let withDraft = CatalogModel(loadRevision: { id in
            HubRevision(repo: id, sha: String(repeating: "c", count: 40), files: [
                HubFile(path: "MTP/dflash-model-Q8_0.gguf", bytes: 10 * gib),
                HubFile(path: "Q8_0/model-Q8_0.gguf", bytes: 10 * gib),
                HubFile(path: "Q6_K/model-Q6_K.gguf", bytes: 7 * gib),
                HubFile(path: "UD-IQ4_XS/model-UD-IQ4_XS.gguf", bytes: 4 * gib),
            ])
        }, onInstall: {}, requestScanFolder: {})
        withDraft.select("org/with-draft")
        await until("Draft exclusion did not load") { !withDraft.loading }
        precondition(withDraft.badges(for: "MTP/dflash-model-Q8_0.gguf", budget: 16).isEmpty)
        precondition(withDraft.badges(for: "Q8_0/model-Q8_0.gguf", budget: 16) == [.largest])
        precondition(withDraft.badges(for: "Q6_K/model-Q6_K.gguf", budget: 16) == [.smaller])
        precondition(withDraft.badges(for: "UD-IQ4_XS/model-UD-IQ4_XS.gguf", budget: 16) == [.fast4Bit])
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
