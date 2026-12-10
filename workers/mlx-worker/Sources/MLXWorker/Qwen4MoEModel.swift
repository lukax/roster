import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN

// Optimized Qwen4-35B-A3B (`qwen4_moe` / `qwen4_moe_text`) inference model for mlx-worker.
// Builds on Apple's Qwen4ExpModel port with:
// 1. Full-layer CompiledTrace decode fusion (S == 1) for GDN linear layers, full-attention pre/post,
//    MoE blocks, and final hyper-connection mixer.
// 2. Elementwise `decodeConv` for S == 1 depthwise conv so CompiledTrace fuses it cleanly.
// 3. `weightedExpertSum` + `compiledSiluProduct` fused MoE & SwiGLU reductions.
// 4. Runtime linear projection fusion (GDN QKV/Z/B/A, Attention QKV+Indexer, Shared-Expert Gate+Up)
//    using zero-copy slice views so memory is not doubled.

// MARK: - Custom Fused Hyper-Connection Metal Kernels (HC=4, H=2048)

private let qwen4FusedHCNormSource = """
    const uint row = threadgroup_position_in_grid.z;
    const uint s = threadgroup_position_in_grid.y;
    const uint t = thread_position_in_threadgroup.x;
    const uint sg = simdgroup_index_in_threadgroup;
    const uint lane = thread_index_in_simdgroup;
    threadgroup float part[8];
    constexpr int PER = (H_ + 255) / 256;
    const device T* xp = x + (size_t)row * K_ + (size_t)s * H_;
    const device T* wp = w + (size_t)s * H_;
    device T* op = out + (size_t)row * K_ + (size_t)s * H_;
    float v[PER];
    float ss = 0.0f;
    for (int i = 0; i < PER; ++i) {
        const int k = t + i * 256;
        v[i] = (k < H_) ? float(xp[k]) : 0.0f;
        ss += v[i] * v[i];
    }
    ss = simd_sum(ss);
    if (lane == 0) part[sg] = ss;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float tot = 0.0f;
    for (int i = 0; i < 8; ++i) tot += part[i];
    const float inv = metal::rsqrt(tot / float(H_) + eps[0]);
    for (int i = 0; i < PER; ++i) {
        const int k = t + i * 256;
        if (k < H_) {
            op[k] = T(v[i] * inv) * wp[k];
        }
    }
"""

private let qwen4FusedInjectAndHCNormSource = """
    const uint row = threadgroup_position_in_grid.z;
    const uint s = threadgroup_position_in_grid.y;
    const uint t = thread_position_in_threadgroup.x;
    const uint sg = simdgroup_index_in_threadgroup;
    const uint lane = thread_index_in_simdgroup;
    threadgroup float part[8];
    constexpr int PER = (H_ + 255) / 256;
    const device T* hp = hyper + (size_t)row * K_ + (size_t)s * H_;
    const device T* bp = branch + (size_t)row * H_;
    const device T* wp = w + (size_t)s * H_;
    device T* ho = h_out + (size_t)row * K_ + (size_t)s * H_;
    device T* no = n_out + (size_t)row * K_ + (size_t)s * H_;
    const T inj = inject[(size_t)row * 4 + s];
    float v[PER];
    float ss = 0.0f;
    for (int i = 0; i < PER; ++i) {
        const int k = t + i * 256;
        if (k < H_) {
            T upd = hp[k] + T(bp[k] * inj);
            ho[k] = upd;
            v[i] = float(upd);
            ss += v[i] * v[i];
        } else {
            v[i] = 0.0f;
        }
    }
    ss = simd_sum(ss);
    if (lane == 0) part[sg] = ss;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float tot = 0.0f;
    for (int i = 0; i < 8; ++i) tot += part[i];
    const float inv = metal::rsqrt(tot / float(H_) + eps[0]);
    for (int i = 0; i < PER; ++i) {
        const int k = t + i * 256;
        if (k < H_) {
            no[k] = T(v[i] * inv) * wp[k];
        }
    }
"""

private let qwen4FusedHCMixSource = """
    const uint k = thread_position_in_grid.x;
    const uint row = thread_position_in_grid.y;
    if (k >= H_) return;
    const device T* up_p = up + (size_t)row * K_;
    const device T* nm_p = normed + (size_t)row * K_;
    float acc = 0.0f;
    for (uint s = 0; s < 4; ++s) {
        float u = float(up_p[s * H_ + k]);
        float sig = 1.0f / (1.0f + metal::exp(-u));
        acc += sig * float(nm_p[s * H_ + k]);
    }
    out[(size_t)row * H_ + k] = T(acc * 0.25f);
"""

private let qwen4FusedHCNormKernel: MLXFast.MLXFastKernel? = MLXFast.metalKernel(
    name: "qwen4_fused_hc_norm",
    inputNames: ["x", "w", "eps"],
    outputNames: ["out"],
    source: qwen4FusedHCNormSource
)

private let qwen4FusedInjectAndHCNormKernel: MLXFast.MLXFastKernel? = MLXFast.metalKernel(
    name: "qwen4_fused_inject_hc_norm",
    inputNames: ["hyper", "branch", "inject", "w", "eps"],
    outputNames: ["h_out", "n_out"],
    source: qwen4FusedInjectAndHCNormSource
)

private let qwen4FusedHCMixKernel: MLXFast.MLXFastKernel? = MLXFast.metalKernel(
    name: "qwen4_fused_hc_mix",
    inputNames: ["up", "normed"],
    outputNames: ["out"],
    source: qwen4FusedHCMixSource
)

private func qwen4FusedHCNorm(_ x: MLXArray, weight: MLXArray, hc: Int, d: Int, eps: Float) -> MLXArray? {
    guard hc == 4, let kernel = qwen4FusedHCNormKernel,
          Device.defaultDevice().deviceType == .gpu,
          (x.dtype == .bfloat16 || x.dtype == .float16),
          weight.dtype == x.dtype
    else { return nil }
    let K = hc * d
    let rows = x.size / K
    guard rows > 0 else { return nil }
    let out = kernel(
        [x.reshaped(rows, K), weight, MLXArray([eps])],
        template: [("T", x.dtype), ("H_", d), ("K_", K)],
        grid: (256, 4, rows),
        threadGroup: (256, 1, 1),
        outputShapes: [[rows, K]],
        outputDTypes: [x.dtype]
    )[0]
    return out.reshaped(x.shape)
}

private func qwen4FusedInjectAndHCNorm(
    hyper: MLXArray, branch: MLXArray, inject: MLXArray, weight: MLXArray, hc: Int, d: Int, eps: Float
) -> (hyperOut: MLXArray, normed: MLXArray)? {
    guard hc == 4, let kernel = qwen4FusedInjectAndHCNormKernel,
          Device.defaultDevice().deviceType == .gpu,
          (hyper.dtype == .bfloat16 || hyper.dtype == .float16),
          branch.dtype == hyper.dtype,
          inject.dtype == hyper.dtype,
          weight.dtype == hyper.dtype
    else { return nil }
    let K = hc * d
    let rows = hyper.size / K
    guard rows > 0 else { return nil }
    let outs = kernel(
        [hyper.reshaped(rows, K), branch.reshaped(rows, d), inject.reshaped(rows, 4), weight, MLXArray([eps])],
        template: [("T", hyper.dtype), ("H_", d), ("K_", K)],
        grid: (256, 4, rows),
        threadGroup: (256, 1, 1),
        outputShapes: [[rows, K], [rows, K]],
        outputDTypes: [hyper.dtype, hyper.dtype]
    )
    return (outs[0].reshaped(hyper.shape), outs[1].reshaped(hyper.shape))
}

private func qwen4FusedHCMix(up: MLXArray, normed: MLXArray, hc: Int, d: Int) -> MLXArray? {
    guard hc == 4, let kernel = qwen4FusedHCMixKernel,
          Device.defaultDevice().deviceType == .gpu,
          (up.dtype == .bfloat16 || up.dtype == .float16),
          normed.dtype == up.dtype
    else { return nil }
    let K = hc * d
    let rows = up.size / K
    guard rows > 0 else { return nil }
    let out = kernel(
        [up.reshaped(rows, K), normed.reshaped(rows, K)],
        template: [("T", up.dtype), ("H_", d), ("K_", K)],
        grid: (d, rows, 1),
        threadGroup: (min(256, d), 1, 1),
        outputShapes: [[rows, d]],
        outputDTypes: [up.dtype]
    )[0]
    return out.reshaped(Array(up.shape.dropLast()) + [d])
}

// MARK: - Custom Metal Top-K Router Kernel (E=256, K=8, fused top-k + softmax)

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

private let qwen4RouterTopKKernel: MLXFast.MLXFastKernel? = MLXFast.metalKernel(
    name: "qwen4_router_topk_softmax_256_8",
    inputNames: ["logits"],
    outputNames: ["inds", "weights"],
    source: qwen4RouterTopKSource
)

private func qwen4FusedRouterTopK(_ logits: MLXArray) -> (indices: MLXArray, weights: MLXArray)? {
    guard let kernel = qwen4RouterTopKKernel,
          Device.defaultDevice().deviceType == .gpu,
          logits.dim(-1) == 256
    else { return nil }
    let rows = logits.size / 256
    guard rows > 0 else { return nil }
    let flat = logits.reshaped(rows, 256)
    let outs = kernel(
        [flat],
        grid: (256, rows, 1),
        threadGroup: (256, 1, 1),
        outputShapes: [[rows, 8], [rows, 8]],
        outputDTypes: [.uint32, .float32]
    )
    let prefix = Array(logits.shape.dropLast())
    return (outs[0].reshaped(prefix + [8]), outs[1].reshaped(prefix + [8]))
}

// MARK: - Single-Kernel Checkpointed Gated DeltaNet (Verify Pass)

private let qwen4GatedDeltaCheckpointedSource = """
    auto n = thread_position_in_grid.z;
    auto b_idx = n / Hv;
    auto hv_idx = n % Hv;
    auto hk_idx = hv_idx / (Hv / Hk);
    constexpr int n_per_t = Dk / 32;

    auto q_ = q + b_idx * T * Hk * Dk + hk_idx * Dk;
    auto k_ = k + b_idx * T * Hk * Dk + hk_idx * Dk;
    auto v_ = v + b_idx * T * Hv * Dv + hv_idx * Dv;
    y += b_idx * T * Hv * Dv + hv_idx * Dv;

    auto dk_idx = thread_position_in_threadgroup.x;
    auto dv_idx = thread_position_in_grid.y;

    auto g_ = g + b_idx * T * Hv;
    auto beta_ = beta + b_idx * T * Hv;

    auto i_state = state_in + (n * Dv + dv_idx) * Dk;

    float state[n_per_t];
    for (int i = 0; i < n_per_t; ++i) {
      auto s_idx = n_per_t * dk_idx + i;
      state[i] = static_cast<float>(i_state[s_idx]);
    }

    for (int t = 0; t < T; ++t) {
      float kv_mem = 0.0f;
      {
        #pragma clang fp reassociate(off)
        #pragma clang fp contract(off)
        float kv_compensation = 0.0f;
        for (int i = 0; i < n_per_t; ++i) {
          auto s_idx = n_per_t * dk_idx + i;
          state[i] = state[i] * g_[hv_idx];
          auto product = state[i] * k_[s_idx];
          auto corrected = product - kv_compensation;
          auto next_sum = kv_mem + corrected;
          kv_compensation = (next_sum - kv_mem) - corrected;
          kv_mem = next_sum;
        }
      }
      kv_mem = simd_sum(kv_mem);

      auto delta = (v_[dv_idx] - kv_mem) * beta_[hv_idx];

      float out = 0.0f;
      for (int i = 0; i < n_per_t; ++i) {
        auto s_idx = n_per_t * dk_idx + i;
        state[i] = state[i] + k_[s_idx] * delta;
        out += state[i] * q_[s_idx];
      }
      out = simd_sum(out);
      if (thread_index_in_simdgroup == 0) {
        y[dv_idx] = static_cast<InT>(out);
      }

      auto hist_ptr = state_hist + ((t * B_ * Hv + n) * Dv + dv_idx) * Dk;
      for (int i = 0; i < n_per_t; ++i) {
        auto s_idx = n_per_t * dk_idx + i;
        hist_ptr[s_idx] = static_cast<StT>(state[i]);
      }

      q_ += Hk * Dk;
      k_ += Hk * Dk;
      v_ += Hv * Dv;
      y += Hv * Dv;
      g_ += Hv;
      beta_ += Hv;
    }
"""

private let qwen4GatedDeltaCheckpointedKernel: MLXFast.MLXFastKernel? = MLXFast.metalKernel(
    name: "qwen4_gated_delta_checkpointed",
    inputNames: ["q", "k", "v", "g", "beta", "state_in", "T"],
    outputNames: ["y", "state_hist"],
    source: qwen4GatedDeltaCheckpointedSource
)

