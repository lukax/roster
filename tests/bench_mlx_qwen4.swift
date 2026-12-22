// Synthetic kernel costs, not model throughput. Run sh tests/bench_mlx_qwen4.sh.
import Foundation
import MLX
import MLXNN

private func compare(_ label: String, batch: Int, baseline: () -> [MLXArray], candidate: () -> [MLXArray]) {
    func measure(_ operation: () -> [MLXArray]) -> Double {
        let outputs = (0..<batch).flatMap { _ in operation() }
        let start = DispatchTime.now().uptimeNanoseconds
        eval(outputs)
        return Double(DispatchTime.now().uptimeNanoseconds - start) / Double(batch) / 1000
    }
    eval(baseline())
    eval(candidate())
    var before = [Double](), after = [Double]()
    for _ in 0..<9 {
        before.append(measure(baseline))
        after.append(measure(candidate))
    }
    print(label, String(format: "%.2f -> %.2f us", before.sorted()[4], after.sorted()[4]))
}

private func checkRouter() {
    let original = Qwen4Router(simd: false), simd = Qwen4Router(simd: true)
    func route(_ router: Qwen4Router, _ x: MLXArray) -> [MLXArray] {
        let result = router(x)!
        return [result.indices, result.weights]
    }
    func requireParity(_ x: MLXArray) {
        for (a, b) in zip(route(original, x), route(simd, x)) {
            precondition(a.shape == b.shape && all(a .== b).item(Bool.self), "Router mismatch: \(x.shape)")
        }
    }
    // Resolve ties both within and across lanes. One lane can win all eight ranks.
    requireParity(MLXArray.zeros([1, 1, 256]))
    requireParity(MLXArray((0..<256).map { $0 % 32 == 31 ? Float(0) : -1 }).reshaped(1, 1, 256))
    requireParity(MLXArray((0..<256).map { Float(-($0 % 7)) }).reshaped(1, 1, 256))
    for rows in [1, 4, 512] {
        let x = MLXRandom.normal([1, rows, 256])
        requireParity(x)
        compare("Router, \(rows) rows", batch: 64, baseline: { route(original, x) }, candidate: { route(simd, x) })
    }
}

private func checkPrefillMixer() {
    guard #available(macOS 27, *) else {
        print("Skipping NAX prefill (requires macOS 27)")
        return
    }
    let weights = MLXRandom.normal([8192, 256], dtype: .bfloat16, scale: 0.0625)
    let up = QuantizedLinear(weight: weights, bias: nil, groupSize: 64, bits: 8)
    let q4 = QuantizedLinear(weight: weights, bias: nil, groupSize: 64, bits: 4)
    eval(up, q4)
    for rows in [1, 64, 127, 128, 129, 192, 512, 1024] {
        let x = MLXRandom.normal([1, rows, 256], dtype: .bfloat16)
        let normed = MLXRandom.normal([1, rows, 8192], dtype: .bfloat16)
        func reference() -> MLXArray {
            qwen4FusedHCMix(up: up(x), normed: normed, hc: 4, d: 2048)!
        }
        func candidate() -> MLXArray? {
            qwen4NAXMix(x, normed: normed, up: up, hc: 4, d: 2048)
        }
        if rows < 128 || !rows.isMultiple(of: 64) {
            precondition(candidate() == nil, "Unsafe partial tile dispatch")
            continue
        }
        precondition(qwen4NAXMix(x, normed: normed, up: q4, hc: 4, d: 2048) == nil)
        precondition(qwen4NAXMix(x.asType(.float16), normed: normed, up: up, hc: 4, d: 2048) == nil)
        let expected = reference(), actual = candidate()!
        precondition(actual.shape == expected.shape && all(actual .== expected).item(Bool.self),
                     "Fused hyper-connection mismatch for \(rows) rows")
        if rows >= 512 {
            compare("HC projection + mix, \(rows) rows", batch: 24,
                    baseline: { [reference()] }, candidate: { [candidate()!] })
        }
    }
    print("NAX prefill: exact parity and shape/precision guards passed")
}

private func checkCorrections() {
    // Row one has residual mass only outside the shortlist. Row two needs
    // both the positive difference within it and the entire target tail.
    let target = log(MLXArray([Float(0.125), 0.375, 0.5, 0.5, 0.25, 0.25]).reshaped(2, 3))
    let proposal = log(MLXArray([Float(0.25), 0.75, 0.25, 0.75]).reshaped(2, 2))
    let corrected = softmax(qwen4CorrectionLogits(target: target, proposal: proposal), axis: -1)
    let expected = MLXArray([Float(0), 0, 1, 0.5, 0, 0.5]).reshaped(2, 3)
    precondition(abs(corrected - expected).max().item(Float.self) < 1e-6)
    let identical = qwen4CorrectionLogits(target: target, proposal: target)
    precondition(all(identical .== target).item(Bool.self))
}

private func checkHead() {
    let head = QuantizedLinear(weight: MLXRandom.normal([248_320, 2048], dtype: .bfloat16),
                               bias: nil, groupSize: 64, bits: 6)
    eval(head)
    precondition(Qwen4DraftHead(nil) == nil)
    let fast = Qwen4DraftHead(head)!
    let x = MLXRandom.normal([1, 1, 2048], dtype: .bfloat16)
    let full = head(x)
    precondition(all(fast.draft(x) .== full[.ellipsis, ..<49_152]).item(Bool.self))
    compare("Draft projection + argmax", batch: 16,
            baseline: { [argMax(head(x))] }, candidate: { [argMax(fast.draft(x))] })

    for rows in [1, 31, 32, 33, 65, 512, 1024] {
        let prompt = MLXRandom.normal([1, rows, 2048], dtype: .bfloat16)
        let expected = head(prompt)[0, -1, 0...]
        let actual = fast.lastPromptLogits(prompt)
        precondition(actual.shape == expected.shape && all(actual .== expected).item(Bool.self),
                     "Final logits changed for \(rows) prompt rows")
        if rows == 512 {
            compare("Prompt projection, 512 rows", batch: 1,
                    baseline: { [head(prompt)[0, -1, 0...]] }, candidate: { [fast.lastPromptLogits(prompt)] })
        }
    }
}

@main private enum Benchmark {
    static func main() {
        guard Qwen4Fast.enabled else {
            fputs("Requires Apple M5 Max with Qwen4 acceleration enabled\n", stderr)
            exit(1)
        }
        MLXRandom.seed(4)
        print("Synthetic GPU evaluation, median of 9 warm batches, per invocation")
        checkRouter()
        checkCorrections()
        checkHead()
        checkPrefillMixer()
        print("Qwen4 router, draft prefix and final prompt logits: exact parity")
    }
}
