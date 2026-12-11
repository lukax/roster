import Foundation

// The last shard is an on-demand Engram lookup table, not resident transformer
// weights. This profile is specific to the pinned files and mmap/lazy launch.
enum CoderModel {
    static let id = "deepseek41-coder"
    static let name = "DeepSeek-V4.1-Flash-1017-GSQ-RCO-Coder"
    static let revision = "54229d38d588a66d1c6cff08af7b281b9326c656"
    static let directory = name + "/" + revision
    static let shardPaths = sizes.indices.map { "IQ2_XXS/\(name)-IQ2_XXS-0000\($0 + 1)-of-00006.gguf" }
    static let firstShard = shardPaths[0]
    private static let sizes: [Int] = [5_780_704, 19_776_064_960, 19_939_989_696,
                                       19_682_533_472, 12_719_198_624, 110_595_290_816]
    // The verified deepseek41 metadata reports one KV head with 512-wide K and
    // V, so a 64K window costs 128 MiB F16. Keep the 8 GiB allowance for
    // compute at batch/ubatch 1024, table pages, Metal and transient allocations.
    static let contextTokens = 65_536
    static let kvGiB = Double(contextTokens * 1 * (512 + 512) * 2) / ModelFootprint.gib
    static let requiredGiB = Double(sizes.dropLast().reduce(0, +)) / ModelFootprint.gib + 8 + kvGiB

    static func installed(in root: URL) -> Bool {
        let folder = root.appendingPathComponent(directory)
        return zip(shardPaths, sizes).allSatisfy { path, size in
            let file = folder.appendingPathComponent(path)
            return GGUFMagic.fileBytes(file, expectedBytes: Int64(size), parts: sizes.count, allowLinkedDirectories: true) != nil
        }
    }
}
