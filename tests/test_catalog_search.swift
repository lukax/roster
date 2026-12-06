import Foundation

@main enum CatalogSearchChecks {
    // Model the API's literal, downloads-ordered search, not the client's fuzzy matcher.
    static func search(_ term: String, in catalog: [(String, Bool)]) async throws -> [String] {
        try await Hub.search(term) { fragment, ggufOnly in
            catalog.lazy.filter { id, gguf in
                (!ggufOnly || gguf) && (fragment.isEmpty || id.localizedCaseInsensitiveContains(fragment))
            }.prefix(60).map(\.0)
        }
    }

    static func main() async throws {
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
            default: return ["org/Llama"]
            }
        }
        precondition(partial == ["org/Llama"], "A failed candidate lookup hid a successful one")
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
                        return ["org/Llama"]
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
