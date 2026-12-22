import MLX
import MLXNN

// A threadgroup produces 64 prompt rows x 16 hidden columns. Each of its four
// SIMD groups projects 16 rows into all four streams, then folds them in place.
private let qwen4PrefillMix = MLXFast.metalKernel(
    name: "qwen4_hc_prefill_q8",
    inputNames: ["x", "weight", "scales", "biases", "normed"], outputNames: ["out"],
    source: """
    using namespace mpp::tensor_ops;
    constexpr auto desc = matmul2d_descriptor(16, 32, 16, false, true, true,
        matmul2d_descriptor::mode::multiply_accumulate);
    matmul2d<desc, metal::execution_simdgroup> op;
    auto a = op.get_left_input_cooperative_tensor<bfloat, bfloat, float>();
    auto b = op.get_right_input_cooperative_tensor<bfloat, bfloat, float>();
    auto ab = op.get_destination_cooperative_tensor<
        metal::remove_addrspace_t<decltype(a)>, metal::remove_addrspace_t<decltype(b)>, float>();
    auto cd = op.get_destination_cooperative_tensor<
        metal::remove_addrspace_t<decltype(a)>, metal::remove_addrspace_t<decltype(b)>, float>();
    for (int i = 0; i < 16; ++i) { ab[i] = 0; cd[i] = 0; }

    uint lane = thread_index_in_simdgroup;
    uint tid = thread_position_in_threadgroup.x;
    uint column = threadgroup_position_in_grid.x * 16;
    uint row = threadgroup_position_in_grid.y * 64 + simdgroup_index_in_threadgroup * 16;
    // Each lane owns two rows eight apart and four adjacent columns per 16x16 fragment.
    uint r = (lane >> 1 & 3) + (lane >> 4) * 4;
    uint c = (lane & 1) * 4 + (lane & 8);
    uint wrow = column + ((tid >> 1) & 15) + (tid >> 5) * 2048;
    uint halfK = (tid & 1) * 32;
    // Alternate padded banks so the next weight load cannot clobber an in-flight tile.
    threadgroup bfloat tiles[2][64][72];
    for (uint group = 0; group < 4; ++group) {
        threadgroup auto& tile = tiles[group & 1];
        const device uchar4 *q = (const device uchar4 *)weight + wrow * 64 + group * 16 + halfK / 4;
        float scale = float(scales[wrow * 4 + group]);
        float bias = float(biases[wrow * 4 + group]);
        #pragma clang loop unroll(full)
        for (uint i = 0; i < 8; ++i) {
            *(threadgroup bfloat4 *)(&tile[tid >> 1][halfK + i * 4]) = bfloat4(float4(q[i]) * scale + bias);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        #pragma clang loop unroll(full)
        for (uint k = 0; k < 64; k += 16) {
            for (uint i = 0; i < 8; ++i) {
                uint dr = r + (i / 4) * 8;
                uint dc = k + c + i % 4;
                a[i] = x[(row + dr) * 256 + group * 64 + dc];
                b[i] = tile[dr][dc];
                b[i + 8] = tile[dr + 16][dc];
            }
            op.run(a, b, ab);
            for (uint i = 0; i < 8; ++i) {
                uint dr = r + (i / 4) * 8;
                uint dc = k + c + i % 4;
                b[i] = tile[dr + 32][dc];
                b[i + 8] = tile[dr + 48][dc];
            }
            op.run(a, b, cd);
        }
    }
    // Round the gate to BF16 at the same boundary as MLX's quantized matmul.
    for (uint halfRow = 0; halfRow < 2; ++halfRow) {
        uint y = row + r + halfRow * 8;
        uint j = column + c;
        const device bfloat4 *n = (const device bfloat4 *)(normed + y * 8192 + j);
        float4 sum = 0;
        for (uint s = 0; s < 4; ++s) {
            uint start = halfRow * 4 + (s & 1) * 8;
            bfloat4 gate;
            for (uint h = 0; h < 4; ++h) {
                gate[h] = bfloat(s < 2 ? ab[start + h] : cd[start + h]);
            }
            float4 g = 1.0f / (1.0f + metal::exp(-float4(gate)));
            sum += g * float4(n[s * 512]);
        }
        *(device bfloat4 *)(out + y * 2048 + j) = bfloat4(sum * 0.25f);
    }
    """,
    header: "#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>\n")

func qwen4NAXMix(_ x: MLXArray, normed: MLXArray, up: Linear, hc: Int, d: Int) -> MLXArray? {
    // Only dispatch complete tiles on the tested Metal 4.1 path. Decode, partial
    // tiles and other quantizations keep the normal MLX projection + mixer.
    guard Qwen4Fast.enabled, #available(macOS 27, *), hc == 4, d == 2048,
          x.ndim == 3, x.dim(1) >= 128, x.dim(1).isMultiple(of: 64),
          x.dim(0) == 1, x.dim(2) == 256, x.dtype == .bfloat16,
          normed.shape == [1, x.dim(1), 8192], normed.dtype == .bfloat16,
          let bank = up as? QuantizedLinear, bank.mode == .affine,
          bank.groupSize == 64, bank.bits == 8, bank.bias == nil, bank.globalScale == nil,
          bank.weight.dtype == .uint32, bank.weight.shape == [8192, 64],
          bank.scales.dtype == .bfloat16, bank.scales.shape == [8192, 4],
          let biases = bank.biases, biases.dtype == .bfloat16, biases.shape == [8192, 4],
          Device.defaultDevice().deviceType == .gpu else { return nil }
    let rows = x.dim(1)
    return qwen4PrefillMix(
        [x, bank.weight, bank.scales, biases, normed],
        grid: (d / 16 * 128, rows / 64, 1), threadGroup: (128, 1, 1),
        outputShapes: [[1, rows, d]], outputDTypes: [.bfloat16])[0]
}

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
private let qwen4FusedHCMixKernel: MLXFast.MLXFastKernel? = MLXFast.metalKernel(
    name: "qwen4_fused_hc_mix",
    inputNames: ["up", "normed"],
    outputNames: ["out"],
    source: qwen4FusedHCMixSource
)
func qwen4FusedHCMix(up: MLXArray, normed: MLXArray, hc: Int, d: Int) -> MLXArray? {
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
