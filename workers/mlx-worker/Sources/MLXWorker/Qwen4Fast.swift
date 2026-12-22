import Foundation
import Metal
import MLX
import MLXNN

// Decide before building compiled traces, never mid-generation. The environment
// override cannot enable these kernels on an untested GPU.
enum Qwen4Fast {
    static let enabled = (ProcessInfo.processInfo.environment["ROSTER_QWEN4_FAST"] ?? "1") == "1"
        && MTLCreateSystemDefaultDevice()?.name == "Apple M5 Max"
}

struct Qwen4DraftHead {
    private let target: QuantizedLinear
    let draft: QuantizedLinear

    init?(_ head: Linear?) {
        guard Qwen4Fast.enabled, Device.defaultDevice().deviceType == .gpu,
              let head = head as? QuantizedLinear, head.shape == (248_320, 2048),
              head.mode == .affine, head.bits == 6, head.groupSize == 64,
              head.bias == nil, head.globalScale == nil, let biases = head.biases,
              head.scales.dtype == .bfloat16, biases.dtype == .bfloat16 else { return nil }
        target = head
        // MLX.fast's leading vocabulary shortlist, but use views of the original
        // 6-bit rows instead of a second 4-bit bank + rescore. Row IDs are token
        // IDs. Only proposals may miss tokens; verification always uses target.
        let rows = 0..<49_152
        draft = QuantizedLinear(
            weight: head.weight[rows], bias: nil, scales: head.scales[rows], biases: biases[rows],
            groupSize: head.groupSize, bits: head.bits, mode: head.mode)
    }

    func lastPromptLogits(_ mixed: MLXArray) -> MLXArray {
        // Keep the tiled matrix path: projecting one row instead switches MLX to
        // a vector kernel with different rounding. Never trim KV or MTP states.
        let tail = mixed.dim(1) > 32 ? mixed[0..., (-32)..., 0...] : mixed
        return target(tail)[0, -1, 0...]
    }
}

// Log weights for the correction draw after rejecting a speculative token.
// The proposal has zero probability beyond its shortlist, so those target
// logits survive unchanged. Categorical sampling normalizes the weights.
func qwen4CorrectionLogits(target: MLXArray, proposal: MLXArray) -> MLXArray {
    let width = proposal.dim(-1)
    let short = width < target.dim(-1)
    let overlap = short ? target[.ellipsis, ..<width] : target
    let residual = log(maximum(exp(overlap) - exp(proposal), 0))
    let weights = short ? concatenated([residual, target[.ellipsis, width...]], axis: -1) : residual
    // Identical distributions always accept. Still supply a valid row for
    // the batched GPU draw, whose result for that row will be discarded.
    let nonempty = weights.max(axis: -1, keepDims: true) .> -Float.infinity
    return MLX.where(nonempty, weights, target)
}

// One SIMD group ranks a row of 256 experts. Each lane keeps its eight keys in
// registers. Break ties by lowest expert ID, including ties across SIMD lanes.
private let qwen4SIMDRouterSource = """
    uint row = threadgroup_position_in_grid.y;
    uint t = thread_index_in_simdgroup;
    uint keys[8];
    for (uint i = 0; i < 8; ++i) {
        float v = float(logits[row * 256 + t + i * 32]);
        uint b = (v == 0.0f) ? 0u : as_type<uint>(v);
        keys[i] = isnan(v) ? 0xFFFFFFFFu : (b ^ ((uint)(((int)b) >> 31) | 0x80000000u));
    }
    float top_v[8];
    for (uint k = 0; k < 8; ++k) {
        uint best = keys[0];
        uint idx = t;
        for (uint i = 1; i < 8; ++i) {
            if (keys[i] > best) {
                best = keys[i];
                idx = t + i * 32;
            }
        }
        uint high = simd_max(best);
        uint winner = simd_min(best == high ? idx : 256u);
        for (uint i = 0; i < 8; ++i) {
            if (winner == t + i * 32) keys[i] = 0;
        }
        if (t == 0) {
            inds[row * 8 + k] = winner;
            top_v[k] = float(logits[row * 256 + winner]);
        }
    }
    """

private let qwen4RouterTopKSource = """
    uint row = threadgroup_position_in_grid.y;
    uint t = thread_position_in_threadgroup.x;

    threadgroup ulong sk[256];
    threadgroup float top_v[8];

    float v = static_cast<float>(logits[row * 256 + t]);
    uint b = (v == 0.0f) ? 0u : as_type<uint>(v);
    uint mono = isnan(v) ? 0xFFFFFFFFu : (b ^ ((uint)(((int)b) >> 31) | 0x80000000u));
    uint tie = 0xFFFFFFFFu - t;
    ulong key = (((ulong)mono) << 32) | (ulong)tie;
    sk[t] = key;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    int above = 0;
    for (uint j = 0; j < 256; ++j) {
        above += (sk[j] > key) ? 1 : 0;
    }
    if (above < 8) {
        top_v[above] = v;
        inds[row * 8 + above] = t;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    """

private let qwen4RouterSoftmax = """
    if (t == 0) {
        float m = top_v[0];
        for (uint k = 1; k < 8; ++k) {
            if (top_v[k] > m) m = top_v[k];
        }
        float sum = 0.0f;
        for (uint k = 0; k < 8; ++k) {
            top_v[k] = exp(top_v[k] - m);
            sum += top_v[k];
        }
        float inv = 1.0f / sum;
        for (uint k = 0; k < 8; ++k) {
            weights[row * 8 + k] = top_v[k] * inv;
        }
    }
    """

struct Qwen4Router {
    private let kernel: MLXFast.MLXFastKernel
    private let threads: Int

    init(simd: Bool) {
        threads = simd ? 32 : 256
        kernel = MLXFast.metalKernel(
            name: "qwen4_router_topk_softmax_256_8_\(threads)",
            inputNames: ["logits"],
            outputNames: ["inds", "weights"],
            source: (simd ? qwen4SIMDRouterSource : qwen4RouterTopKSource) + "\n" + qwen4RouterSoftmax)
    }

    func callAsFunction(_ logits: MLXArray) -> (indices: MLXArray, weights: MLXArray)? {
        guard Device.defaultDevice().deviceType == .gpu, logits.dim(-1) == 256 else { return nil }
        let rows = logits.size / 256
        guard rows > 0 else { return nil }
        let outs = kernel(
            [logits.reshaped(rows, 256)],
            grid: (threads, rows, 1),
            threadGroup: (threads, 1, 1),
            outputShapes: [[rows, 8], [rows, 8]],
            outputDTypes: [.uint32, .float32])
        let prefix = Array(logits.shape.dropLast())
        return (outs[0].reshaped(prefix + [8]), outs[1].reshaped(prefix + [8]))
    }
}