private func qwen4GatedDeltaCheckpointed(
    q: MLXArray,
    k: MLXArray,
    v: MLXArray,
    a: MLXArray,
    b: MLXArray,
    aLog: MLXArray,
    dtBias: MLXArray,
    state: MLXArray
) -> (y: MLXArray, stateHist: MLXArray) {
    let B = q.dim(0)
    let T = q.dim(1)
    let Hk = k.dim(2)
    let Dk = k.dim(3)
    let Hv = v.dim(2)
    let Dv = v.dim(3)
    let beta = sigmoid(b).asType(.float32)
    let g = exp(-exp(aLog.asType(.float32)) * softplus(a + dtBias))
    let st = state.dtype == .float32 ? state : state.asType(.float32)

    guard let kernel = qwen4GatedDeltaCheckpointedKernel,
          Device.defaultDevice().deviceType == .gpu,
          Dk % 32 == 0
    else {
        var cur = st
        var ys: [MLXArray] = []
        var hists: [MLXArray] = []
        for t in 0 ..< T {
            let (yt, nt) = gatedDeltaUpdate(
                q: q[0..., t ..< (t + 1), 0..., 0...],
                k: k[0..., t ..< (t + 1), 0..., 0...],
                v: v[0..., t ..< (t + 1), 0..., 0...],
                a: a[0..., t ..< (t + 1), 0...],
                b: b[0..., t ..< (t + 1), 0...],
                aLog: aLog, dtBias: dtBias, state: cur, mask: nil, useKernel: true)
            ys.append(yt)
            hists.append(nt)
            cur = nt
        }
        return (concatenated(ys, axis: 1), stacked(hists, axis: 0))
    }

    let outs = kernel(
        [q, k, v, g, beta, st, MLXArray(Int32(T))],
        template: [
            ("InT", q.dtype),
            ("StT", st.dtype),
            ("B_", B),
            ("Dk", Dk),
            ("Dv", Dv),
            ("Hk", Hk),
            ("Hv", Hv),
        ],
        grid: (32, Dv, B * Hv),
        threadGroup: (32, 4, 1),
        outputShapes: [[B, T, Hv, Dv], [T, B, Hv, Dv, Dk]],
        outputDTypes: [q.dtype, st.dtype]
    )
    return (outs[0], outs[1])
}

// MARK: - Speculative Checkpoints (Zero-Replay Hybrid Rollback)

public final class Qwen4MoESpeculativeCheckpoints {
    var linearConvInput: [Int: (buffer: MLXArray, nKeep: Int)] = [:]
    var linearRecHist: [Int: MLXArray] = [:]
    var pleConvInput: [Int: (buffer: MLXArray, nKeep: Int)] = [:]
    var pleNGramHistory: [Int: (buffer: MLXArray, nKeep: Int, eosId: Int)] = [:]

    public init() {}

    public func rollback(cache: [KVCache], keepCount: Int, totalCount: Int) {
        precondition(keepCount >= 1 && keepCount <= totalCount)
        let keepIdx = keepCount - 1
        let trim = totalCount - keepCount
        for i in 0 ..< cache.count {
            if let list = cache[i] as? CacheList {
                if trim > 0 {
                    _ = list[0].trim(trim)
                    _ = list[1].trim(trim)
                }
            } else if let arrays = cache[i] as? ArraysCache {
                if let conv = linearConvInput[i], let recHist = linearRecHist[i] {
                    arrays[0] = contiguous(conv.buffer[0..., keepCount ..< (keepCount + conv.nKeep), 0...])
                    arrays[1] = contiguous(recHist[keepIdx])
                }
                if let pConv = pleConvInput[i], let pNGram = pleNGramHistory[i] {
                    arrays[2] = contiguous(pConv.buffer[0..., keepCount ..< (keepCount + pConv.nKeep), 0...])
                    arrays[3] = contiguous(pNGram.buffer[0..., keepCount ..< (keepCount + pNGram.nKeep)]) ^ pNGram.eosId
                }
                if trim > 0 {
                    arrays.offset = max(0, arrays.offset - trim)
                }
            }
        }
    }
}

// MARK: - Runtime Linear Fusion

private func fuseLinears(_ linears: [Linear]) -> (fused: Linear, views: [Linear])? {
    guard linears.count >= 2 else { return nil }

    if let quantized = linears as? [QuantizedLinear] {
        let first = quantized[0]
        let hasQuantBiases = first.biases != nil
        guard quantized.allSatisfy({ p in
            p.bias == nil
                && p.globalScale == nil
                && p.bits == first.bits
                && p.groupSize == first.groupSize
                && p.mode == first.mode
                && p.shape.1 == first.shape.1
                && p.weight.ndim == 2
                && p.weight.dim(0) == p.shape.0
                && p.weight.dim(1) == first.weight.dim(1)
                && p.weight.dtype == first.weight.dtype
                && p.scales.ndim == 2
                && p.scales.dim(0) == p.shape.0
                && p.scales.dim(1) == first.scales.dim(1)
                && p.scales.dtype == first.scales.dtype
                && (p.biases != nil) == hasQuantBiases
                && (p.biases == nil || p.biases?.shape == p.scales.shape)
                && p.biases?.dtype == first.biases?.dtype
        }) else {
            return nil
        }

        let fusedWeight = concatenated(quantized.map(\.weight), axis: 0)
        let fusedScales = concatenated(quantized.map(\.scales), axis: 0)
        let fusedBiases = hasQuantBiases ? concatenated(quantized.compactMap(\.biases), axis: 0) : nil
        eval(fusedWeight, fusedScales)
        if let fusedBiases { eval(fusedBiases) }

        let fused = QuantizedLinear(
            weight: fusedWeight,
            bias: nil,
            scales: fusedScales,
            biases: fusedBiases,
            groupSize: first.groupSize,
            bits: first.bits,
            mode: first.mode
        )
        fused.freeze()

        var start = 0
        let views: [Linear] = quantized.map { p in
            let end = start + p.shape.0
            defer { start = end }
            let rows = start ..< end
            let view = QuantizedLinear(
                weight: fusedWeight[rows],
                bias: nil,
                scales: fusedScales[rows],
                biases: fusedBiases.map { $0[rows] },
                groupSize: first.groupSize,
                bits: first.bits,
                mode: first.mode
            )
            view.freeze()
            return view
        }
        return (fused, views)
    }

    guard linears.allSatisfy({ !($0 is QuantizedLinear) }) else { return nil }
    let first = linears[0]
    guard linears.allSatisfy({ p in
        p.bias == nil
            && p.weight.ndim == 2
            && p.weight.dim(1) == first.weight.dim(1)
            && p.weight.dtype == first.weight.dtype
    }) else {
        return nil
    }

    let fusedWeight = concatenated(linears.map(\.weight), axis: 0)
    eval(fusedWeight)
    let fused = Linear(weight: fusedWeight, bias: nil)
    fused.freeze()

    var start = 0
    let views: [Linear] = linears.map { p in
        let end = start + p.weight.dim(0)
        defer { start = end }
        let view = Linear(weight: fusedWeight[start ..< end], bias: nil)
        view.freeze()
        return view
    }
    return (fused, views)
}

// MARK: - Configuration

public struct Qwen4MoEConfiguration: Codable, Sendable {
    var modelType: String
    var text: Qwen4MoETextConfiguration

    enum CodingKeys: String, CodingKey {
        case modelType = "model_type"
        case text = "text_config"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.modelType =
            try container.decodeIfPresent(String.self, forKey: .modelType) ?? "qwen4_moe"
        self.text = try container.decode(Qwen4MoETextConfiguration.self, forKey: .text)
    }
}

struct Qwen4MoETextConfiguration: Codable, Sendable {
    var hiddenSize: Int
    var hiddenLayers: Int
    var attentionHeads: Int
    var kvHeads: Int
    var headDim: Int
    var vocabularySize: Int
    var rmsNormEps: Float
    var ropeParameters: [String: StringOrNumber]
    var eosTokenIds: StringOrNumber
    var numExperts: Int
    var numExpertsPerTok: Int
    var moeIntermediateSize: Int
    var sharedExpertIntermediateSize: Int
    var linearNumKeyHeads: Int
    var linearNumValueHeads: Int
    var linearKeyHeadDim: Int
    var linearValueHeadDim: Int
    var linearConvKernelDim: Int
    var hcCount: Int
    var hcLowrank: Int
    var indexerHeads: Int
    var indexerKVHeads: Int
    var indexerHeadDim: Int
    var indexerBudget: Int
    var indexerCompressRatio: Int
    var ngramSize: Int
    var headsPerNgram: Int
    var ngramVocabSizeBase: Int
    var pleEmbedDim: Int
    var pleLayerIds: [Int]
    var pleConvKernelSize: Int
    var seed: Int
    var layerTypes: [String]
    var fullAttentionInterval: Int
    var outputGateType: String
    var hiddenAct: String
    var tieWordEmbeddings: Bool

    var ropeTheta: Float = 0
    var partialRotaryFactor: Float = 1
    var eosTokenId: Int = 0

    enum CodingKeys: String, CodingKey {
        case hiddenSize = "hidden_size"
        case hiddenLayers = "num_hidden_layers"
        case attentionHeads = "num_attention_heads"
        case kvHeads = "num_key_value_heads"
        case headDim = "head_dim"
        case vocabularySize = "vocab_size"
        case rmsNormEps = "rms_norm_eps"
        case ropeParameters = "rope_parameters"
        case eosTokenIds = "eos_token_id"
        case numExperts = "num_experts"
        case numExpertsPerTok = "num_experts_per_tok"
        case moeIntermediateSize = "moe_intermediate_size"
        case sharedExpertIntermediateSize = "shared_expert_intermediate_size"
        case linearNumKeyHeads = "linear_num_key_heads"
        case linearNumValueHeads = "linear_num_value_heads"
        case linearKeyHeadDim = "linear_key_head_dim"
        case linearValueHeadDim = "linear_value_head_dim"
        case linearConvKernelDim = "linear_conv_kernel_dim"
        case hcCount = "hc_count"
        case hcLowrank = "hc_lowrank"
        case indexerHeads = "indexer_n_heads"
        case indexerKVHeads = "indexer_kv_heads"
        case indexerHeadDim = "indexer_head_dim"
        case indexerBudget = "indexer_budget"
        case indexerCompressRatio = "indexer_compress_ratio"
        case ngramSize = "ngram_size"
        case headsPerNgram = "heads_per_ngram"
        case ngramVocabSizeBase = "ngram_vocab_size_base"
        case pleEmbedDim = "ple_embed_dim"
        case pleLayerIds = "ple_layer_ids"
        case pleConvKernelSize = "ple_conv_kernel_size"
        case seed
        case layerTypes = "layer_types"
        case fullAttentionInterval = "full_attention_interval"
        case outputGateType = "output_gate_type"
        case hiddenAct = "hidden_act"
        case tieWordEmbeddings = "tie_word_embeddings"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hiddenSize = try c.decode(Int.self, forKey: .hiddenSize)
        hiddenLayers = try c.decode(Int.self, forKey: .hiddenLayers)
        attentionHeads = try c.decode(Int.self, forKey: .attentionHeads)
        kvHeads = try c.decode(Int.self, forKey: .kvHeads)
        headDim = try c.decode(Int.self, forKey: .headDim)
        vocabularySize = try c.decode(Int.self, forKey: .vocabularySize)
        rmsNormEps = try c.decode(Float.self, forKey: .rmsNormEps)
        ropeParameters = try c.decode([String: StringOrNumber].self, forKey: .ropeParameters)
        eosTokenIds = try c.decode(StringOrNumber.self, forKey: .eosTokenIds)
        numExperts = try c.decode(Int.self, forKey: .numExperts)
        numExpertsPerTok = try c.decode(Int.self, forKey: .numExpertsPerTok)
        moeIntermediateSize = try c.decode(Int.self, forKey: .moeIntermediateSize)
        sharedExpertIntermediateSize = try c.decode(Int.self, forKey: .sharedExpertIntermediateSize)
        linearNumKeyHeads = try c.decode(Int.self, forKey: .linearNumKeyHeads)
        linearNumValueHeads = try c.decode(Int.self, forKey: .linearNumValueHeads)
        linearKeyHeadDim = try c.decode(Int.self, forKey: .linearKeyHeadDim)
        linearValueHeadDim = try c.decode(Int.self, forKey: .linearValueHeadDim)
        linearConvKernelDim = try c.decode(Int.self, forKey: .linearConvKernelDim)
        hcCount = try c.decode(Int.self, forKey: .hcCount)
        hcLowrank = try c.decode(Int.self, forKey: .hcLowrank)
        indexerHeads = try c.decode(Int.self, forKey: .indexerHeads)
        indexerKVHeads = try c.decode(Int.self, forKey: .indexerKVHeads)
        indexerHeadDim = try c.decode(Int.self, forKey: .indexerHeadDim)
        indexerBudget = try c.decode(Int.self, forKey: .indexerBudget)
        indexerCompressRatio = try c.decode(Int.self, forKey: .indexerCompressRatio)
        ngramSize = try c.decode(Int.self, forKey: .ngramSize)
        headsPerNgram = try c.decode(Int.self, forKey: .headsPerNgram)
        ngramVocabSizeBase = try c.decode(Int.self, forKey: .ngramVocabSizeBase)
        pleEmbedDim = try c.decode(Int.self, forKey: .pleEmbedDim)
        pleLayerIds = try c.decode([Int].self, forKey: .pleLayerIds)
        pleConvKernelSize = try c.decodeIfPresent(Int.self, forKey: .pleConvKernelSize) ?? 4
        seed = try c.decodeIfPresent(Int.self, forKey: .seed) ?? 1234
        fullAttentionInterval = try c.decodeIfPresent(Int.self, forKey: .fullAttentionInterval) ?? 4
        hiddenAct = try c.decodeIfPresent(String.self, forKey: .hiddenAct) ?? "silu"
        outputGateType = try c.decodeIfPresent(String.self, forKey: .outputGateType) ?? hiddenAct
        tieWordEmbeddings = try c.decodeIfPresent(Bool.self, forKey: .tieWordEmbeddings) ?? false

