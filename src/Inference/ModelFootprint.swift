// Base launch estimate, in GiB, shared by memory admission and the starter guide.
// Long-context models add their metadata-derived KV cost separately.
enum ModelFootprint {
    static let gib = 1_073_741_824.0

    static func reserveGiB(physical: Double) -> Double { max(2, physical * 0.08) }

    static func budgetGiB(physical: Double, metal: Double) -> Double {
        max(0, min(metal, physical - reserveGiB(physical: physical)))
    }

    static let compactContext = 4096
    static func compactCandidate(bytes: Double, physicalGiB: Double) -> Bool {
        physicalGiB <= 8 && bytes > 0 && bytes <= gib / 4
    }
    // Compact CPU launch: one slot, 128/64 batches. SmolLM2-135M peaked at
    // 347 MiB RSS on the 6 GiB guest. Charge full weights and KV separately.
    static func compactGiB(bytes: Double, cacheGiB: Double) -> Double {
        bytes / gib + cacheGiB + 0.5
    }

    static func baseGiB(id: String, weightBytes: Double) -> Double {
        // Only the pinned IQ2_M starter uses deepseek/run.sh's compact profile.
        // At 4096 tokens, one slot and 512/128 batch/ubatch, b12785 projected
        // 0.42 GiB of context + compute beyond the weights. Reserve 8 GiB
        // for those buffers, Metal, the server and transient allocations.
        if id == "deepseek" { return weightBytes / gib + 8 }
        return baseGiB(weightBytes: weightBytes)
    }

    static func baseGiB(weightBytes: Double) -> Double {
        let weights = weightBytes / gib
        return weights + max(4, weights * 0.20) + 1
    }

    // Sparse MoE models activate a small subset of experts per token; when KV
    // geometry is known from metadata, avoid dense-scale activation overhead.
    static func sparseMoEBaseGiB(weightBytes: Double, baseKVGiB: Double) -> Double {
        let weights = weightBytes / gib
        return weights + baseKVGiB + max(1.5, min(3.5, weights * 0.08)) + 0.75
    }
}
