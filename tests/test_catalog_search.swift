import Foundation

@main enum CatalogSearchChecks {
    // Model the API's literal, downloads-ordered search, not the client's fuzzy matcher.
    static func search(_ term: String, in catalog: [(String, Bool)]) async throws -> [String] {
        try await Hub.search(term) { fragment, ggufOnly in
            catalog.lazy.filter { id, gguf in
                (!ggufOnly || gguf) && (fragment.isEmpty || id.localizedCaseInsensitiveContains(fragment))
            }.prefix(60).map { HubHit(id: $0.0, gguf: $0.1) }
        }.map(\.id)
    }

    static func main() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let older = now.addingTimeInterval(-365 * 86_400)
        let hits = [
            HubHit(id: "old/Kimi-K3.1-Pro-GGUF", downloads: 100, modified: older, gguf: true),
            HubHit(id: "recent/Kimi-K3.1-Pro-GGUF", downloads: 50, modified: now, gguf: true),
            HubHit(id: "liked/Kimi-K3.1-Pro-GGUF", downloads: 50, likes: 20, modified: now, gguf: true),
            HubHit(id: "popular/Kimi-K3.1-Pro-GGUF", downloads: 1_000_000, modified: older, gguf: true),
            HubHit(id: "moonshotai/Kimi-K3.1-Pro", downloads: 100_000, likes: 2000, modified: now),
            HubHit(id: "other/Kimi-K3.1-Pro-adapter", downloads: 100, modified: older),
            HubHit(id: "copy/Kimi-K3.1-Pro")
        ]
        let merged = try await Hub.search("kimi-k3.1-pro") { _, _ in
            hits + [HubHit(id: "RECENT/Kimi-K3.1-Pro-GGUF"), HubHit(id: "bad/path/extra")]
        }
        let best = Hub.bestMatches(merged, query: "kimi-k3.1-pro", mlxAvailable: false, now: now)
        precondition(best.map(\.id) == [4, 3, 2, 1, 0, 6, 5].map { hits[$0].id },
                     "Exact names, downloads, freshness, likes, format and overlapping pages: \(best)")
        let mixed = ["unsloth/Qwen3-8B-GGUF", "mlx-community/Qwen3-8B-4bit", "bartowski/Qwen3-8B-GGUF"]
        func rank(_ term: String, mlx: Bool) -> [String] {
            Hub.bestMatches(mixed.map { HubHit(id: $0) }, query: term, mlxAvailable: mlx).map(\.id)
        }
        precondition(rank("qwen3", mlx: true) == [mixed[1], mixed[0], mixed[2]])
        precondition(rank("qwen3 gguf", mlx: true) == mixed && rank("qwen3", mlx: false) == mixed)

        let catalog = [("first/deap-seek", true), ("second/Deep_Seek_Instruct", true),
                       ("third/Deep.Seek", true), ("fourth/Deep-Seek", false)]
        let ranked = try await search("deep seek", in: catalog)
        precondition(ranked == ["third/Deep.Seek", "fourth/Deep-Seek", "second/Deep_Seek_Instruct", "first/deap-seek"],
                     "Separator-only matches should beat edits, with the named model before fine-tunes: \(ranked)")
        let normal = try await search("  sEeK  ", in: catalog)
        precondition(normal == catalog.map(\.0), "Literal search lost Hub download order")
        let popular = try await search("", in: [("gpt2", false)] + catalog)
        precondition(popular == ["gpt2"] + catalog.map(\.0), "Empty search should retain popular models and legacy aliases")
        let crowded = (1...60).map { ("org/Falcon-Adapters-\($0)-Mini", false) } + [("lab/Falcon-Mini", false)]
        let rare = try await search("Falcon Mini", in: crowded)
        precondition(rare == ["lab/Falcon-Mini"], "Popular fragment matches hid a model differing only by separator")

        let conversions = try await search("Qewn4 35B A3B_GGUF", in: [
            ("popular/Qwen4_35B.A3B", false), ("third/Qwen4_35B.A3B-GGUF", true),
            ("Qwen4_35B.A3B/unrelated", true), ("bad/path/Qwen4_35B.A3B", true)])
        precondition(conversions == ["third/Qwen4_35B.A3B-GGUF"],
                     "A separator change and transposition should find only valid, matching GGUF repositories: \(conversions)")
        let swapped = try await search("qewn", in: [("org/Qwen", false), ("org/Whale", false)])
        precondition(swapped == ["org/Qwen"], "Middle swap damaged both literal halves of a short name")

        for literal in ["owner/mdoel", "https://example.invalid/qwen", "Q!w.e-n", "4-B", String(repeating: "q", count: 129)] {
            let hits = try await Hub.search(literal) { fragment, gguf in
                precondition(fragment == literal && !gguf, "An identifier, punctuation, or unsupported name triggered a fuzzy probe")
                return []
            }
            precondition(hits.isEmpty)
        }
        let row = PanelModel(id: "local-72", name: "My assistant", state: "stopped", port: 0, originalName: "DeepSeek-R1")
        // Include insertion, an adjacent swap, deletion and substitution against a renamed model's original name.
        for term in ["72", "assis", "DeEp SeEk", "deepsxeek", "deespeek", "deeseek", "deebseek"] {
            precondition(row.matchesFilter(term), "Lost library match for \(term)")
        }
        for term in ["depeek", "d!e!e!p", "dp", "xqzv"] { precondition(!row.matchesFilter(term), "Spurious library match for \(term)") }

        enum Offline: Error { case failed }
        var probe = 0
        let partial = try await Hub.search("llmaa") { _, _ in
            probe += 1
            switch probe {
            case 1: return []
            case 2: throw Offline.failed
            default: return [HubHit(id: "org/Llama")]
            }
        }
        precondition(partial.map(\.id) == ["org/Llama"], "A failed candidate lookup hid a successful one")
        do {
            _ = try await Hub.search("llmaa") { term, _ in
                if term == "llmaa" { return [] }
                throw Offline.failed
            }
            preconditionFailure("Failed lookups were misreported as no results")
        } catch Offline.failed {}

        // A transport can finish normally after cancellation. Do not publish that page or fetch another.
        for cancelAt in [1, 2] {
            let cancelled = Task {
                var calls = 0
                return try await Hub.search("llmaa") { _, _ in
                    calls += 1
                    if calls == cancelAt {
                        withUnsafeCurrentTask { $0?.cancel() }
                        return [HubHit(id: "org/Llama")]
                    }
                    precondition(calls < cancelAt, "Search fetched another page after cancellation")
                    return []
                }
            }
            do {
                _ = try await cancelled.value
                preconditionFailure("A cancelled response was delivered")
            } catch is CancellationError {}
        }
        print("Verified catalog ranking, candidate recall, literal searches, partial failure, cancellation and library filters.")
    }
}