        layerTypes = try c.decodeIfPresent([String].self, forKey: .layerTypes) ?? []
        if layerTypes.isEmpty {
            let interval = fullAttentionInterval
            layerTypes = (0 ..< hiddenLayers).map {
                ($0 + 1) % interval == 0 ? "full_attention" : "linear_attention"
            }
        }

        guard let theta = ropeParameters["rope_theta"]?.asFloat() else {
            throw DecodingError.dataCorruptedError(
                forKey: .ropeParameters, in: c,
                debugDescription: "rope_parameters needs a numeric rope_theta")
        }
        ropeTheta = theta
        partialRotaryFactor = ropeParameters["partial_rotary_factor"]?.asFloat() ?? 1

        switch eosTokenIds {
        case .int(let id):
            eosTokenId = id
        case .ints(let ids) where !ids.isEmpty:
            eosTokenId = ids[0]
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .eosTokenIds, in: c,
                debugDescription: "eos_token_id must be an integer or a nonempty integer list")
        }
    }
}

extension Qwen4MoEConfiguration: ModelConfigurationValidating {
    public func validateModelConfiguration() throws {
        let args = text
        func invalid(_ message: String) -> ModelFactoryError {
            .invalidConfiguration("qwen4_moe: \(message)")
        }
        guard args.layerTypes.count == args.hiddenLayers else {
            throw invalid("layer_types has \(args.layerTypes.count) entries for \(args.hiddenLayers) layers")
        }
        let kinds = Set(args.layerTypes)
        guard kinds == ["linear_attention", "full_attention"] else {
            throw invalid("layer_types must mix linear_attention and full_attention layers, got \(kinds.sorted())")
        }
        for id in args.pleLayerIds {
            guard (1 ... args.hiddenLayers).contains(id),
                args.layerTypes[id - 1] == "linear_attention"
            else {
                throw invalid("ple_layer_ids entry \(id) is not a linear_attention layer (1-based)")
            }
        }
        guard args.indexerKVHeads == 1 else {
            throw invalid("indexer_kv_heads must be 1, got \(args.indexerKVHeads)")
        }
        guard args.indexerCompressRatio > 0, args.indexerBudget >= args.indexerCompressRatio else {
            throw invalid("indexer_budget must hold at least one indexer_compress_ratio block")
        }
        guard args.ngramSize >= 2, args.headsPerNgram > 0 else {
            throw invalid("ngram_size must be at least 2 and heads_per_ngram positive")
        }
        let ngramHeads = (args.ngramSize - 1) * args.headsPerNgram
        guard args.pleEmbedDim % ngramHeads == 0 else {
            throw invalid("ple_embed_dim must divide into \(ngramHeads) n-gram heads")
        }
    }
}

// MARK: - Norms

private final class Qwen4MoERMSNorm: Module, UnaryLayer {
    let weight: MLXArray
    let eps: Float
    let groupSize: Int?

    init(dimensions: Int, groupSize: Int? = nil, eps: Float) {
        self.weight = MLXArray.ones([dimensions])
        self.eps = eps
        self.groupSize = groupSize
        super.init()
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        guard let groupSize else {
            return MLXFast.rmsNorm(x, weight: weight, eps: eps)
        }
        let shape = x.shape
        let grouped = x.reshaped(Array(shape.dropLast()) + [-1, groupSize])
        return MLXFast.rmsNorm(grouped, weight: .mlxNone, eps: eps).reshaped(shape) * weight
    }
}

private final class Qwen4MoERMSNormGated: Module {
    let weight: MLXArray
    let eps: Float
    let sigmoidGate: Bool

    init(dimensions: Int, activation: String, eps: Float) {
        self.weight = MLXArray.ones([dimensions])
        self.eps = eps
        self.sigmoidGate = activation == "sigmoid"
        super.init()
    }

    func callAsFunction(_ x: MLXArray, gate: MLXArray) -> MLXArray {
        let out = MLXFast.rmsNorm(x, weight: weight, eps: eps)
        let gate = gate.asType(.float32)
        return (out * (sigmoidGate ? sigmoid(gate) : silu(gate))).asType(x.dtype)
    }
}

// MARK: - QSA sparse attention

private final class Qwen4MoEIndexerKeyCache: BaseKVCache, AuxiliaryKVCache {
    override class var serializedClassName: String? { "MLXWorker.Qwen4MoEIndexerKeyCache" }

    private static let registration: Void = {
        try! registerKVCacheType(Qwen4MoEIndexerKeyCache.self)
    }()

    static func register() {
        _ = registration
    }

    override class func restore(state: [MLXArray], metaState: [String]) throws -> any KVCache {
        guard metaState == [""], state.count <= 1 else {
            throw CorruptState()
        }
        let cache = Qwen4MoEIndexerKeyCache()
        if !state.isEmpty {
            cache.state = state
        }
        return cache
    }

    private struct CorruptState: LocalizedError {
        var errorDescription: String? {
            "Corrupt prompt cache: Qwen4MoEIndexerKeyCache holds at most one array."
        }
    }

    private var keys: MLXArray?
    private var pooled: MLXArray?
    private var pooledCount = 0
    private var pooledRatio = 1
    private let step = 256

    override init() {
        Self.register()
        super.init()
    }

    private func reserve(_ buffer: MLXArray?, used: Int, for new: MLXArray) -> MLXArray {
        if let buffer, used + new.dim(1) <= buffer.dim(1) {
            return buffer
        }
        let steps = (step + new.dim(1) - 1) / step
        let grown = MLXArray.zeros([new.dim(0), steps * step, new.dim(2)], dtype: new.dtype)
        guard var current = buffer else {
            return grown
        }
        if used % step != 0 {
            current = current[0..., ..<used, 0...]
        }
        return concatenated([current, grown], axis: 1)
    }

    func append(_ newKeys: MLXArray) -> MLXArray {
        let previous = offset
        keys = reserve(keys, used: previous, for: newKeys)
        offset += newKeys.dim(1)
        keys![0..., previous ..< offset, 0...] = newKeys
        return keys![0..., ..<offset, 0...]
    }

    func pooledBlocks(ratio: Int, pool: (MLXArray, Int) -> MLXArray) -> MLXArray {
        if ratio != pooledRatio {
            pooledRatio = ratio
            pooledCount = 0
        }
        let blockCount = offset / ratio
        if blockCount > pooledCount, let keys {
            let first = pooledCount
            let new = pool(keys[0..., (first * ratio) ..< (blockCount * ratio), 0...], first)
            pooled = reserve(pooled, used: first, for: new)
            pooled![0..., first ..< blockCount, 0...] = new
            pooledCount = blockCount
        }
        guard let pooled else {
            preconditionFailure("Qwen4MoEIndexerKeyCache has no complete block")
        }
        return pooled[0..., ..<blockCount, 0...]
    }

    override func innerState() -> [MLXArray] {
        [keys, pooled].compactMap { $0 }
    }

    override var state: [MLXArray] {
        get {
            guard let keys else { return [] }
            return offset == keys.dim(1) ? [keys] : [keys[0..., ..<offset, 0...]]
        }
        set {
            precondition(newValue.count <= 1, "Qwen4MoEIndexerKeyCache state holds one array")
            keys = newValue.first
            offset = keys?.dim(1) ?? 0
            pooled = nil
            pooledCount = 0
        }
    }

    override var isTrimmable: Bool { true }

    @discardableResult
    override func trim(_ n: Int) -> Int {
        let trimmed = Swift.min(Swift.max(n, 0), offset)
        offset -= trimmed
        pooledCount = Swift.min(pooledCount, offset / pooledRatio)
        return trimmed
    }

    override func copy() -> any KVCache {
        let new = Qwen4MoEIndexerKeyCache()
        let s = state
        if !s.isEmpty {
            new.state = s.map { $0[.ellipsis] }
        }
        if let pooled, pooledCount > 0 {
            new.pooled = pooled[0..., ..<pooledCount, 0...]
            new.pooledCount = pooledCount
            new.pooledRatio = pooledRatio
        }
        return new
    }

    override func update(keys: MLXArray, values: MLXArray) -> (MLXArray, MLXArray) {
        preconditionFailure("Qwen4MoEIndexerKeyCache stores indexer keys; use append(_:)")
    }
}

private final class Qwen4MoEQSAIndexer: Module {
    let heads: Int
    let headDim: Int
    let tokenBudget: Int
    let compressRatio: Int
    let blockTopK: Int

    @ModuleInfo(key: "index_qk_proj") var indexQKProj: Linear
    @ModuleInfo(key: "q_layernorm") var qLayerNorm: Qwen4MoERMSNorm
    @ModuleInfo(key: "k_layernorm") var kLayerNorm: Qwen4MoERMSNorm
    let rope: RoPE
    let blockRope: RoPE

    init(_ args: Qwen4MoETextConfiguration) {
        heads = args.indexerHeads
        headDim = args.indexerHeadDim
        tokenBudget = args.indexerBudget
        compressRatio = args.indexerCompressRatio
        blockTopK = tokenBudget / compressRatio
        _indexQKProj.wrappedValue = Linear(
            args.hiddenSize, (heads + args.indexerKVHeads) * headDim, bias: false)
        _qLayerNorm.wrappedValue = Qwen4MoERMSNorm(dimensions: headDim, eps: args.rmsNormEps)
        _kLayerNorm.wrappedValue = Qwen4MoERMSNorm(dimensions: headDim, eps: args.rmsNormEps)
        let rotaryDim = Int(Float(args.headDim) * args.partialRotaryFactor)
        rope = RoPE(dimensions: rotaryDim, base: args.ropeTheta)
        blockRope = RoPE(dimensions: rotaryDim, base: args.ropeTheta, scale: Float(compressRatio))
        super.init()
    }

    private func pool(_ keys: MLXArray, first: Int) -> MLXArray {
        let blocks = keys.reshaped(keys.dim(0), -1, compressRatio, headDim)
        let pooled = blocks.asType(.float32).mean(axis: 2).asType(keys.dtype)
        return blockRope(kLayerNorm(pooled), offset: first)
    }

    func callAsFunction(_ x: MLXArray, cache: Qwen4MoEIndexerKeyCache?) -> MLXArray? {
        callFromProjectedQK(indexQKProj(x), batch: x.dim(0), seq: x.dim(1), cache: cache)
    }

    func callFromProjectedQK(
        _ qk: MLXArray, batch B: Int, seq S: Int, cache: Qwen4MoEIndexerKeyCache?
    ) -> MLXArray? {
        let r = compressRatio
        let split = heads * headDim
        let q = qk[.ellipsis, ..<split].reshaped(B, S, heads, headDim)
        var rawK = qk[.ellipsis, split...].reshaped(B, S, headDim)

        let offset = cache?.offset ?? 0
        if let cache {
            rawK = cache.append(rawK)
        }
        let kvLength = rawK.dim(1)

        if kvLength <= tokenBudget {
            return nil
        }

        let blockCount = kvLength / r
        let pooled =
            cache?.pooledBlocks(ratio: r, pool: pool)
            ?? pool(rawK[0..., ..<(blockCount * r), 0...], first: 0)

        let queries = rope(qLayerNorm(q).transposed(0, 2, 1, 3), offset: offset)

        var scores = einsum(
            "bhsd,bnd->bsnh", queries.asType(.float32), pooled.asType(.float32))
        scores = maximum(scores, 0).sum(axis: -1) / Float(headDim).squareRoot()

        let queryPositions = MLXArray(Int32(offset)) + MLXArray(Int32(0) ..< Int32(S))
        let completeBlocks = floorDivide(maximum(queryPositions + 1, 0), r)
        let visible = broadcast(
            MLXArray(Int32(0) ..< Int32(blockCount)) .< completeBlocks[0..., .newAxis],
            to: [B, S, blockCount])
        scores = MLX.where(visible, scores, MLXArray(-Float.infinity))

        let k = Swift.min(blockTopK, blockCount)
        let top = stopGradient(argPartition(-scores, kth: k - 1, axis: -1)[.ellipsis, ..<k])
        let picked = takeAlong(visible, top, axis: -1)

        var tokens =
            top[.ellipsis, .newAxis].asType(.int32) * Int32(r) + MLXArray(Int32(0) ..< Int32(r))
        tokens = MLX.where(picked[.ellipsis, .newAxis], tokens, MLXArray(Int32(kvLength)))
        tokens = tokens.reshaped(B, S, -1)
        var keep = MLXArray.zeros([B, S, kvLength + 1], dtype: .bool)
        keep = putAlong(
            keep, tokens, values: broadcast(MLXArray(true), to: tokens.shape), axis: -1)
        keep = keep[.ellipsis, ..<kvLength]

        let ownStart = completeBlocks * Int32(r)
        let columns = MLXArray(Int32(0) ..< Int32(kvLength))
        let queryColumns = MLXArray(Int32(kvLength - S) ..< Int32(kvLength))[0..., .newAxis]
        let own = (columns .>= ownStart[0..., .newAxis]) .&& (columns .<= queryColumns)
        return expandedDimensions(keep .|| own, axis: 1)
    }
}

