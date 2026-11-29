// Base launch estimate, in GiB, shared by memory admission and the starter guide.
// Long-context models add their metadata-derived KV cost separately.
enum ModelFootprint {
    static let gib = 1_073_741_824.0

    static func baseGiB(id: String, weightBytes: Double) -> Double {
        let weights = weightBytes / gib
        // Only the pinned IQ2_M starter uses deepseek/run.sh's compact profile.
        // At 4096 tokens, one slot and 512/128 batch/ubatch, b12785 projected
        // 0.42 GiB of context + compute beyond the weights. Reserve 8 GiB
        // for those buffers, Metal, the server and transient allocations.
        if id == "deepseek" { return weights + 8 }
        return weights + max(4, weights * 0.20) + 1
    }
}
