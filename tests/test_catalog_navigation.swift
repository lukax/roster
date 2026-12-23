import AppKit
import SwiftUI
import Vision

@main @MainActor enum CatalogNavigationChecks {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            await checkRestoredTransfers()
            checkLinks()
            checkQualityEvidence()
            await checkNavigation()
            await checkCatalogFit()
            await checkFitFilter()
            checkPlans()
            await checkRecommendationView()
            await checkNativeInput()
            print("Verified catalog navigation, workload plans, rendered recommendations, review-only actions and native input.")
            exit(0)
        }
        app.run()
    }

    // Seed the real shared queue before its first access. Never replace a user's queue.
    private static func checkRestoredTransfers() async {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              fm.homeDirectoryForCurrentUser.path == home, support.path.hasPrefix(home + "/") else {
            preconditionFailure("Run the catalog checks with a fresh isolated HOME and CFFIXED_USER_HOME")
        }
        let store = support.appendingPathComponent("Local Models/downloads.json")
        let names = ["Amber.gguf", "Jade.gguf"]
        let revision = HubRevision(repo: "lab/Quants", sha: String(repeating: "c", count: 40),
                                   files: names.map { HubFile(path: $0, bytes: 1024) })
        let mixed = Downloads.Item(id: UUID(), source: .catalog(revision, names), state: .running,
                                   progress: Hub.Transfer(file: "obsolete", received: 512, total: 1024))
        let starter = Downloads.Item(id: UUID(), source: .starter("deepseek"), state: .paused)
        let second = Downloads.Item(id: UUID(), source: .catalog(revision, [names[1]]), state: .paused)
        try! fm.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! JSONEncoder().encode([mixed, starter, second]).write(to: store, options: .withoutOverwriting)
        let queue = Downloads.shared
        defer {
            for item in queue.items { queue.dismiss(item.id) }
            try? fm.removeItem(at: store)
        }
        let stopped = PanelModel(id: Hub.selectedEntryIDs(revision, paths: [names[0]]).first!,
                                 name: "Idle model", state: "stopped", port: 0)
        let ready = PanelModel(id: Hub.selectedEntryIDs(revision, paths: [names[1]]).first!,
                               name: "Serving model", state: "ready", port: 9101)
        let rows = queue.libraryRows(for: [stopped, ready])
        precondition(rows.pending.map(\.id) == [starter.id] && rows.matched[stopped.id] == nil)
        precondition(rows.matched[ready.id]?.map(\.id) == [mixed.id, second.id])
        precondition(queue.items.allSatisfy { $0.state == .paused && $0.progress == nil })
        let search = RepositorySearch(lookup: { _ in [] })
        search.update("unrelated", immediately: true)
        var opened: Int?
        let host = NSHostingView(rootView: Dashboard(models: [stopped, ready], busy: false, search: search) { action in
            if case .chat(let index) = action { opened = index }
        }.background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 580), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        let lines = await capture(host, label: "filtered-restored-transfers")
        let text = lines.map(\.string).joined(separator: " ")
        precondition(text.contains("Amber") && text.contains("Jade") && text.contains("more") && text.contains("Resume")
                     && text.contains("DeepSeek") && !text.contains("obsolete") && !text.contains("Downloads"), text)
        click("Serving model", in: lines, host: host)
        await until("Restored transfers displaced the serving model's Chat action") { opened == 1 }
        precondition(queue.items.allSatisfy { $0.state == .paused }, "Opening Chat must not resume a transfer")

        let catalog = CatalogModel(loadRevision: { _ in
            HubRevision(repo: revision.repo, sha: String(repeating: "d", count: 40), files: revision.files)
        }, onInstall: { preconditionFailure("Unexpected install") }, requestScanFolder: {})
        catalog.select(revision.repo)
        await until("Missing new head revision") { !catalog.loading }
        catalog.filter = "unrelated"
        let setup = StarterSetup(root: Hub.models, onInstall: { preconditionFailure("Unexpected install") })
        let recommendations = RecommendedModels(setup: setup, catalog: catalog, installed: [],
            settings: { SettingsStatus(login: "", wiredMB: 1024) }, review: { _ in }, openChat: { _ in }, browse: { _, _ in })
        let browser = NSHostingView(rootView: CatalogBrowser(model: catalog, budget: { 1 }, recommendations: recommendations)
            .background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = browser
        let header = await capture(browser, label: "restored-variants").map(\.string).joined(separator: " ")
        precondition(header.contains("Choose download") && header.contains("Amber") && header.contains("Resume"), header)
        catalog.inspectedDownload = second.id
        let selected = await capture(browser, label: "restored-selection").map(\.string).joined(separator: " ")
        precondition(selected.contains("Jade") && !selected.contains("Amber"), selected)
        catalog.select(nil)
        let unlisted = await capture(browser, label: "unlisted-transfers").map(\.string).joined(separator: " ")
        precondition(unlisted.contains("DeepSeek") && unlisted.contains("Resume"), unlisted)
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

        model.discovery.fitsOnly = true
        precondition(model.rankedVisibleFiles(budget: 7).isEmpty && model.rankedVisibleFiles(budget: nil).isEmpty)
        precondition(model.rankedVisibleFiles(budget: 8).map(\.path) == ["small.gguf"])
        model.filter = ""
        let fitting = model.rankedVisibleFiles(budget: 11).map(\.path)
        precondition(fitting.first == firstShard && Set(fitting) == [firstShard, "small.gguf", "z.gguf"],
                     "Keep both exact-fit families and the smaller option: \(fitting)")
        model.filter = "small"
        model.discovery.fitsOnly = false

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

    private static func checkFitFilter() async {
        let gib: Int64 = 1 << 30
        let hits = [
            HubHit(id: "lab/mixed", downloads: 10, modified: .now, gguf: true),
            HubHit(id: "lab/split", downloads: 20, modified: .distantPast, gguf: true),
            HubHit(id: "lab/partial", gguf: true), HubHit(id: "lab/vision", gguf: true),
            HubHit(id: "lab/unknown", gguf: true), HubHit(id: "lab/offline", gguf: true),
            HubHit(id: "mlx-community/tiny", downloads: 30, mlx: true), HubHit(id: "lab/transformers")
        ]
        let files: RepositorySearch.FileLookup = { id in
            let weights: [HubFile]
            switch id {
            case "lab/mixed":
                weights = [HubFile(path: "large.gguf", bytes: 100 * gib), HubFile(path: "small.gguf", bytes: 4 * gib)]
            case "lab/split":
                weights = [HubFile(path: "a-00001-of-00002.gguf", bytes: 2 * gib),
                           HubFile(path: "a-00002-of-00002.gguf", bytes: 4 * gib)]
            case "lab/partial":
                weights = [HubFile(path: "a-00001-of-00002.gguf", bytes: gib), HubFile(path: "dflash-draft.gguf", bytes: 10)]
            case "lab/vision":
                weights = [HubFile(path: "tiny.gguf", bytes: 6 * gib), HubFile(path: "mmproj-tiny.gguf", bytes: gib)]
            case "lab/unknown": weights = [HubFile(path: "m.gguf", bytes: -1)]
            case "mlx-community/tiny":
                weights = [HubFile(path: "config.json", bytes: 1), HubFile(path: "model.safetensors", bytes: 3 * gib)]
            case "lab/offline": throw URLError(.notConnectedToInternet)
            default: preconditionFailure("Non-model result reached file lookup")
            }
            return HubRevision(repo: id, sha: String(repeating: "a", count: 40), files: weights)
        }
        for mlx in [false, true] {
            let search = RepositorySearch(lookup: { _ in hits }, loadFiles: files, mlxAvailable: mlx)
            search.update("test", immediately: true)
            await until("Missing results") { !search.searching }
            search.fitsOnly = true
            await search.checkFits()
            precondition(!search.checkingFits && search.failedChecks == 1)
            precondition(search.visibleResults(budget: nil).isEmpty)
            precondition(search.visibleResults(budget: 8).isEmpty)
            let native = mlx ? ["mlx-community/tiny"] : []
            search.order = .downloads
            precondition(search.visibleResults(budget: 11).map(\.id) == native + ["lab/split", "lab/mixed", "lab/vision"],
                         "An optional projector must not disqualify a model that fits for text")
            precondition(search.visibleResults(budget: 10).map(\.id) == native + ["lab/mixed"])
            search.order = .recent
            precondition(search.visibleResults(budget: 11).first?.id == "lab/mixed")
            precondition(search.visibleResults(budget: 12).contains { $0.id == "lab/vision" })
            search.fitsOnly = false
            precondition(search.visibleResults(budget: 8).count == hits.count)
        }
    }

    private static func checkPlans() {
        func plan(_ tokens: Int, trained: Int = 65_536, reservation: Double = 24,
                  availability: InstalledRecommendation.Availability = .start) -> InstalledRecommendation {
            let info = ModelContextInfo(trainedContext: trained, defaultTokens: 65_536, kvBytesPerToken: 524_288,
                                        baseGiB: 18, budgetGiB: 32, draftKVBytesPerToken: 0, allowsOverrides: true, supportsQuantizedKV: true)
            return .init(id: "model-\(tokens)", info: info, kv: "Q4", slots: 2, plannedTokens: tokens,
                         reservationGiB: reservation, benchmark: nil, availability: availability)
        }
        let short = plan(32_768), long = plan(65_536)
        precondition(short.fits(.chat) && !short.fits(.coding), "A model's theoretical maximum isn't the scheduled window")
        precondition(!plan(65_536, reservation: 40).fits(.chat), "The full next-start reservation must fit even for a short chat")
        precondition(!plan(65_536, trained: 32_768).fits(.coding), "Don't recommend a RoPE extension for coding")
        precondition(plan(4096).fits(.automatic) && !plan(4096).fits(.chat))
        precondition(InstalledRecommendation.preferred([plan(16_384, availability: .waitForMemory), short],
                                                       workload: .automatic)?.id == short.id)
        precondition(InstalledRecommendation.preferred([short, long], workload: .coding)?.id == long.id)
        precondition(InstalledRecommendation.preferred([plan(65_536, reservation: 16, availability: .reviewSwitch), long],
                                                       workload: .coding)?.availability == .start,
                     "Don't recommend displacing another server if an ordinary start is available")
        let flash = StarterModel.defaults.first { $0.id == "deepseek" }!
        precondition(ModelWorkload.allCases.allSatisfy { RecommendedModels.starterNeed(flash, workload: $0) == nil })
        let download = RecommendedModels.DownloadPick(name: "Dense", id: "repo", file: "model", bytes: 8_000_000_000,
                                                     nativeContext: 32_768, layers: 32, kvHeads: 4, width: 128)
        precondition(download.need(.chat, physical: 128) != nil && download.need(.coding, physical: 128) == nil)

        // Category picks keep the single best & latest model per category within budget.
        let largeSplash = RecommendedModels.categoryPicks(budget: 64, workload: .automatic, physical: 128, hasMLX: true, supportsSplash: true)
        precondition(largeSplash.map(\.category) == [.recommended, .performance, .mlx, .compact])
        precondition(largeSplash[0].pick.name == "Qwen4-35B-A3B")
        precondition(largeSplash[1].pick.name == "Qwen4-35B-A3B (Splash)")
        precondition(largeSplash[2].pick.name == "Qwen4-35B-A3B (MLX MTP)")
        precondition(largeSplash[3].pick.name == "Gemma 4 E4B")
        let variant = SplashPackage.variants[0]
        let source = Hub.splashRevision(variant)
        let accelerated = Downloads.Source.splash(source, [variant.path])
        let ordinary = Downloads.Source.catalog(source, [variant.path])
        let vision = Downloads.Source.splash(source, [variant.path], vision: true)
        precondition(largeSplash[0].pick.matches(ordinary) && !largeSplash[0].pick.matches(accelerated))
        precondition(largeSplash[1].pick.matches(accelerated) && !largeSplash[1].pick.matches(ordinary))
        precondition(Set([ordinary, accelerated, vision].map { $0.selectionLabel }).count == 3,
                     "Restored transfers for the same file need distinct variant labels")

        let largeNoSplash = RecommendedModels.categoryPicks(budget: 64, workload: .automatic, physical: 128, hasMLX: true, supportsSplash: false)
        precondition(largeNoSplash[1].pick.name == "Gemma 4 26B-A4B")

        let mid = RecommendedModels.categoryPicks(budget: 25, workload: .automatic, physical: 32, hasMLX: true, supportsSplash: false)
        precondition(mid.map(\.category) == [.recommended, .performance, .mlx, .compact])
        precondition(mid[0].pick.name == "Qwen4-35B-A3B (UD-IQ2_XXS)" && mid[1].pick.name == "Gemma 4 26B-A4B" && mid[2].pick.name == "Gemma 4 26B-A4B (MLX 4-bit)" && mid[3].pick.name == "Gemma 4 E4B")

        let smallNoMLX = RecommendedModels.categoryPicks(budget: 12, workload: .automatic, physical: 16, hasMLX: false, supportsSplash: false)
        precondition(!smallNoMLX.contains(where: { $0.category == .mlx }))
        precondition(smallNoMLX.first(where: { $0.category == .recommended })?.pick.name == "Gemma 4 12B")
        precondition(smallNoMLX.first(where: { $0.category == .performance })?.pick.name == "Gemma 4 E4B")
        precondition(smallNoMLX.first(where: { $0.category == .compact })?.pick.name == "Gemma 4 E2B")
        precondition(Set(smallNoMLX.map { "\($0.pick.id)|\($0.pick.file)" }).count == smallNoMLX.count)
        for group in [largeSplash, largeNoSplash, mid, smallNoMLX] {
            precondition(!group.contains(where: { $0.pick.name.contains("Qwen3") }))
        }

        let frontier = RecommendedModels.categoryPicks(budget: 100, workload: .automatic, physical: 128, hasMLX: true, supportsSplash: true)
        precondition(frontier.last?.category == .frontier && frontier.last?.pick.name == "DeepSeek-V4-Flash")
        precondition(RecommendedModels.categoryPicks(budget: 1, workload: .coding, physical: 16, hasMLX: true, supportsSplash: false).isEmpty)
    }

    // Exercise the actual Add model screen without a signed helper, network, or inference.
    private static func checkRecommendationView() async {
        let setup = StarterSetup(root: FileManager.default.temporaryDirectory, onInstall: { preconditionFailure("Unexpected install") })
        let visionFiles = [HubFile(path: "tiny-Q4_K_M-00001-of-00002.gguf", bytes: 2 << 30),
                           HubFile(path: "tiny-Q4_K_M-00002-of-00002.gguf", bytes: 3 << 30),
                           HubFile(path: "tiny-Q8_0.gguf", bytes: 8 << 30),
                           HubFile(path: "mmproj-tiny-F16.gguf", bytes: 1 << 30)]
        let catalog = CatalogModel(searchRepositories: { _ in preconditionFailure("Unexpected search") },
                                   loadRevision: { id in
                                       HubRevision(repo: id, sha: String(repeating: "a", count: 40),
                                                   files: id == SplashPackage.uncensored.repo ? Hub.splashRevision(SplashPackage.uncensored).files :
                                                       (id == "lab/vision" ? visionFiles : []))
                                   }, splashSupport: { _ in true },
                                   onInstall: { preconditionFailure("Unexpected install") }, requestScanFolder: {})
        var opened: String?
        func browser(_ rows: [PanelModel], wiredMB: UInt64) -> some View {
            let rec = RecommendedModels(setup: setup, catalog: catalog, installed: rows,
                settings: { SettingsStatus(login: "", wiredMB: wiredMB) },
                review: { _ in preconditionFailure("Expected live chat, not settings") },
                openChat: { opened = $0 }, browse: { repo, file in catalog.select(repo); catalog.filter = file })
            return CatalogBrowser(model: catalog, budget: { rec.budgetGiB }, recommendations: rec)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        let ready = PanelModel(id: "local", name: "Local assistant", state: "ready", port: 9101, contextTokens: 8192)
        let splash = PanelModel(id: "splash", name: "Small Splash", state: "ready", port: 9102, contextTokens: 4096, isSplash: true)
        let host = NSHostingView(rootView: browser([splash, ready], wiredMB: 1024))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 460), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        func snapshot(_ label: String) async -> [VNRecognizedText] {
            await capture(host, label: label)
        }
        let live = await snapshot("live")
        let words = live.map(\.string).joined(separator: " ")
        precondition(words.contains("Small Splash") && words.contains("Open chat") && !words.contains("Review files"), words)
        func press(_ title: String, in lines: [VNRecognizedText]) { click(title, in: lines, host: host) }
        press("Open chat", in: live)
        await until("Automatic didn't reuse the verified short-context endpoint") { opened == splash.id }
        precondition(words.contains("Filters") && !words.contains("Coding"), words)
        press("Filters", in: live)
        let options = await snapshot("filters-expanded")
        press("Chat", in: options.filter { $0.string.contains("8K") })
        await until("Workload choice did not update recommendations") { catalog.workload == .chat }
        press("Filters", in: options)
        let chat = await snapshot("chat-fit").map(\.string).joined(separator: " ")
        precondition(chat.contains("Local assistant") && chat.contains("Open chat") && !chat.contains("Small Splash"), chat)
        catalog.workload = .coding
        let fallback = await snapshot("no-fit").map(\.string).joined(separator: " ")
        precondition(fallback.contains("Check another model") && !fallback.contains("Open chat") && !fallback.contains("Review files"), fallback)
        catalog.workload = .chat
        host.rootView = browser([], wiredMB: 64 * 1024)
        let candidate = await snapshot("first-model")
        let first = candidate.map(\.string).joined(separator: " ")
        precondition(first.contains("Review files") && first.localizedCaseInsensitiveContains("unverified") && !first.contains("Open chat"), first)
        precondition(catalog.chosen.isEmpty && catalog.repo == nil && setup.pending == nil, "Opening recommendations selected files")
        window.setContentSize(NSSize(width: 320, height: 640))
        let compact = await snapshot("compact-recommendations")
        let labels = compact.map(\.string).joined(separator: " ")
        precondition(labels.contains("Best by category") && labels.contains("GiB memory") && labels.contains("download"), labels)
        let queued = Downloads.shared.items.map(\.id)
        press("Review files", in: compact)
        await until("Recommended candidate didn't open file review") { setup.pending != nil || catalog.revision != nil }
        window.setContentSize(NSSize(width: 480, height: 460))
        precondition(Downloads.shared.items.map(\.id) == queued && catalog.chosen.isEmpty, "Review started a download or preselected files")
        if let pending = setup.pending {
            let review = await snapshot("review").map(\.string).joined(separator: " ")
            precondition(review.contains("Review download") && pending.detail.contains(pending.model.artifacts[0].file), review)
        }

        catalog.select("lab/vision")
        await until("Missing catalog projector selection") { !catalog.loading }
        catalog.selectAll()
        catalog.confirming = true
        let weights = [visionFiles[0].path, visionFiles[2].path], projector = visionFiles[3].path
        precondition(catalog.offeredProjectors.map(\.path) == [projector] && catalog.includedProjectors.isEmpty)
        precondition(catalog.reviewedSource?.catalogSelection?.1 == weights && catalog.reviewBytes == 13 << 30)
        let optional = await snapshot("catalog-vision")
        press("Include vision projector", in: optional)
        await until("Optional projector not selected") { catalog.includedProjectors == [projector] }
        precondition(catalog.reviewedSource?.catalogSelection?.1 == weights + [projector] && catalog.reviewBytes == 14 << 30,
                     "Two quants should download the same projector only once")
        catalog.confirming = false
        catalog.confirming = true
        precondition(catalog.reviewedSource?.catalogSelection?.1 == weights && catalog.reviewBytes == 13 << 30,
                     "Opening another review must require fresh consent")
        precondition(Downloads.shared.items.map(\.id) == queued)

        // Opening or opting out of a pinned accelerator review must not transfer bytes.
        catalog.select(SplashPackage.uncensored.repo)
        await until("Missing Splash catalog selection") { !catalog.loading }
        let selected = catalog.modelFiles.first { $0.path == SplashPackage.uncensored.path }!
        catalog.set(selected, selected: true)
        catalog.confirming = true
        precondition(catalog.installingSplash && catalog.reviewRevisions(catalog.revision!) == [SplashPackage.uncensored.revision])
        let review = await snapshot("splash-install")
        let text = review.map(\.string).joined(separator: " ")
        // Vision OCR can transcribe the en dash as a hyphen.
        precondition(text.contains("Include Splash acceleration") && text.contains("220263cd") &&
                     text.range(of: #"25\s*[-–]\s*36 GiB"#, options: .regularExpression) != nil, text)
        precondition(!catalog.includeVision)
        press("Include vision projector", in: review)
        await until("Vision opt-in didn't update the review") { catalog.includeVision }
        let visionBytes = Hub.splashTargetBytes(SplashPackage.uncensored) + Hub.splashExtraBytes + SplashPackage.visionCompanion.bytes
        precondition(catalog.summary.contains(SizeText.bytes(visionBytes)))
        let visionReview = await snapshot("splash-vision")
        let reviewed = visionReview.map(\.string).joined(separator: " ")
        precondition(reviewed.range(of: #"28\s*[-–]\s*39 GiB"#, options: .regularExpression) != nil, reviewed)
        press("Include Splash acceleration", in: visionReview)
        await until("Splash opt-out didn't change the reviewed revision") { !catalog.installingSplash }
        precondition(catalog.reviewRevisions(catalog.revision!) == [catalog.revision!.sha])
        precondition(Downloads.shared.items.map(\.id) == queued, "Opening or editing a review must never start a transfer")

        let other = HubFile(path: "ordinary-Q4_K_M.gguf", bytes: 1024)
        for (variant, mmproj) in [(SplashPackage.uncensored, "mmproj-Qwen4-35B-A3B-Uncensored-AD-F16.gguf"),
                                  (SplashPackage.original, "UD-IQ4_XS/mmproj-Qwen4-35B-A3B-F16.gguf"),
                                  (SplashPackage.abliterated, "UD-IQ4_XS/mmproj-Qwen4-35B-A3B-abliterated-F16.gguf")] {
            let target = Hub.splashRevision(variant), projector = HubFile(path: mmproj, bytes: 1024)
            precondition(Hub.splashVariant(target)?.first == variant.first)
            for invalid in [HubRevision(repo: "fork/same", sha: target.sha, files: target.files),
                            HubRevision(repo: target.repo, sha: target.sha, files: [target.files[0]]),
                            HubRevision(repo: target.repo, sha: target.sha, files: target.files + [projector]),
                            HubRevision(repo: target.repo, sha: target.sha, files: [other])] {
                precondition(Hub.splashVariant(invalid) == nil)
            }
            let head = HubRevision(repo: target.repo, sha: String(repeating: "a", count: 40), files: target.files + [other])
            let multi = Downloads.Source.splash(head, [variant.path, other.path]).installations
            precondition(multi.map { $0.0.sha } == [target.sha, head.sha] && multi.map { $0.1 } == [[variant.path], [other.path]])
        }
        let target = Hub.splashRevision(SplashPackage.uncensored)
        let head = HubRevision(repo: target.repo, sha: String(repeating: "a", count: 40), files: target.files + [other])
        let unsupported = CatalogModel(loadRevision: { _ in head }, splashSupport: { _ in false }, onInstall: {}, requestScanFolder: {})
        unsupported.select(head.repo)
        await until("Missing ordinary Qwen4 review") { !unsupported.loading }
        unsupported.set(selected, selected: true)
        precondition(!unsupported.offersSplash && unsupported.reviewRevisions(head) == [head.sha])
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
        var stale: CheckedContinuation<[HubHit], Never>?
        var returned = false

        func search(_ term: String) async throws -> [HubHit] {
            searches.append(term)
            if term == "stale" {
                let result = await withCheckedContinuation { stale = $0 }
                returned = true
                return result
            }
            if term == "offline" && searches.filter({ $0 == term }).count == 1 { throw URLError(.notConnectedToInternet) }
            return [HubHit(id: "found/" + term)]
        }

        func revision(_ id: String) async throws -> HubRevision {
            revisions.append(id)
            return HubRevision(repo: id, sha: String(repeating: "a", count: 40), files: [])
        }
    }

    private static func checkNavigation() async {
        let probe = Lookups()
        let model = CatalogModel(searchRepositories: probe.search, loadRevision: probe.revision, onInstall: {}, requestScanFolder: {})
        let search = model.discovery
        for invalid in ["https://user:secret@hf.co/org/model", "other.example/org/model?token=secret",
                        "localhost/private?token=secret", "https://hf.co/org/model/not-a-view", "~/Models/private",
                        "hf_private", "/Users/local/Downloads/model.gguf"] {
            model.search(invalid)
            guard case .unsupportedLink? = search.issue, !search.searching else { preconditionFailure("Unsupported URL reached remote search") }
        }
        search.update("typed/partial")
        model.select("starter/selected")
        await until("Live results were lost") { search.results.map(\.id) == ["typed/partial"] && !model.loading }
        precondition(model.repo == "starter/selected" && probe.revisions == ["starter/selected"])
        model.select(nil)
        precondition(search.results.map(\.id) == ["typed/partial"])
        model.search(search.query)
        model.openRepository("pasted/new") // Supersede the selection before its request starts.
        await until("Pasted repo did not load") { !model.loading }
        precondition(model.revision?.repo == "pasted/new" && !probe.revisions.contains("typed/partial"))

        model.search("stale")
        await until("Old lookup never started") { probe.stale != nil }
        model.openRepository("direct/winner")
        probe.stale!.resume(returning: [HubHit(id: "stale/loser")])
        await until("Direct repository did not finish") { probe.returned && !model.loading }
        precondition(search.results.map(\.id) == ["direct/winner"] && model.revision?.repo == "direct/winner")
        model.search("offline")
        await until("Failed request did not finish") { !search.searching }
        guard case .request? = search.issue else { preconditionFailure("Remote failures should be retryable") }
        model.search(search.query)
        await until("Retry did not finish") { !search.searching }
        precondition(search.issue == nil && search.results.map(\.id) == ["found/offline"] && probe.searches == ["stale", "offline", "offline"])

        var lookups = 0
        let library = RepositorySearch(lookup: { _ in
            lookups += 1
            return [HubHit(id: "new/Kimi-GGUF", downloads: 10, modified: .now),
                    HubHit(id: "old/Kimi-GGUF", downloads: 20, modified: .distantPast), HubHit(id: "owner/Kimi")]
        })
        library.update("ki")
        library.update("")
        library.update("kimi")
        await until("Automatic search never finished") { !library.searching }
        precondition(library.results.first?.id == "owner/Kimi")
        library.order = .downloads
        precondition(library.results.map(\.id) == ["old/Kimi-GGUF", "new/Kimi-GGUF", "owner/Kimi"])
        library.order = .recent
        precondition(library.results.first?.id == "new/Kimi-GGUF")
        model.review("new/Kimi-GGUF", from: library)
        await until("Review did not load") { !model.loading }
        model.select(nil)
        precondition(model.discovery.results.first?.id == "new/Kimi-GGUF" && model.discovery.query == "kimi")
        library.order = .best
        precondition(library.results.first?.id == "owner/Kimi" && lookups == 1)
        library.update("  ")
        precondition(library.results.isEmpty && !library.searching)
    }

    private static func click(_ title: String, in lines: [VNRecognizedText], host: NSView) {
        guard let window = host.window, let line = lines.first(where: { $0.string.contains(title) }) else {
            preconditionFailure("Missing \(title): \(lines.map(\.string))")
        }
        let box = try! line.boundingBox(for: line.string.range(of: title)!)!.boundingBox
        let point = host.convert(NSPoint(x: host.bounds.width * box.midX, y: host.bounds.height * (host.isFlipped ? 1 - box.midY : box.midY)), to: nil)
        for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            NSApp.postEvent(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!, atStart: false)
        }
    }

    private static func capture(_ host: NSView, label: String) async -> [VNRecognizedText] {
        try! await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let dir = ProcessInfo.processInfo.environment["CATALOG_CAPTURE"] {
            try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir).appendingPathComponent(label + ".png"))
        }
        let request = VNRecognizeTextRequest()
        try! VNImageRequestHandler(cgImage: bitmap.cgImage!).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first }
    }

    private static func editableField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        for child in view.subviews { if let field = editableField(in: child) { return field } }
        return nil
    }

    private static func checkNativeInput() async {
        var opened = [URL]()
        var queries = [String]()
        let local = PanelModel(id: "local", name: "Kimi Local", state: "stopped", port: 0)
        let search = RepositorySearch(lookup: { term in
            queries.append(term)
            return [HubHit(id: "moonshotai/Kimi-K3.1-Pro", downloads: 177173, modified: Date(timeIntervalSince1970: 1_797_000_000)),
                    HubHit(id: "KarLexAI/Kimi-K3.1-Pro-GGUF", downloads: 123805, gguf: true),
                    HubHit(id: "lab/Kimi-Compact-GGUF", downloads: 120, gguf: true)]
        }, loadFiles: { id in
            let bytes: Int64 = id.hasPrefix("lab/") ? 4_000_000_000 : 592_677_343_328
            return HubRevision(repo: id, sha: String(repeating: "a", count: 40), files: [HubFile(path: "model.gguf", bytes: bytes)])
        })
        let host = NSHostingView(rootView: Dashboard(models: [local], busy: false, budget: 96, search: search) { action in
            if case .addModelURL(let url) = action { opened.append(url) }
        }.background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        await until("Library search field did not appear") { editableField(in: host) != nil }
        let field = editableField(in: host)!
        precondition(window.makeFirstResponder(field))
        guard let editor = field.currentEditor() as? NSTextView else { preconditionFailure("Missing native search editor") }
        editor.insertText("ki", replacementRange: editor.selectedRange())
        editor.insertText("mi", replacementRange: editor.selectedRange())
        await until("Library edits did not trigger a Hub search") { !queries.isEmpty }
        let words = await capture(host, label: "library-search").map(\.string).joined(separator: " ")
        precondition(queries == ["kimi"] && words.contains("Kimi Local") && words.contains("Hugging Face") && words.contains("GGUF"), words)
        precondition(words.contains("Fits my Mac") && words.contains("K3.1"), words)
        search.fitsOnly = true
        await until("Library did not check file sizes") { !search.checkingFits }
        let filtered = await capture(host, label: "fits-my-mac").map(\.string).joined(separator: " ")
        precondition(filtered.contains("Kimi Local") && filtered.contains("Compact") && !filtered.contains("K3.1"), filtered)
        search.fitsOnly = false
        editor.selectAll(nil)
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