private final class Qwen4MoEAttention: Module {
    let heads: Int
    let kvHeads: Int
    let headDim: Int
    let scale: Float
    let qDim: Int
    let kDim: Int
    let vDim: Int
    let idxDim: Int

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: Qwen4MoERMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: Qwen4MoERMSNorm
    @ModuleInfo(key: "indexer") var indexer: Qwen4MoEQSAIndexer
    let rope: RoPE

    private var fusedQKVI: Linear?
    private var fusedQKV: Linear?

    init(_ args: Qwen4MoETextConfiguration) {
        heads = args.attentionHeads
        kvHeads = args.kvHeads
        headDim = args.headDim
        scale = pow(Float(headDim), -0.5)
        qDim = heads * headDim * 2
        kDim = kvHeads * headDim
        vDim = kvHeads * headDim
        idxDim = (args.indexerHeads + args.indexerKVHeads) * args.indexerHeadDim
        let d = args.hiddenSize
        _qProj.wrappedValue = Linear(d, qDim, bias: false)
        _kProj.wrappedValue = Linear(d, kDim, bias: false)
        _vProj.wrappedValue = Linear(d, vDim, bias: false)
        _oProj.wrappedValue = Linear(heads * headDim, d, bias: false)
        _qNorm.wrappedValue = Qwen4MoERMSNorm(dimensions: headDim, eps: args.rmsNormEps)
        _kNorm.wrappedValue = Qwen4MoERMSNorm(dimensions: headDim, eps: args.rmsNormEps)
        _indexer.wrappedValue = Qwen4MoEQSAIndexer(args)
        rope = RoPE(
            dimensions: Int(Float(args.headDim) * args.partialRotaryFactor), base: args.ropeTheta)
        super.init()
    }

    var extraTraceState: [Module] {
        [fusedQKVI, fusedQKV].compactMap { $0 }
    }

    @discardableResult
    func prepareFusedProjections() -> Bool {
        if let result = fuseLinears([qProj, kProj, vProj, indexer.indexQKProj]) {
            fusedQKVI = result.fused
            _ = try? update(
                modules: ModuleChildren(values: [
                    "q_proj": .value(result.views[0]),
                    "k_proj": .value(result.views[1]),
                    "v_proj": .value(result.views[2]),
                ]), verify: [])
            _ = try? indexer.update(
                modules: ModuleChildren(values: [
                    "index_qk_proj": .value(result.views[3]),
                ]), verify: [])
            return true
        }
        if let result = fuseLinears([qProj, kProj, vProj]) {
            fusedQKV = result.fused
            _ = try? update(
                modules: ModuleChildren(values: [
                    "q_proj": .value(result.views[0]),
                    "k_proj": .value(result.views[1]),
                    "v_proj": .value(result.views[2]),
                ]), verify: [])
            return true
        }
        return false
    }

    func projectPreRope(_ x: MLXArray) -> (
        queries: MLXArray, gate: MLXArray, keys: MLXArray, values: MLXArray, indexerQK: MLXArray
    ) {
        let B = x.dim(0)
        let S = x.dim(1)
        let rawQ: MLXArray
        let rawK: MLXArray
        let rawV: MLXArray
        let indexerQK: MLXArray
        if let fusedQKVI {
            let p = fusedQKVI(x)
            let kEnd = qDim + kDim
            let vEnd = kEnd + vDim
            rawQ = p[0..., 0..., ..<qDim]
            rawK = p[0..., 0..., qDim ..< kEnd]
            rawV = p[0..., 0..., kEnd ..< vEnd]
            indexerQK = p[0..., 0..., vEnd...]
        } else if let fusedQKV {
            let p = fusedQKV(x)
            let kEnd = qDim + kDim
            rawQ = p[0..., 0..., ..<qDim]
            rawK = p[0..., 0..., qDim ..< kEnd]
            rawV = p[0..., 0..., kEnd...]
            indexerQK = indexer.indexQKProj(x)
        } else {
            rawQ = qProj(x)
            rawK = kProj(x)
            rawV = vProj(x)
            indexerQK = indexer.indexQKProj(x)
        }
        let qSplit = rawQ.reshaped(B, S, heads, -1).split(parts: 2, axis: -1)
        let gate = qSplit[1].reshaped(B, S, -1)
        let queries = qNorm(qSplit[0]).transposed(0, 2, 1, 3)
        let keys = kNorm(rawK.reshaped(B, S, kvHeads, -1)).transposed(0, 2, 1, 3)
        let values = rawV.reshaped(B, S, kvHeads, -1).transposed(0, 2, 1, 3)
        return (queries, gate, keys, values, indexerQK)
    }

    func callAsFunction(
        _ x: MLXArray, mask: MLXFast.ScaledDotProductAttentionMaskMode, cache: CacheList?
    ) -> MLXArray {
        let B = x.dim(0)
        let S = x.dim(1)
        let kvCache = cache?[0]
        let indexerCache = cache.map { list -> Qwen4MoEIndexerKeyCache in
            guard let keys = list[1] as? Qwen4MoEIndexerKeyCache else {
                preconditionFailure("qwen4_moe attention cache must come from newCache(parameters:)")
            }
            return keys
        }

        let (qPre, gate, kPre, values, indexerQK) = projectPreRope(x)
        let offset = kvCache?.ropeOffset
        let queries = applyRotaryPosition(rope, to: qPre, offset: offset)
        let keys = applyRotaryPosition(rope, to: kPre, offset: offset)
        let sparse = indexer.callFromProjectedQK(indexerQK, batch: B, seq: S, cache: indexerCache)

        let output = attentionWithCacheUpdate(
            queries: queries, keys: keys, values: values, cache: kvCache, scale: scale,
            mask: sparse.map { .array($0) } ?? mask)
        return oProj(output.transposed(0, 2, 1, 3).reshaped(B, S, -1) * sigmoid(gate))
    }
}

// MARK: - Gated DeltaNet

private func keepLast(_ x: MLXArray, n: Int, lengths: MLXArray?) -> MLXArray {
    guard let lengths else {
        return contiguous(x[0..., (x.dim(1) - n)...])
    }
    var positions =
        clip(lengths, min: 0, max: x.dim(1) - n)[0..., .newAxis] + MLXArray(Int32(0) ..< Int32(n))
    if x.ndim == 3 {
        positions = positions[.ellipsis, .newAxis]
    }
    return takeAlong(x, positions, axis: 1)
}

private final class Qwen4MoEGatedDeltaNet: Module {
    let numValueHeads: Int
    let numKeyHeads: Int
    let keyHeadDim: Int
    let valueHeadDim: Int
    let keyDim: Int
    let valueDim: Int
    let convKernelSize: Int
    let convDim: Int

    @ModuleInfo(key: "conv1d") var conv1d: Conv1d
    @ModuleInfo(key: "in_proj_qkv") var inProjQKV: Linear
    @ModuleInfo(key: "in_proj_z") var inProjZ: Linear
    @ModuleInfo(key: "in_proj_b") var inProjB: Linear
    @ModuleInfo(key: "in_proj_a") var inProjA: Linear
    @ParameterInfo(key: "dt_bias") var dtBias: MLXArray
    @ParameterInfo(key: "A_log") var aLog: MLXArray
    @ModuleInfo(key: "norm") var norm: Qwen4MoERMSNormGated
    @ModuleInfo(key: "out_proj") var outProj: Linear

    private var fusedAll: Linear?
    private var fusedQKVZ: Linear?
    private var fusedBA: Linear?

    init(_ args: Qwen4MoETextConfiguration) {
        numValueHeads = args.linearNumValueHeads
        numKeyHeads = args.linearNumKeyHeads
        keyHeadDim = args.linearKeyHeadDim
        valueHeadDim = args.linearValueHeadDim
        keyDim = keyHeadDim * numKeyHeads
        valueDim = valueHeadDim * numValueHeads
        convKernelSize = args.linearConvKernelDim
        convDim = keyDim * 2 + valueDim
        let d = args.hiddenSize

        _conv1d.wrappedValue = Conv1d(
            inputChannels: convDim, outputChannels: convDim, kernelSize: convKernelSize,
            padding: 0, groups: convDim, bias: false)
        _inProjQKV.wrappedValue = Linear(d, convDim, bias: false)
        _inProjZ.wrappedValue = Linear(d, valueDim, bias: false)
        _inProjB.wrappedValue = Linear(d, numValueHeads, bias: false)
        _inProjA.wrappedValue = Linear(d, numValueHeads, bias: false)
        _dtBias.wrappedValue = MLXArray.ones([numValueHeads])
        _aLog.wrappedValue = MLXArray.zeros([numValueHeads])
        _norm.wrappedValue = Qwen4MoERMSNormGated(
            dimensions: valueHeadDim, activation: args.outputGateType, eps: args.rmsNormEps)
        _outProj.wrappedValue = Linear(valueDim, d, bias: false)
        super.init()
    }

    var extraTraceState: [Module] {
        [fusedAll, fusedQKVZ, fusedBA].compactMap { $0 }
    }

    @discardableResult
    func prepareFusedProjections() -> Bool {
        if let result = fuseLinears([inProjQKV, inProjZ, inProjB, inProjA]) {
            fusedAll = result.fused
            _ = try? update(
                modules: ModuleChildren(values: [
                    "in_proj_qkv": .value(result.views[0]),
                    "in_proj_z": .value(result.views[1]),
                    "in_proj_b": .value(result.views[2]),
                    "in_proj_a": .value(result.views[3]),
                ]), verify: [])
            return true
        }
        var didFuse = false
        if let result = fuseLinears([inProjQKV, inProjZ]) {
            fusedQKVZ = result.fused
            _ = try? update(
                modules: ModuleChildren(values: [
                    "in_proj_qkv": .value(result.views[0]),
                    "in_proj_z": .value(result.views[1]),
                ]), verify: [])
            didFuse = true
        }
        if let result = fuseLinears([inProjB, inProjA]) {
            fusedBA = result.fused
            _ = try? update(
                modules: ModuleChildren(values: [
                    "in_proj_b": .value(result.views[0]),
                    "in_proj_a": .value(result.views[1]),
                ]), verify: [])
            didFuse = true
        }
        return didFuse
    }

    func zeroStates(batch: Int, dtype: DType) -> (conv: MLXArray, rec: MLXArray) {
        (
            MLXArray.zeros([batch, convKernelSize - 1, convDim], dtype: dtype),
            MLXArray.zeros([batch, numValueHeads, valueHeadDim, keyHeadDim], dtype: .float32)
        )
    }

    private func projectInputs(_ x: MLXArray, batch B: Int, sequence S: Int) -> (
        qkv: MLXArray, z: MLXArray, b: MLXArray, a: MLXArray
    ) {
        if let fusedAll {
            let p = fusedAll(x)
            let zEnd = convDim + valueDim
            let bEnd = zEnd + numValueHeads
            return (
                p[0..., 0..., ..<convDim],
                p[0..., 0..., convDim ..< zEnd].reshaped(B, S, numValueHeads, valueHeadDim),
                p[0..., 0..., zEnd ..< bEnd],
                p[0..., 0..., bEnd...]
            )
        }
        let qkv: MLXArray
        let z: MLXArray
        if let fusedQKVZ {
            let p = fusedQKVZ(x)
            qkv = p[0..., 0..., ..<convDim]
            z = p[0..., 0..., convDim...].reshaped(B, S, numValueHeads, valueHeadDim)
        } else {
            qkv = inProjQKV(x)
            z = inProjZ(x).reshaped(B, S, numValueHeads, valueHeadDim)
        }
        let b: MLXArray
        let a: MLXArray
        if let fusedBA {
            let p = fusedBA(x)
            b = p[0..., 0..., ..<numValueHeads]
            a = p[0..., 0..., numValueHeads...]
        } else {
            b = inProjB(x)
            a = inProjA(x)
        }
        return (qkv, z, b, a)
    }

