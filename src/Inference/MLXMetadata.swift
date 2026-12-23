import Darwin
import Foundation

// Reads a bounded MLX model directory (config.json + *.safetensors) without
// following symlinks or loading tensor bytes. Shared by Roster.app and model-admission.
struct MLXMetadata: Equatable, Sendable {
    let modelType: String
    let trainedContext: Int?
    let kvBytesPerToken: Double?
    let supportsQuantizedKV: Bool
    let totalWeightBytes: Int64
    let shardSizes: [Int64]
    let quantizationBits: Int?
    let hasVision: Bool
    let isSparseMoE: Bool

    static func inspect(directory: URL, device: dev_t? = nil, expectedSizes: [Int64]? = nil) -> MLXMetadata? {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        var root = stat()
        guard fstat(fd, &root) == 0, root.st_flags & UInt32(SF_DATALESS) == 0,
              device == nil || device == root.st_dev,
              let config = readJSON(Config.self, name: "config.json", in: fd, device: root.st_dev, limit: 1 << 20),
              let dir = fdopendir(fd) else {
            Darwin.close(fd)
            return nil
        }
        defer { closedir(dir) } // fdopendir took ownership of fd.

        var safetensors: [String] = []
        let suffix = ".safetensors", suffixLength = suffix.utf8.count
        var remaining = 10_000 + 2 // Match folder discovery's limit; readdir also returns "." and "..".
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                guard errno == 0 else { return nil }
                break
            }
            guard remaining > 0 else { return nil }
            remaining -= 1
            let length = Int(entry.pointee.d_namlen)
            guard length >= suffixLength else { continue }
            let valid = withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                let start = bytes.bindMemory(to: CChar.self).baseAddress!
                guard strcasecmp(start.advanced(by: length - suffixLength), suffix) == 0 else { return true }
                guard safetensors.count < (expectedSizes?.count ?? Int.max),
                      let name = String(validatingCString: start) else { return false }
                safetensors.append(name)
                return true
            }
            guard valid else { return nil }
        }
        guard !safetensors.isEmpty, expectedSizes == nil || expectedSizes?.count == safetensors.count else { return nil }
        safetensors.sort()

        var sizes: [Int64] = []
        sizes.reserveCapacity(safetensors.count)
        var total: Int64 = 0
        for (index, name) in safetensors.enumerated() {
            var st = stat()
            guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  ModelFolderGrant.matches(st, device: root.st_dev),
                  st.st_size > 0, expectedSizes == nil || expectedSizes?[index] == st.st_size else { return nil }
            let bytes = Int64(st.st_size)
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            guard !overflow else { return nil }
            total = sum
            sizes.append(bytes)
        }
        return MLXMetadata(
            modelType: config.modelType,
            trainedContext: config.trainedContext,
            kvBytesPerToken: config.kvBytesPerToken,
            supportsQuantizedKV: config.supportsQuantizedKV,
            totalWeightBytes: total,
            shardSizes: sizes,
            quantizationBits: config.quantizationBits,
            hasVision: config.hasVision,
            isSparseMoE: config.isSparseMoE
        )
    }

    struct GenerationConfig: Decodable {
        let temperature: Double, top_p: Double
        let min_p: Double?, repetition_penalty: Double?, do_sample: Bool?
    }

    static func generationConfig(directory: URL, device: dev_t?) -> GenerationConfig? {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var root = stat()
        guard fstat(fd, &root) == 0, root.st_flags & UInt32(SF_DATALESS) == 0,
              device == nil || root.st_dev == device else { return nil }
        return readJSON(GenerationConfig.self, name: "generation_config.json", in: fd, device: root.st_dev, limit: 64 << 10)
    }

    private static func readJSON<T: Decodable>(_ type: T.Type, name: String, in directory: Int32, device: dev_t, limit: Int) -> T? {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_NOCTTY)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, ModelFolderGrant.matches(st, device: device),
              st.st_size > 0, st.st_size <= limit,
              let data = try? handle.read(upToCount: Int(st.st_size) + 1), data.count == Int(st.st_size) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private struct Config: Decodable {
        let modelType: String, trainedContext: Int?, kvBytesPerToken: Double?, quantizationBits: Int?, hasVision: Bool, isSparseMoE: Bool
        let supportsQuantizedKV: Bool
        private enum Key: String, CodingKey {
            case model_type, text_config, vision_config, max_position_embeddings, num_hidden_layers
            case num_attention_heads, num_key_value_heads, hidden_size, head_dim, quantization, bits
            case num_experts, n_routed_experts, num_local_experts, num_experts_per_tok
        }

        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: Key.self)
            func section(_ key: Key) throws -> KeyedDecodingContainer<Key>? {
                guard root.contains(key), try !root.decodeNil(forKey: key) else { return nil }
                return try root.nestedContainer(keyedBy: Key.self, forKey: key)
            }
            func integer(_ key: Key, in fields: KeyedDecodingContainer<Key>) throws -> Int? {
                guard let value = try fields.decodeIfPresent(Int.self, forKey: key) else { return nil }
                guard value > 0 else { throw CocoaError(.fileReadCorruptFile) }
                return value
            }
            func positiveExpert(_ key: Key, in fields: KeyedDecodingContainer<Key>) -> Int? {
                guard let value = try? fields.decodeIfPresent(Int.self, forKey: key), value > 0 else { return nil }
                return value
            }
            let text = try section(.text_config) ?? root
            modelType = try root.decodeIfPresent(String.self, forKey: .model_type) ?? text.decode(String.self, forKey: .model_type)
            guard !modelType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            trainedContext = try integer(.max_position_embeddings, in: text) ?? integer(.max_position_embeddings, in: root)
            let heads = try integer(.num_attention_heads, in: text)
            let kvHeads = try integer(.num_key_value_heads, in: text) ?? heads
            let layers = try integer(.num_hidden_layers, in: text)
            let headDim: Int?
            if let explicit = try integer(.head_dim, in: text) {
                headDim = explicit
            } else if let heads, let hidden = try integer(.hidden_size, in: text) {
                guard hidden % heads == 0 else { throw CocoaError(.fileReadCorruptFile) }
                headDim = hidden / heads
            } else {
                headDim = nil
            }
            // The native worker groups KV in 64s. Its custom Qwen4 path keeps
            // full-precision attention/indexer caches during speculative decoding.
            supportsQuantizedKV = headDim.map { $0 % 64 == 0 } == true
                && modelType != "qwen4_moe" && modelType != "qwen4_moe_text"
            if let layers, let kvHeads, let headDim {
                kvBytesPerToken = Double(layers) * Double(kvHeads) * Double(headDim) * 4 // K and V, two bytes each.
            } else {
                kvBytesPerToken = nil
            }
            quantizationBits = try section(.quantization).flatMap { try integer(.bits, in: $0) }
            hasVision = try section(.vision_config) != nil
            let totalExperts = positiveExpert(.num_experts, in: text)
                ?? positiveExpert(.n_routed_experts, in: text)
                ?? positiveExpert(.num_local_experts, in: text)
                ?? positiveExpert(.num_experts, in: root)
                ?? positiveExpert(.n_routed_experts, in: root)
                ?? positiveExpert(.num_local_experts, in: root)
            let activeExperts = positiveExpert(.num_experts_per_tok, in: text)
                ?? positiveExpert(.num_experts_per_tok, in: root)
            if let totalExperts, let activeExperts, totalExperts >= 4, activeExperts <= totalExperts / 2 {
                isSparseMoE = true
            } else {
                isSparseMoE = false
            }
        }
    }
}
