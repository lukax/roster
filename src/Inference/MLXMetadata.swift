import Darwin
import Foundation

// Reads a bounded MLX model directory (config.json + *.safetensors) without
// following symlinks or loading tensor bytes. Shared by Roster.app and model-admission.
struct MLXMetadata: Equatable, Sendable {
    let modelType: String
    let trainedContext: Int?
    let kvBytesPerToken: Double?
    let totalWeightBytes: Int64
    let shardSizes: [Int64]
    let quantizationBits: Int?
    let hasVision: Bool

    static func inspect(directory: URL, device: dev_t? = nil, expectedSizes: [Int64]? = nil) -> MLXMetadata? {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        if let device, !matchesDevice(fd, device: device) { return nil }

        let configFD = openat(fd, "config.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard configFD >= 0 else { return nil }
        let configHandle = FileHandle(fileDescriptor: configFD, closeOnDealloc: true)
        defer { try? configHandle.close() }
        var cfgStat = stat()
        guard fstat(configFD, &cfgStat) == 0,
              (cfgStat.st_mode & S_IFMT) == S_IFREG,
              cfgStat.st_size > 0, cfgStat.st_size <= 1_048_576,
              let cfgData = try? configHandle.read(upToCount: 1_048_576),
              let json = (try? JSONSerialization.jsonObject(with: cfgData)) as? [String: Any] else {
            return nil
        }

        let dupFD = dup(fd)
        guard dupFD >= 0, let dir = fdopendir(dupFD) else {
            if dupFD >= 0 { Darwin.close(dupFD) }
            return nil
        }
        defer { closedir(dir) }

        var safetensors: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name.lowercased().hasSuffix(".safetensors") {
                safetensors.append(name)
            }
        }
        safetensors.sort()
        guard !safetensors.isEmpty else { return nil }

        var sizes: [Int64] = []
        var total: Int64 = 0
        for name in safetensors {
            var st = stat()
            guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_size > 0 else { return nil }
            let bytes = Int64(st.st_size)
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            guard !overflow else { return nil }
            total = sum
            sizes.append(bytes)
        }
        if let expectedSizes, sizes != expectedSizes { return nil }

        let textCfg = (json["text_config"] as? [String: Any]) ?? json
        guard let modelType = (json["model_type"] as? String) ?? (textCfg["model_type"] as? String),
              !modelType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let maxPos = intValue(textCfg["max_position_embeddings"]) ?? intValue(json["max_position_embeddings"])
        let trainedContext = maxPos.flatMap { $0 > 0 ? $0 : nil }

        let layers = intValue(textCfg["num_hidden_layers"])
        let heads = intValue(textCfg["num_attention_heads"])
        let kvHeads = intValue(textCfg["num_key_value_heads"]) ?? heads
        let hiddenSize = intValue(textCfg["hidden_size"])
        let headDim = intValue(textCfg["head_dim"]) ?? ((hiddenSize != nil && heads != nil && heads! > 0) ? hiddenSize! / heads! : nil)
        let kvBytesPerToken: Double?
        if let layers, layers > 0, let kvHeads, kvHeads > 0, let headDim, headDim > 0 {
            kvBytesPerToken = Double(layers) * Double(kvHeads) * 2.0 * Double(headDim) * 2.0
        } else {
            kvBytesPerToken = nil
        }

        let quantBits = (json["quantization"] as? [String: Any]).flatMap { intValue($0["bits"]) }
        let hasVision = json["vision_config"] != nil

        return MLXMetadata(
            modelType: modelType,
            trainedContext: trainedContext,
            kvBytesPerToken: kvBytesPerToken,
            totalWeightBytes: total,
            shardSizes: sizes,
            quantizationBits: quantBits,
            hasVision: hasVision
        )
    }

    private static func matchesDevice(_ fd: Int32, device: dev_t) -> Bool {
        var st = stat()
        return fstat(fd, &st) == 0 && st.st_dev == device
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let n = raw as? Int { return n }
        if let n = raw as? NSNumber { return n.intValue }
        return nil
    }
}