    private func decodeConv(convState: MLXArray, qkv: MLXArray) -> (conv: MLXArray, state: MLXArray) {
        var acc =
            convState[0..., 0, 0...].asType(.float32)
            * conv1d.weight[0..., 0, 0].asType(.float32)
        for tap in 1 ..< convKernelSize {
            let row = tap < convKernelSize - 1 ? convState[0..., tap, 0...] : qkv[0..., 0, 0...]
            acc = acc + row.asType(.float32) * conv1d.weight[0..., tap, 0].asType(.float32)
        }
        return (
            acc.asType(qkv.dtype).reshaped(convState.dim(0), 1, convDim),
            concatenated([convState[0..., 1..., 0...], qkv], axis: 1)
        )
    }

    private func generalConv(
        convState: MLXArray, qkv: MLXArray, lengths: MLXArray?
    ) -> (conv: MLXArray, state: MLXArray) {
        let convInput = concatenated([convState, qkv], axis: 1)
        let state = keepLast(convInput, n: convKernelSize - 1, lengths: lengths)
        return (conv1d(convInput), state)
    }

    func forward(
        _ x: MLXArray,
        convState: MLXArray,
        recState: MLXArray?,
        mask: MLXArray?,
        lengths: MLXArray?
    ) -> (output: MLXArray, convState: MLXArray, recurrentState: MLXArray) {
        let B = x.dim(0)
        let S = x.dim(1)
        var (mixedQKV, z, b, a) = projectInputs(x, batch: B, sequence: S)

        if let mask {
            mixedQKV = MLX.where(
                mask[.ellipsis, .newAxis], mixedQKV, MLXArray(0, dtype: mixedQKV.dtype))
        }

        let fusedDecode =
            S == 1 && mask == nil && lengths == nil
            && (mixedQKV.dtype == .float16 || mixedQKV.dtype == .bfloat16)
        let (convPre, newConvState) =
            fusedDecode
            ? decodeConv(convState: convState, qkv: mixedQKV)
            : generalConv(convState: convState, qkv: mixedQKV, lengths: lengths)
        let convOut = silu(convPre)

        let qkv = MLX.split(convOut, indices: [keyDim, 2 * keyDim], axis: -1)
        var q = qkv[0].reshaped(B, S, numKeyHeads, keyHeadDim)
        var k = qkv[1].reshaped(B, S, numKeyHeads, keyHeadDim)
        let v = qkv[2].reshaped(B, S, numValueHeads, valueHeadDim)

        let invScale = pow(Float(keyHeadDim), -0.5)
        let qkEps = 1e-6 * invScale * invScale
        q =
            MLXArray(invScale * invScale).asType(q.dtype)
            * MLXFast.rmsNorm(q, weight: .mlxNone, eps: qkEps)
        k = MLXArray(invScale).asType(k.dtype) * MLXFast.rmsNorm(k, weight: .mlxNone, eps: qkEps)

        let (out, state) = gatedDeltaUpdate(
            q: q, k: k, v: v, a: a, b: b, aLog: aLog, dtBias: dtBias,
            state: recState, mask: mask, useKernel: !training)
        return (outProj(norm(out, gate: z).reshaped(B, S, -1)), newConvState, state)
    }

    func forwardVerify(
        _ x: MLXArray,
        convState: MLXArray,
        recState: MLXArray
    ) -> (output: MLXArray, convInput: MLXArray, stateHist: MLXArray) {
        let B = x.dim(0)
        let S = x.dim(1)
        let (mixedQKV, z, b, a) = projectInputs(x, batch: B, sequence: S)

        let convInput = concatenated([convState, mixedQKV], axis: 1)
        let convOut = silu(conv1d(convInput))

        let qkv = MLX.split(convOut, indices: [keyDim, 2 * keyDim], axis: -1)
        var q = qkv[0].reshaped(B, S, numKeyHeads, keyHeadDim)
        var k = qkv[1].reshaped(B, S, numKeyHeads, keyHeadDim)
        let v = qkv[2].reshaped(B, S, numValueHeads, valueHeadDim)

        let invScale = pow(Float(keyHeadDim), -0.5)
        let qkEps = 1e-6 * invScale * invScale
        q =
            MLXArray(invScale * invScale).asType(q.dtype)
            * MLXFast.rmsNorm(q, weight: .mlxNone, eps: qkEps)
        k = MLXArray(invScale).asType(k.dtype) * MLXFast.rmsNorm(k, weight: .mlxNone, eps: qkEps)

        let (out, stateHist) = qwen4GatedDeltaCheckpointed(
            q: q, k: k, v: v, a: a, b: b, aLog: aLog, dtBias: dtBias, state: recState)
        return (outProj(norm(out, gate: z).reshaped(B, S, -1)), convInput, stateHist)
    }

    func callAsFunction(_ x: MLXArray, mask: MLXArray?, cache: ArraysCache?) -> MLXArray {
        let convState = cache?[0] ?? zeroStates(batch: x.dim(0), dtype: x.dtype).conv
        let (out, newConvState, newRecState) = forward(
            x, convState: convState, recState: cache?[1], mask: mask, lengths: cache?.currentLengths)
        if let cache {
            cache[0] = newConvState
            cache[1] = newRecState
            cache.advance(x.dim(1))
            cache.offset += x.dim(1)
        }
        return out
    }
}

// MARK: - MoE

private final class Qwen4MoEMLP: Module, UnaryLayer {
    let hiddenDimensions: Int
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    private var fusedGateUp: Linear?

    init(dimensions: Int, hiddenDimensions: Int) {
        self.hiddenDimensions = hiddenDimensions
        _gateProj.wrappedValue = Linear(dimensions, hiddenDimensions, bias: false)
        _upProj.wrappedValue = Linear(dimensions, hiddenDimensions, bias: false)
        _downProj.wrappedValue = Linear(hiddenDimensions, dimensions, bias: false)
        super.init()
    }

    var extraTraceState: [Module] {
        fusedGateUp.map { [$0] } ?? []
    }

    @discardableResult
    func prepareFusedProjections() -> Bool {
        guard let result = fuseLinears([gateProj, upProj]) else { return false }
        fusedGateUp = result.fused
        _ = try? update(
            modules: ModuleChildren(values: [
                "gate_proj": .value(result.views[0]),
                "up_proj": .value(result.views[1]),
            ]), verify: [])
        return true
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        if let fusedGateUp {
            let p = fusedGateUp(x)
            return downProj(
                compiledSiluProduct(p[.ellipsis, ..<hiddenDimensions], p[.ellipsis, hiddenDimensions...]))
        }
        return downProj(compiledSiluProduct(gateProj(x), upProj(x)))
    }
}

private final class Qwen4MoESparseMoeBlock: Module, UnaryLayer {
    let topK: Int

    @ModuleInfo(key: "gate") var gate: Linear
    @ModuleInfo(key: "switch_mlp") var switchMLP: FusedGateUpSwitchGLU
    @ModuleInfo(key: "shared_expert") var sharedExpert: Qwen4MoEMLP
    @ModuleInfo(key: "shared_expert_gate") var sharedExpertGate: Linear

    private lazy var compiledForward = CompiledTrace<Qwen4MoESparseMoeBlock>(
        state: { [$0] + $0.extraTraceState },
        body: { block, arguments in [block.forward(arguments[0])] }
    )

    init(_ args: Qwen4MoETextConfiguration) {
        topK = args.numExpertsPerTok
        _gate.wrappedValue = Linear(args.hiddenSize, args.numExperts, bias: false)
        _switchMLP.wrappedValue = FusedGateUpSwitchGLU(
            inputDims: args.hiddenSize, hiddenDims: args.moeIntermediateSize,
            numExperts: args.numExperts)
        _sharedExpert.wrappedValue = Qwen4MoEMLP(
            dimensions: args.hiddenSize, hiddenDimensions: args.sharedExpertIntermediateSize)
        _sharedExpertGate.wrappedValue = Linear(args.hiddenSize, 1, bias: false)
        super.init()
    }

    var extraTraceState: [Module] {
        sharedExpert.extraTraceState
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        if x.dim(1) == 1 {
            return compiledForward(self, x)
        }
        return forward(x)
    }

    func forward(_ x: MLXArray) -> MLXArray {
        let logits = gate(x.asType(.float32))
        let indices: MLXArray
        let weights: MLXArray
        if topK == 8, let fused = qwen4FusedRouterTopK(logits) {
            indices = fused.indices
            weights = fused.weights
        } else {
            indices = stopGradient(
                argPartition(-logits, kth: topK - 1, axis: -1)[.ellipsis, ..<topK])
            weights = softmax(takeAlong(logits, indices, axis: -1), axis: -1)
        }
        let routed = weightedExpertSum(switchMLP(x, indices), weights).asType(x.dtype)
        return routed + sigmoid(sharedExpertGate(x)) * sharedExpert(x)
    }
}

// MARK: - Hyper-connections

private final class Qwen4MoEGatedResidual: Module {
    let hc: Int
    let d: Int
    let lowrank: Int
    let useCombine: Bool

    @ModuleInfo(key: "hc_norm") var hcNorm: Qwen4MoERMSNorm
    @ModuleInfo(key: "input_mix_weight_down") var inputMixWeightDown: Linear
    @ModuleInfo(key: "input_mix_weight_up") var inputMixWeightUp: Linear

    init(_ args: Qwen4MoETextConfiguration, useCombine: Bool = true) {
        hc = args.hcCount
        d = args.hiddenSize
        lowrank = args.hcLowrank
        self.useCombine = useCombine
        let hcDim = hc * d
        _hcNorm.wrappedValue = Qwen4MoERMSNorm(dimensions: hcDim, groupSize: d, eps: args.rmsNormEps)
        _inputMixWeightDown.wrappedValue = Linear(
            hcDim, lowrank + (useCombine ? hc : 0), bias: false)
        _inputMixWeightUp.wrappedValue = Linear(lowrank, hcDim, bias: false)
        super.init()
    }

    func mixFromNormed(_ normed: MLXArray) -> (mixed: MLXArray, inject: MLXArray?) {
        let down = inputMixWeightDown(normed)
        let wUp = inputMixWeightUp(silu(down[.ellipsis, ..<lowrank] / Float(hc)))
        let mixed: MLXArray
        if let fused = qwen4FusedHCMix(up: wUp, normed: normed, hc: hc, d: d) {
            mixed = fused
        } else {
            let prefix = Array(wUp.shape.dropLast())
            let w = sigmoid(wUp).reshaped(prefix + [hc, d])
            mixed = (w * normed.reshaped(prefix + [hc, d])).mean(axis: -2)
        }
        guard useCombine else { return (mixed, nil) }
        return (mixed, 2 * sigmoid(down[.ellipsis, lowrank...] / Float(hc)))
    }

    func injectAndCall(
        hyper: MLXArray, branch: MLXArray, inject: MLXArray
    ) -> (hyperOut: MLXArray, mixed: MLXArray, nextInject: MLXArray?) {
        if let fused = qwen4FusedInjectAndHCNorm(
            hyper: hyper, branch: branch, inject: inject, weight: hcNorm.weight,
            hc: hc, d: d, eps: hcNorm.eps)
        {
            let (mixed, nextInject) = mixFromNormed(fused.normed)
            return (fused.hyperOut, mixed, nextInject)
        }
        let h1 = injectResidual(hyper, branch, inject)
        let (mixed, nextInject) = self(h1)
        return (h1, mixed, nextInject)
    }

    func callAsFunction(_ hyper: MLXArray) -> (mixed: MLXArray, inject: MLXArray?) {
        let normed = qwen4FusedHCNorm(hyper, weight: hcNorm.weight, hc: hc, d: d, eps: hcNorm.eps) ?? hcNorm(hyper)
        return mixFromNormed(normed)
    }
}

private func injectResidual(_ hyper: MLXArray, _ x: MLXArray, _ inject: MLXArray) -> MLXArray {
    hyper
        + (x[.ellipsis, .newAxis, 0...] * inject[.ellipsis, .newAxis])
        .reshaped(Array(x.shape.dropLast()) + [-1])
}

// MARK: - N-gram embedding (PLE)

private enum Qwen4MoENGramHash {
    static let gamma: UInt64 = 0x9E37_79B9_7F4A_7C15
    static let m1: UInt64 = 0xBF58_476D_1CE4_E5B9
    static let m2: UInt64 = 0x94D0_49BB_1331_11EB
    static let layerSeedPrime = 10007

    static func splitmix64(_ value: UInt64) -> UInt64 {
        var v = value &+ gamma
        v = (v ^ (v >> 30)) &* m1
        v = (v ^ (v >> 27)) &* m2
        return v ^ (v >> 31)
    }

    static func multipliers(vocabularySize: Int, ngramSize: Int, seed: Int) -> [Int64] {
        let half = UInt64(Swift.max(1, Int.max / Swift.max(vocabularySize, 1) / 2))
        let seed = UInt64(bitPattern: Int64(seed))
        return (0 ..< ngramSize).map { i in
            Int64(2 * (splitmix64(seed &+ gamma &* UInt64(i + 1)) % half) + 1)
        }
    }

