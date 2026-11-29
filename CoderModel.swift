import Foundation

// The last shard is an on-demand Engram lookup table, not resident transformer
// weights. This profile is specific to the pinned files and mmap/lazy launch.
enum CoderModel {
    static let id = "deepseek41-coder"
    static let name = "DeepSeek-V4.1-Flash-1017-GSQ-RCO-Coder"
    static let revision = "54229d38d588a66d1c6cff08af7b281b9326c656"
    static let directory = name + "/" + revision
    static let firstShard = shard(1)
    private static func shard(_ number: Int) -> String {
        "IQ2_XXS/\(name)-IQ2_XXS-0000\(number)-of-00006.gguf"
    }
    private static let sizes: [Int] = [5_780_704, 19_776_064_960, 19_939_989_696,
                                       19_682_533_472, 12_719_198_624, 110_595_290_816]
    // Include the transformer, plus allowance for KV, compute, table pages,
    // Metal and transient server allocations at 4096 context, batch 512/128.
    static let requiredGiB = Double(sizes.dropLast().reduce(0, +)) / ModelFootprint.gib + 8

    static func installed(in root: URL) -> Bool {
        let folder = root.appendingPathComponent(directory)
        return sizes.enumerated().allSatisfy { index, size in
            let file = folder.appendingPathComponent(shard(index + 1))
            return GGUFMagic.fileBytes(file, expectedBytes: Int64(size), parts: sizes.count, allowLinkedDirectories: true) != nil
        }
    }
}
