import Foundation

/// Publisher observations only. Never infer quality from a quant label, size, or a base model's scores.
enum CatalogQuality {
    private struct Series {
        let source: String
        let metric: String
        let scores: [String: String]
        let baseline: String
        let alternate: String
        let path: (String) -> String
    }

    // The pinned card links to https://unsloth.ai/docs/models/qwen4#quantization-benchmarks.
    // Full UD3.1 quant table, Accuracy column (not top-1 agreement); retrieved 2026-12-10.
    private static let stock = Series(source: "Unsloth Qwen4 guide", metric: "four-benchmark accuracy (300 questions)", scores: [
        "UD-IQ1_S": "89.6", "UD-IQ1_M": "93.4", "UD-IQ2_XXS": "93.6", "UD-IQ2_XS": "93.8",
        "UD-IQ2_S": "94.7", "UD-IQ2_M": "94.3", "UD-Q2_K_XL": "94.8", "UD-IQ3_XXS": "94.8",
        "UD-IQ3_S": "94.7", "UD-Q3_K_XL": "94.0", "UD-IQ4_XS": "95.2", "UD-IQ4_NL": "95.0",
        "UD-Q4_K_S": "94.5", "UD-Q4_K_M": "94.4", "UD-Q4_K_XL": "95.0", "UD-Q5_K_S": "95.3",
        "UD-Q5_K_M": "95.2", "UD-Q5_K_XL": "95.0", "UD-Q6_K": "95.3", "UD-Q6_K_XL": "94.9", "UD-Q8_K_XL": "94.8"
    ], baseline: "UD-IQ4_XS", alternate: "UD-Q4_K_XL", path: { "\($0)/Qwen4-35B-A3B-\($0)-00001-of-00002.gguf" })

    // https://huggingface.co/AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF/blob/220263cd4e7087d6f95292b1facd6445b2326a07/README.md#the-builds
    // Root 1.8 edit only. The nested recompute build is a different weight set even at the same commit.
    private static let edited = Series(source: "AtomicChat 1.8 model card", metric: "top-1 agreement with original Qwen BF16 (interim neutral-window samples, not task accuracy)", scores: [
        "AD-IQ2_XXS": "76.793", "AD-IQ2_XS": "79.756", "AD-IQ3_S": "86.548", "AD-IQ4_XS": "88.029",
        "AD-Q4_K_M": "88.771", "AD-Q5_K_M": "89.664", "AD-Q6_K": "89.706", "Q8_0": "89.420"
    ], baseline: "AD-IQ4_XS", alternate: "AD-Q4_K_M", path: { "Qwen4-35B-A3B-Uncensored-\($0)-00001-of-00002.gguf" })

    /// `files` are catalog choices (whole installs, not individual shard lengths).
    static func captions(for revision: HubRevision, files: [HubFile]) -> [String: String] {
        let series: Series?
        switch (revision.repo.lowercased(), revision.sha) {
        case ("unsloth/qwen4-35b-a3b-gguf", "3260a77d6f04ad2a5b227b1915b6a1d148140fad"): series = stock
        case ("atomicchat/qwen4-35b-a3b-uncensored-gguf", "220263cd4e7087d6f95292b1facd6445b2326a07"): series = edited
        default: series = nil
        }
        let choices = files.filter { $0.path.lowercased().hasSuffix(".gguf") }
        guard let smallest = choices.min(by: { $0.bytes < $1.bytes }) else { return [:] }
        var result = [String: String]()
        for file in choices {
            let storage: String
            if choices.count == 1 { storage = "" }
            else if file.bytes == smallest.bytes { storage = " Smallest download listed." }
            else { storage = " \(SizeText.bytes(file.bytes - smallest.bytes)) more than the smallest download." }
            result[file.path] = "No verified quality advantage for this file at this revision." + storage
        }
        guard let series else { return result }
        let byPath = Dictionary(choices.map { ($0.path, $0.bytes) }, uniquingKeysWith: { a, _ in a })
        for (quant, score) in series.scores {
            let path = series.path(quant)
            guard let bytes = byPath[path] else { continue }
            var caption = "\(series.source) · \(series.metric): \(score)%"
            let ref = quant == series.baseline ? series.alternate : series.baseline
            if let refScore = series.scores[ref], let refBytes = byPath[series.path(ref)] {
                caption += " vs \(refScore)% for \(ref). "
                caption += bytes == refBytes ? "Same download size." : "This download is \(SizeText.bytes(abs(bytes - refBytes))) \(bytes < refBytes ? "smaller" : "larger")."
            } else { caption += "." }
            result[path] = caption
        }
        return result
    }
}