    static func isPrime(_ v: Int) -> Bool {
        if v < 2 { return false }
        if v % 2 == 0 { return v == 2 }
        var d = 3
        while d * d <= v {
            if v % d == 0 { return false }
            d += 2
        }
        return true
    }

    static func primes(from start: Int, skipping skip: Int, count: Int) -> [Int] {
        var result: [Int] = []
        var seen = 0
        var candidate = start
        while result.count < count {
            if isPrime(candidate) {
                if seen >= skip { result.append(candidate) }
                seen += 1
            }
            candidate += 1
        }
        return result
    }
}

private final class Qwen4MoENGramEmbedding: Module {
    let ngramSize: Int
    let headsPerNgram: Int
    let ngramHeads: Int
    let eosTokenId: Int
    let headVocabSizes: [Int]

    @ModuleInfo(key: "ngram_embedding") var ngramEmbedding: [Embedding]

    let _mults: MLXArray
    let _sizes: MLXArray
    let _offsets: MLXArray

    init(_ args: Qwen4MoETextConfiguration, pleLayerIndex: Int) {
        ngramSize = args.ngramSize
        headsPerNgram = args.headsPerNgram
        ngramHeads = (ngramSize - 1) * headsPerNgram
        eosTokenId = args.eosTokenId
        let headDim = args.pleEmbedDim / ngramHeads

        let sizes = Qwen4MoENGramHash.primes(
            from: args.ngramVocabSizeBase, skipping: pleLayerIndex * ngramHeads,
            count: ngramHeads)
        headVocabSizes = sizes
        _ngramEmbedding.wrappedValue = sizes.map {
            Embedding(embeddingCount: $0, dimensions: headDim)
        }

        let multipliers = Qwen4MoENGramHash.multipliers(
            vocabularySize: args.vocabularySize, ngramSize: ngramSize,
            seed: args.seed + Qwen4MoENGramHash.layerSeedPrime * pleLayerIndex)
        _mults = MLXArray(multipliers)
        _sizes = MLXArray(sizes.map(Int64.init))
        _offsets = MLXArray(sizes.indices.map { Int64(sizes[..<$0].reduce(0, +)) })
        super.init()
    }

    private func ngramTokens(_ history: MLXArray) -> [MLXArray] {
        let n = ngramSize
        let new = history.dim(1) - (n - 1)
        var tokens = [history[0..., (n - 1)...], history[0..., (n - 2) ..< (n - 2 + new)]]
        for s in 2 ..< n {
            let older = history[0..., (n - 1 - s) ..< (n - 1 - s + new)]
            tokens.append(
                MLX.where(tokens.last! .== eosTokenId, MLXArray(Int64(eosTokenId)), older))
        }
        return tokens
    }

    func callAsFunction(_ ids: MLXArray, cache: ArraysCache?) -> MLXArray {
        let n = ngramSize
        let previous =
            cache?[3].map { $0 ^ eosTokenId }
            ?? MLXArray.full(
                [ids.dim(0), n - 1], values: MLXArray(eosTokenId), dtype: ids.dtype)
        let history = concatenated([previous, ids], axis: 1)
        if let cache {
            cache[3] = keepLast(history, n: n - 1, lengths: cache.currentLengths) ^ eosTokenId
        }

        let tokens = ngramTokens(history.asType(.int64))

        var mixed = tokens[0] * _mults[0]
        var rows: [MLXArray] = []
        for s in 1 ..< n {
            mixed = mixed ^ (tokens[s] * _mults[s])
            let lo = (s - 1) * headsPerNgram
            rows.append(mixed[.ellipsis, .newAxis] % _sizes[lo ..< (lo + headsPerNgram)])
        }
        let hashed = concatenated(rows, axis: -1)

        return concatenated(
            ngramEmbedding.enumerated().map { h, table in table(hashed[.ellipsis, h]) },
            axis: -1)
    }

    func rebuiltConstant(_ name: String) -> MLXArray? {
        switch name {
        case "layer_multipliers": _mults
        case "ngram_heads_vocab_sizes": _sizes
        case "ngram_heads_offsets": _offsets
        default: nil
        }
    }
}

private final class Qwen4MoEPLELayer: Module {
    let d: Int
    let hc: Int
    let shortConvStateLength: Int

    @ModuleInfo(key: "ple_embedding") var pleEmbedding: Qwen4MoENGramEmbedding
    @ModuleInfo(key: "key_proj") var keyProj: Linear
    @ModuleInfo(key: "value_proj") var valueProj: Linear
    @ModuleInfo(key: "norm_key") var normKey: Qwen4MoERMSNorm
    @ModuleInfo(key: "norm_query") var normQuery: Qwen4MoERMSNorm
    @ModuleInfo(key: "norm_conv") var normConv: Qwen4MoERMSNorm
    @ModuleInfo(key: "conv1d") var conv1d: Conv1d

    init(_ args: Qwen4MoETextConfiguration, pleLayerIndex: Int) {
        d = args.hiddenSize
        hc = args.hcCount
        let hcDim = d * hc
        let k = args.pleConvKernelSize
        let dilation = args.ngramSize
        shortConvStateLength = (k - 1) * dilation
        _pleEmbedding.wrappedValue = Qwen4MoENGramEmbedding(args, pleLayerIndex: pleLayerIndex)
        _keyProj.wrappedValue = Linear(args.pleEmbedDim, hcDim, bias: false)
        _valueProj.wrappedValue = Linear(args.pleEmbedDim, d, bias: false)
        _normKey.wrappedValue = Qwen4MoERMSNorm(dimensions: hcDim, groupSize: d, eps: args.rmsNormEps)
        _normQuery.wrappedValue = Qwen4MoERMSNorm(dimensions: hcDim, groupSize: d, eps: args.rmsNormEps)
        _normConv.wrappedValue = Qwen4MoERMSNorm(dimensions: hcDim, groupSize: d, eps: args.rmsNormEps)
        _conv1d.wrappedValue = Conv1d(
            inputChannels: hcDim, outputChannels: hcDim, kernelSize: k, dilation: dilation,
            groups: hcDim, bias: false)
        super.init()
    }

    private func shortConv(_ x: MLXArray, cache: ArraysCache?) -> MLXArray {
        let n = shortConvStateLength
        let state = cache?[2] ?? MLXArray.zeros([x.dim(0), n, x.dim(-1)], dtype: x.dtype)
        let full = concatenated([state, x], axis: 1)
        if let cache {
            cache[2] = keepLast(full, n: n, lengths: cache.currentLengths)
        }
        return silu(conv1d(full))
    }

    func callWithCheckpoints(
        _ hidden: MLXArray, ids: MLXArray, cache: ArraysCache,
        layerIndex: Int, checkpoints: Qwen4MoESpeculativeCheckpoints
    ) -> MLXArray {
        let nGram = pleEmbedding.ngramSize
        let eosId = pleEmbedding.eosTokenId
        let previousIds =
            cache[3].map { $0 ^ eosId }
            ?? MLXArray.full([ids.dim(0), nGram - 1], values: MLXArray(eosId), dtype: ids.dtype)
        let history = concatenated([previousIds, ids], axis: 1)
        checkpoints.pleNGramHistory[layerIndex] = (history, nGram - 1, eosId)

        let embedding = pleEmbedding(ids, cache: cache)
        let prefix = Array(hidden.shape.dropLast())
        let key = normKey(keyProj(embedding)).reshaped(prefix + [hc, d])
        let value = valueProj(embedding)
        let query = normQuery(hidden).reshaped(prefix + [hc, d])

        var gate = (key * query).sum(axis: -1, keepDims: true) / Float(d).squareRoot()
        gate = sqrt(maximum(abs(gate), Float(1e-6))) * sign(gate)
        let gated = (sigmoid(gate) * value[.ellipsis, .newAxis, 0...]).reshaped(prefix + [-1])

        let normedGated = normConv(gated)
        let nConv = shortConvStateLength
        let convState = cache[2] ?? MLXArray.zeros([normedGated.dim(0), nConv, normedGated.dim(-1)], dtype: normedGated.dtype)
        let fullConv = concatenated([convState, normedGated], axis: 1)
        checkpoints.pleConvInput[layerIndex] = (fullConv, nConv)
        cache[2] = keepLast(fullConv, n: nConv, lengths: nil)
        return gated + silu(conv1d(fullConv))
    }

    func callAsFunction(
        _ hidden: MLXArray, ids: MLXArray, cache: ArraysCache?, mask: MLXArray?
    ) -> MLXArray {
        var ids = ids
        if let mask {
            ids = MLX.where(mask, ids, MLXArray(pleEmbedding.eosTokenId, dtype: ids.dtype))
        }
        let embedding = pleEmbedding(ids, cache: cache)

        let prefix = Array(hidden.shape.dropLast())
        let key = normKey(keyProj(embedding)).reshaped(prefix + [hc, d])
        let value = valueProj(embedding)
        let query = normQuery(hidden).reshaped(prefix + [hc, d])

        var gate = (key * query).sum(axis: -1, keepDims: true) / Float(d).squareRoot()
        gate = sqrt(maximum(abs(gate), Float(1e-6))) * sign(gate)
        var gated = (sigmoid(gate) * value[.ellipsis, .newAxis, 0...]).reshaped(prefix + [-1])
        if let mask {
            gated = MLX.where(mask[.ellipsis, .newAxis], gated, MLXArray(0, dtype: gated.dtype))
        }

        return gated + shortConv(normConv(gated), cache: cache)
    }
}

// MARK: - Decoder Layer (CompiledTrace decode fusion)

private final class Qwen4MoEDecoderLayer: Module {
    let isLinear: Bool

    @ModuleInfo(key: "linear_attn") var linearAttn: Qwen4MoEGatedDeltaNet?
    @ModuleInfo(key: "self_attn") var selfAttn: Qwen4MoEAttention?
    @ModuleInfo(key: "mlp") var mlp: Qwen4MoESparseMoeBlock
    @ModuleInfo(key: "ple") var ple: Qwen4MoEPLELayer?
    @ModuleInfo(key: "attn_hyper_connection") var attnHyperConnection: Qwen4MoEGatedResidual
    @ModuleInfo(key: "mlp_hyper_connection") var mlpHyperConnection: Qwen4MoEGatedResidual

    private lazy var compiledLinearLayer = CompiledTrace<Qwen4MoEDecoderLayer>(
        state: { [$0] + $0.extraTraceState },
        body: { layer, arguments in
            let (out, newConvState, newRecState) = layer.linearLayerBody(
                h: arguments[0], convState: arguments[1], recState: arguments[2])
            return [out, newConvState, newRecState]
        }
    )

    private lazy var compiledLinearVerify = CompiledTrace<Qwen4MoEDecoderLayer>(
        state: { [$0] + $0.extraTraceState },
        body: { layer, arguments in
            let (out, convInput, stateHist) = layer.linearVerifyBody(
                h: arguments[0], convState: arguments[1], recState: arguments[2])
            return [out, convInput, stateHist]
        }
    )

    private lazy var compiledAttentionPre = CompiledTrace<Qwen4MoEDecoderLayer>(
        state: { [$0] + $0.extraTraceState },
        body: { layer, arguments in
            let (inject, queries, gate, keys, values, indexerQK) = layer.attentionPreBody(
                h: arguments[0])
            return [inject, queries, gate, keys, values, indexerQK]
        }
    )

    private lazy var compiledAttentionPost = CompiledTrace<Qwen4MoEDecoderLayer>(
        state: { [$0] + $0.extraTraceState },
        body: { layer, arguments in
            [
                layer.attentionPostBody(
                    h: arguments[0], injectAttn: arguments[1], attention: arguments[2],
                    gate: arguments[3])
            ]
        }
    )

    init(_ args: Qwen4MoETextConfiguration, layerIndex: Int) {
        isLinear = args.layerTypes[layerIndex] == "linear_attention"
        if isLinear {
            _linearAttn.wrappedValue = Qwen4MoEGatedDeltaNet(args)
        } else {
            _selfAttn.wrappedValue = Qwen4MoEAttention(args)
        }
        _mlp.wrappedValue = Qwen4MoESparseMoeBlock(args)
        if let pleIndex = args.pleLayerIds.firstIndex(of: layerIndex + 1) {
            _ple.wrappedValue = Qwen4MoEPLELayer(args, pleLayerIndex: pleIndex)
        }
        _attnHyperConnection.wrappedValue = Qwen4MoEGatedResidual(args)
        _mlpHyperConnection.wrappedValue = Qwen4MoEGatedResidual(args)
        super.init()
    }

    var extraTraceState: [Module] {
        (linearAttn?.extraTraceState ?? [])
            + (selfAttn?.extraTraceState ?? [])
            + mlp.extraTraceState
    }

    func callAsFunction(
        _ h: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        convMask: MLXArray?,
        cache: KVCache?,
        ids: MLXArray,
        layerIndex: Int = 0,
        checkpoints: Qwen4MoESpeculativeCheckpoints? = nil
    ) -> MLXArray {
        var h = h
        if convMask == nil {
            if checkpoints == nil, h.dim(1) == 1 {
                if isLinear, let arrays = cache as? ArraysCache, arrays.currentLengths == nil {
                    if let ple {
                        h = h + ple(h, ids: ids, cache: arrays, mask: nil)
                    }
                    return decodeLinearLayer(h, cache: arrays)
                }
                if !isLinear, let list = cache as? CacheList {
                    return decodeAttentionLayer(h, mask: mask, cache: list)
                }
            } else if let checkpoints, h.dim(1) <= 8 {
                if isLinear, let arrays = cache as? ArraysCache, arrays.currentLengths == nil {
                    if let ple {
                        h = h + ple.callWithCheckpoints(h, ids: ids, cache: arrays, layerIndex: layerIndex, checkpoints: checkpoints)
                    }
                    return verifyLinearLayer(h, cache: arrays, layerIndex: layerIndex, checkpoints: checkpoints)
                }
                if !isLinear, let list = cache as? CacheList {
                    return decodeAttentionLayer(h, mask: mask, cache: list)
                }
            } else if checkpoints == nil, !isLinear, h.dim(1) <= 8, let list = cache as? CacheList {
                return decodeAttentionLayer(h, mask: mask, cache: list)
            }
        }

        if isLinear {
            let cache = cache.map { cache -> ArraysCache in
                guard let arrays = cache as? ArraysCache else {
                    preconditionFailure("qwen4_moe linear cache must come from newCache(parameters:)")
                }
                return arrays
            }
            if let checkpoints, let arrays = cache {
                if let ple {
                    h = h + ple.callWithCheckpoints(h, ids: ids, cache: arrays, layerIndex: layerIndex, checkpoints: checkpoints)
                }
                return verifyLinearLayer(h, cache: arrays, layerIndex: layerIndex, checkpoints: checkpoints)
            }
            if let ple {
                h = h + ple(h, ids: ids, cache: cache, mask: convMask)
            }
            let (x, inject) = attnHyperConnection(h)
            h = injectResidual(h, linearAttn!(x, mask: convMask, cache: cache), inject!)
        } else {
            let cache = cache.map { cache -> CacheList in
                guard let list = cache as? CacheList else {
                    preconditionFailure("qwen4_moe attention cache must come from newCache(parameters:)")
                }
                return list
            }
            let (x, inject) = attnHyperConnection(h)
            h = injectResidual(h, selfAttn!(x, mask: mask, cache: cache), inject!)
        }

        let (x, inject) = mlpHyperConnection(h)
        return injectResidual(h, mlp(x), inject!)
    }

    private func decodeLinearLayer(_ h: MLXArray, cache: ArraysCache) -> MLXArray {
        let zero = linearAttn!.zeroStates(batch: h.dim(0), dtype: h.dtype)
        let convState = cache[0] ?? zero.conv
        let recState = cache[1] ?? zero.rec
        let out = compiledLinearLayer(self, [h, convState, recState])
        cache[0] = out[1]
        cache[1] = out[2]
        cache.advance(1)
        cache.offset += 1
        return out[0]
    }

    private func verifyLinearLayer(
        _ h: MLXArray, cache: ArraysCache, layerIndex: Int, checkpoints: Qwen4MoESpeculativeCheckpoints
    ) -> MLXArray {
        let lin = linearAttn!
        let zero = lin.zeroStates(batch: h.dim(0), dtype: h.dtype)
        let convState = cache[0] ?? zero.conv
        let recState = cache[1] ?? zero.rec
        let out = compiledLinearVerify(self, [h, convState, recState])
        let nKeep = lin.convKernelSize - 1
        checkpoints.linearConvInput[layerIndex] = (out[1], nKeep)
        checkpoints.linearRecHist[layerIndex] = out[2]
        cache.offset += h.dim(1)
        return out[0]
    }

    private func linearVerifyBody(
        h: MLXArray, convState: MLXArray, recState: MLXArray
    ) -> (MLXArray, MLXArray, MLXArray) {
        let (x, injectAttn) = attnHyperConnection(h)
        let (r, convInput, stateHist) = linearAttn!.forwardVerify(
            x, convState: convState, recState: recState)
        let (h1, xMlp, injectMlp) = mlpHyperConnection.injectAndCall(
            hyper: h, branch: r, inject: injectAttn!)
        let h2 = injectResidual(h1, mlp.forward(xMlp), injectMlp!)
        return (h2, convInput, stateHist)
    }

    private func decodeAttentionLayer(
        _ h: MLXArray, mask: MLXFast.ScaledDotProductAttentionMaskMode, cache: CacheList
    ) -> MLXArray {
        let attn = selfAttn!
        let kvCache = cache[0]
        guard let indexerCache = cache[1] as? Qwen4MoEIndexerKeyCache else {
            preconditionFailure("qwen4_moe attention cache must come from newCache(parameters:)")
        }
        let pre = compiledAttentionPre(self, [h])
        let offset = kvCache.ropeOffset
        let queries = applyRotaryPosition(attn.rope, to: pre[1], offset: offset)
        let keys = applyRotaryPosition(attn.rope, to: pre[3], offset: offset)
        let sparse = attn.indexer.callFromProjectedQK(
            pre[5], batch: h.dim(0), seq: h.dim(1), cache: indexerCache)
        let attention = attentionWithCacheUpdate(
            queries: queries, keys: keys, values: pre[4], cache: kvCache, scale: attn.scale,
            mask: sparse.map { .array($0) } ?? mask)
        return compiledAttentionPost(self, [h, pre[0], attention, pre[2]])[0]
    }

    private func linearLayerBody(
        h: MLXArray, convState: MLXArray, recState: MLXArray
    ) -> (MLXArray, MLXArray, MLXArray) {
        let (x, injectAttn) = attnHyperConnection(h)
        let (r, newConvState, newRecState) = linearAttn!.forward(
            x, convState: convState, recState: recState, mask: nil, lengths: nil)
        let (h1, xMlp, injectMlp) = mlpHyperConnection.injectAndCall(
            hyper: h, branch: r, inject: injectAttn!)
        let h2 = injectResidual(h1, mlp.forward(xMlp), injectMlp!)
        return (h2, newConvState, newRecState)
    }

    private func attentionPreBody(
        h: MLXArray
    ) -> (MLXArray, MLXArray, MLXArray, MLXArray, MLXArray, MLXArray) {
        let (x, injectAttn) = attnHyperConnection(h)
        let (queries, gate, keys, values, indexerQK) = selfAttn!.projectPreRope(x)
        return (injectAttn!, queries, gate, keys, values, indexerQK)
    }

    private func attentionPostBody(
        h: MLXArray, injectAttn: MLXArray, attention: MLXArray, gate: MLXArray
    ) -> MLXArray {
        let B = h.dim(0)
        let S = h.dim(1)
        let r = selfAttn!.oProj(attention.transposed(0, 2, 1, 3).reshaped(B, S, -1) * sigmoid(gate))
        let (h1, xMlp, injectMlp) = mlpHyperConnection.injectAndCall(
            hyper: h, branch: r, inject: injectAttn)
        return injectResidual(h1, mlp.forward(xMlp), injectMlp!)
    }
}

// MARK: - Qwen4 Lightning MTP Module

public final class Qwen4MoEMTPModule: Module {
    let hiddenSize: Int
    let hcCount: Int

    @ModuleInfo(key: "pre_fc_norm_embedding") private var preFCNormEmbedding: Qwen4MoERMSNorm
    @ModuleInfo(key: "pre_fc_norm_hidden") private var preFCNormHidden: Qwen4MoERMSNorm
    @ModuleInfo(key: "fc_embedding") private var fcEmbedding: Linear
    @ModuleInfo(key: "fc_hidden") private var fcHidden: Linear
    @ModuleInfo(key: "layers") fileprivate var layers: [Qwen4MoEDecoderLayer]
    @ModuleInfo(key: "hyper_connection_mixer") private var hyperConnectionMixer: Qwen4MoEGatedResidual

    private lazy var compiledFuse = CompiledTrace<Qwen4MoEMTPModule> { mod, args in
        [mod.fuseInputsUncompiled(tokenEmbeddings: args[0], hiddenStates: args[1])]
    }

    private lazy var compiledMix = CompiledTrace<Qwen4MoEMTPModule> { mod, args in
        [mod.hyperConnectionMixer(args[0]).mixed]
    }

    init(_ args: Qwen4MoETextConfiguration) {
        hiddenSize = args.hiddenSize
        hcCount = args.hcCount
        let hcDim = hcCount * hiddenSize
        _preFCNormEmbedding.wrappedValue = Qwen4MoERMSNorm(
            dimensions: hiddenSize, groupSize: nil, eps: args.rmsNormEps)
        _preFCNormHidden.wrappedValue = Qwen4MoERMSNorm(
            dimensions: hcDim, groupSize: nil, eps: args.rmsNormEps)
        _fcEmbedding.wrappedValue = Linear(hiddenSize, hiddenSize, bias: false)
        _fcHidden.wrappedValue = Linear(hiddenSize, hiddenSize, bias: false)

        var layerCfg = args
        layerCfg.hiddenLayers = 1
        layerCfg.layerTypes = ["full_attention"]
        layerCfg.fullAttentionInterval = 1
        layerCfg.pleLayerIds = []
        _layers.wrappedValue = [Qwen4MoEDecoderLayer(layerCfg, layerIndex: 0)]
        _hyperConnectionMixer.wrappedValue = Qwen4MoEGatedResidual(layerCfg, useCombine: false)
        super.init()
    }

    public func newCache() -> [KVCache] {
        layers.map { _ in CacheList(KVCacheSimple(), Qwen4MoEIndexerKeyCache()) }
    }

    @discardableResult
    func prepareFusedProjections() -> Int {
        var count = 0
        for layer in layers {
            if let attn = layer.selfAttn, attn.prepareFusedProjections() { count += 1 }
            if layer.mlp.sharedExpert.prepareFusedProjections() { count += 1 }
        }
        return count
    }

    private func fuseInputsUncompiled(
        tokenEmbeddings: MLXArray, hiddenStates: MLXArray
    ) -> MLXArray {
        let projEmb = fcEmbedding(preFCNormEmbedding(tokenEmbeddings))
        let prefix = Array(hiddenStates.shape.dropLast())
        let hiddenStreams = preFCNormHidden(hiddenStates).reshaped(prefix + [hcCount, hiddenSize])
        let projHid = fcHidden(hiddenStreams)
        return (projEmb[.ellipsis, .newAxis, 0...] + projHid).reshaped(hiddenStates.shape)
    }

    public func callAsFunction(
        hiddenStates: MLXArray,
        nextTokenIds: MLXArray,
        embedTokens: Embedding,
        cache: [KVCache]
    ) -> (mixed: MLXArray, hyperStates: MLXArray) {
        let emb = embedTokens(nextTokenIds)
        var h: MLXArray
        if hiddenStates.dim(1) <= 6 {
            h = compiledFuse(self, [emb, hiddenStates])[0]
        } else {
            h = fuseInputsUncompiled(tokenEmbeddings: emb, hiddenStates: hiddenStates)
        }
        let attnCache = (cache[0] as? CacheList)?[0]
        let mask = createAttentionMask(h: h, cache: attnCache)
        for (i, layer) in layers.enumerated() {
            h = layer(h, mask: mask, convMask: nil, cache: cache[i], ids: nextTokenIds)
        }
        let mixed = h.dim(1) <= 6 ? compiledMix(self, h) : hyperConnectionMixer(h).mixed
        return (mixed, h)
    }
}

// MARK: - Model

private final class Qwen4MoEModelInner: Module {
    let hc: Int
    let firstAttention: Int
    let firstLinear: Int

    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    let layers: [Qwen4MoEDecoderLayer]
    @ModuleInfo(key: "hyper_connection_mixer") var hyperConnectionMixer: Qwen4MoEGatedResidual

    private lazy var compiledFinalMix = CompiledTrace<Qwen4MoEModelInner> { inner, args in
        [inner.hyperConnectionMixer(args[0]).mixed]
    }

    init(_ args: Qwen4MoETextConfiguration) {
        hc = args.hcCount
        firstAttention = args.layerTypes.firstIndex(of: "full_attention")!
        firstLinear = args.layerTypes.firstIndex(of: "linear_attention")!
        _embedTokens.wrappedValue = Embedding(
            embeddingCount: args.vocabularySize, dimensions: args.hiddenSize)
        layers = (0 ..< args.hiddenLayers).map { Qwen4MoEDecoderLayer(args, layerIndex: $0) }
        _hyperConnectionMixer.wrappedValue = Qwen4MoEGatedResidual(args, useCombine: false)
        super.init()
    }

    func forwardWithHyper(
        _ ids: MLXArray, cache: [KVCache]?, checkpoints: Qwen4MoESpeculativeCheckpoints? = nil
    ) -> (mixed: MLXArray, hyperStates: MLXArray) {
        var h = embedTokens(ids)

        let attentionCache = (cache?[firstAttention] as? CacheList)?[0]
        let mask = createAttentionMask(h: h, cache: attentionCache)
        let convMask = (cache?[firstLinear] as? ArraysCache)?.makeMask(N: h.dim(1))

        h = tiled(h, repetitions: [1, 1, hc])
        for (i, layer) in layers.enumerated() {
            h = layer(
                h, mask: mask, convMask: convMask, cache: cache?[i], ids: ids,
                layerIndex: i, checkpoints: checkpoints)
        }
        let mixed = h.dim(1) <= 8 ? compiledFinalMix(self, h) : hyperConnectionMixer(h).mixed
        return (mixed, h)
    }

    func callAsFunction(_ ids: MLXArray, cache: [KVCache]?) -> MLXArray {
        forwardWithHyper(ids, cache: cache).mixed
    }
}

public final class Qwen4MoEModel: Module, LLMModel, KVCacheDimensionProvider {
    public let vocabularySize: Int
    public let kvHeads: [Int]
    public var kvCacheStart: KVCacheStart { .deferred }

    let configuration: Qwen4MoETextConfiguration
    @ModuleInfo(key: "model") private var model: Qwen4MoEModelInner
    @ModuleInfo(key: "lm_head") private var lmHead: Linear?
    @ModuleInfo(key: "mtp") public var mtp: Qwen4MoEMTPModule?

    public var embedTokens: Embedding { model.embedTokens }

    public init(_ args: Qwen4MoEConfiguration) {
        let text = args.text
        configuration = text
        vocabularySize = text.vocabularySize
        kvHeads = Array(repeating: text.kvHeads, count: text.hiddenLayers)
        _model.wrappedValue = Qwen4MoEModelInner(text)
        if !text.tieWordEmbeddings {
            _lmHead.wrappedValue = Linear(text.hiddenSize, text.vocabularySize, bias: false)
        }
        Qwen4MoEIndexerKeyCache.register()
        super.init()
    }

    @discardableResult
    public func prepareFusedProjections() -> (gdn: Int, attn: Int, mlp: Int, mtp: Int) {
        var gdnCount = 0
        var attnCount = 0
        var mlpCount = 0
        for layer in model.layers {
            if let lin = layer.linearAttn, lin.prepareFusedProjections() { gdnCount += 1 }
            if let attn = layer.selfAttn, attn.prepareFusedProjections() { attnCount += 1 }
            if layer.mlp.sharedExpert.prepareFusedProjections() { mlpCount += 1 }
        }
        let mtpCount = mtp?.prepareFusedProjections() ?? 0
        return (gdnCount, attnCount, mlpCount, mtpCount)
    }

    public func projectLogits(_ mixed: MLXArray) -> MLXArray {
        if let lmHead {
            return lmHead(mixed)
        }
        return model.embedTokens.asLinear(mixed)
    }

    public func forwardWithHyper(
        _ inputs: MLXArray, cache: [KVCache]?, checkpoints: Qwen4MoESpeculativeCheckpoints? = nil
    ) -> (logits: MLXArray, hyperStates: MLXArray) {
        let (mixed, hyper) = model.forwardWithHyper(inputs, cache: cache, checkpoints: checkpoints)
        return (projectLogits(mixed), hyper)
    }

    public func callAsFunction(_ inputs: MLXArray, cache: [KVCache]?) -> MLXArray {
        projectLogits(model(inputs, cache: cache))
    }

    public func newCache(parameters: GenerateParameters?) throws -> [KVCache] {
        if let maxKV = parameters?.maxKVSize {
            throw KVCacheConfigurationError.incompatibleCapacity(
                expected: maxKV, count: model.layers.count { !$0.isLinear })
        }
        return model.layers.map { layer in
            if layer.isLinear {
                return ArraysCache(size: layer.ple == nil ? 2 : 4)
            }
            return CacheList(KVCacheSimple(), Qwen4MoEIndexerKeyCache())
        }
    }

    public var excludedCheckpointNamespaces: [String] {
        ["model.visual", "visual", "vision_tower"]
    }

    public func sanitize(weights: [String: MLXArray]) throws -> [String: MLXArray] {
        try prepareCheckpoint(.init(weights: weights)).weights
    }

    public func prepareCheckpoint(_ checkpoint: ModelCheckpoint) throws -> ModelCheckpoint {
        let hasMTP = checkpoint.weights.keys.contains {
            $0.hasPrefix("mtp.") || $0.hasPrefix("model.mtp.")
        }
        if hasMTP {
            if mtp == nil {
                _mtp.wrappedValue = Qwen4MoEMTPModule(configuration)
            }
        } else {
            _mtp.wrappedValue = nil
        }

        let fold = checkpoint.weights.keys.contains { key in
            key.hasPrefix("model.language_model.")
                || (key.hasPrefix("language_model.") && key.contains(".ngram_embedding.shards."))
        }

        var checkpoint = try checkpoint.mapNames { Self.checkpointName($0, keepMTP: hasMTP) }
        var weights = configuration.tieWordEmbeddings
            ? checkpoint.weights.filter { !$0.key.hasPrefix("lm_head.") }
            : checkpoint.weights

        for key in weights.keys.sorted() {
            let value = weights[key]!

            if Self.ngramConstants.contains(where: { key.hasSuffix($0) }) {
                try checkNGramConstant(key, value: value)
                weights[key] = nil
                continue
            }

            if key.hasSuffix("mlp.experts.gate_up_proj") {
                let base = key.dropLast("experts.gate_up_proj".count)
                weights[key] = nil
                weights["\(base)switch_mlp.gate_up_proj.weight"] = value
                continue
            }
            if key.hasSuffix("mlp.experts.down_proj") {
                let base = key.dropLast("experts.down_proj".count)
                weights[key] = nil
                weights["\(base)switch_mlp.down_proj.weight"] = value
                continue
            }

            if key.hasSuffix("conv1d.weight"), value.ndim == 3, value.dim(1) == 1 {
                weights[key] = value.transposed(0, 2, 1)
            }
            if fold, Self.foldOne.contains(where: { key.hasSuffix($0) }) {
                weights[key] = value + MLXArray(1, dtype: value.dtype)
            }
        }

        for key in weights.keys.sorted() where key.hasSuffix("switch_mlp.gate_proj.weight") {
            let prefix = key.dropLast("gate_proj.weight".count)
            let gate = "\(prefix)gate_proj"
            let up = "\(prefix)up_proj"
            let gateUp = "\(prefix)gate_up_proj"
            try Self.moveQuantization(&checkpoint, from: [gate, up], to: [gateUp])
            Self.mergeLinears(&weights, [gate, up], target: gateUp)
        }

        for key in weights.keys.sorted() where key.hasSuffix("block_inject_weight.weight") {
            let prefix = key.dropLast("block_inject_weight.weight".count)
            let down = "\(prefix)input_mix_weight_down"
            let inject = "\(prefix)block_inject_weight"
            try Self.moveQuantization(&checkpoint, from: [down, inject], to: [down])
            Self.mergeLinears(&weights, [down, inject], target: down)
        }

        for key in weights.keys.sorted() where key.hasSuffix("ngram_embedding.shards.0.weight") {
            let prefix = String(key.dropLast("shards.0.weight".count))
            let count = weights.keys.count {
                $0.hasPrefix("\(prefix)shards.") && $0.hasSuffix(".weight")
            }
            let sizes = try ngramEmbedding(forKey: key).headVocabSizes
            try Self.moveQuantization(
                &checkpoint, from: (0 ..< count).map { "\(prefix)shards.\($0)" },
                to: sizes.indices.map { "\(prefix)\($0)" })
            for name in ["weight", "scales", "biases"]
            where weights["\(prefix)shards.0.\(name)"] != nil {
                let shards = try (0 ..< count).map { i in
                    guard let shard = weights.removeValue(forKey: "\(prefix)shards.\(i).\(name)")
                    else {
                        throw ModelFactoryError.invalidConfiguration(
                            "qwen4_moe: missing \(prefix)shards.\(i).\(name)")
                    }
                    return shard
                }
                for (h, table) in try Self.splitRows(shards, sizes: sizes).enumerated() {
                    weights["\(prefix)\(h).\(name)"] = table
                }
            }
        }

        checkpoint.weights = weights
        return checkpoint
    }

    private static let foldOne = [
        "q_layernorm.weight", "k_layernorm.weight", "q_norm.weight", "k_norm.weight",
        "hc_norm.weight", "norm_key.weight", "norm_query.weight", "norm_conv.weight",
        "pre_fc_norm_embedding.weight", "pre_fc_norm_hidden.weight",
    ]

    private static let ngramConstants = [
        "ple_embedding.layer_multipliers", "ple_embedding.ngram_heads_vocab_sizes",
        "ple_embedding.ngram_heads_offsets",
    ]

    private static func checkpointName(_ name: String, keepMTP: Bool) -> String? {
        if name.hasSuffix(".ngram_embedding.weight_scale") {
            return nil
        }
        if name.hasPrefix("mtp.") {
            return keepMTP ? name : nil
        }
        if name.hasPrefix("model.mtp.") {
            return keepMTP ? String(name.dropFirst("model.".count)) : nil
        }
        if name.hasPrefix("model.visual.") || name.hasPrefix("visual.")
            || name.hasPrefix("vision_tower.")
        {
            return nil
        }
        var name = name
        if name.hasPrefix("model.language_model.") {
            name = "model." + name.dropFirst("model.language_model.".count)
        } else if name.hasPrefix("language_model.") {
            name.removeFirst("language_model.".count)
        }
        return name.replacing(/\.ngram_embedding\.shard_(\d+)\./) {
            ".ngram_embedding.shards.\($0.1)."
        }
    }

    private func ngramEmbedding(forKey key: String) throws -> Qwen4MoENGramEmbedding {
        let index = key.components(separatedBy: ".layers.").dropFirst().first?
            .split(separator: ".").first.flatMap { Int($0) }
        guard let index, model.layers.indices.contains(index),
            let ple = model.layers[index].ple
        else {
            throw ModelFactoryError.invalidConfiguration(
                "qwen4_moe: \(key) is not in a ple_layer_ids layer")
        }
        return ple.pleEmbedding
    }

    private func checkNGramConstant(_ key: String, value: MLXArray) throws {
        let table = try ngramEmbedding(forKey: key)
        let rebuilt = table.rebuiltConstant(String(key.split(separator: ".").last!))!
        if !arrayEqual(rebuilt, value.asType(rebuilt.dtype)).item(Bool.self) {
            throw ModelFactoryError.invalidConfiguration(
                "qwen4_moe: \(key): the n-gram hash constants rebuilt from the config do not match the checkpoint")
        }
    }

    private static func moveQuantization(
        _ checkpoint: inout ModelCheckpoint, from sources: [String], to destinations: [String]
    ) throws {
        guard var settings = checkpoint.perLayerQuantization, let first = sources.first else {
            return
        }
        let quantization = settings.quantization(layer: first)
        guard sources.allSatisfy({ settings.quantization(layer: $0) == quantization }) else {
            throw ModelFactoryError.invalidConfiguration(
                "qwen4_moe: \(sources.joined(separator: ", ")) are stored as one layer but quantized differently")
        }
        for source in sources {
            settings.perLayerQuantization[source] = nil
        }
        for destination in destinations {
            settings.perLayerQuantization[destination] = quantization.map { .quantize($0) } ?? .skip
        }
        checkpoint.perLayerQuantization = settings
    }

    private static func mergeLinears(
        _ weights: inout [String: MLXArray], _ parts: [String], target: String
    ) {
        for name in ["weight", "scales", "biases"] {
            let keys = parts.map { "\($0).\(name)" }
            if keys.allSatisfy({ weights[$0] != nil }) {
                weights["\(target).\(name)"] = concatenated(
                    keys.map { weights.removeValue(forKey: $0)! }, axis: -2)
            }
        }
    }

    private static func splitRows(_ shards: [MLXArray], sizes: [Int]) throws -> [MLXArray] {
        let rows = shards[0].dim(0)
        guard sizes.reduce(0, +) <= rows * shards.count else {
            throw ModelFactoryError.invalidConfiguration(
                "qwen4_moe: n-gram shards hold \(rows * shards.count) rows, need \(sizes.reduce(0, +))")
        }
        var tables: [MLXArray] = []
        var start = 0
        for size in sizes {
            let end = start + size
            let first = start / rows
            let last = (end - 1) / rows
            let pieces = (first ... last).map { i in
                shards[i][Swift.max(start - i * rows, 0) ..< Swift.min(end - i * rows, rows)]
            }
            tables.append(concatenated(pieces))
            start = end
        }
        return tables
    }
}

extension Qwen4MoEModel: LoRAModel {
    public var loraLayers: [Module] { model.layers }
}

extension Qwen4MoEModel {
    public var toolCallFormat: ToolCallFormat? { .xmlFunction }
    public var reasoningConfig: ReasoningConfig? { QwenReasoningProtocol.tagged }
}
