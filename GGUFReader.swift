import Foundation

// Bounded low-level GGUF reading, shared by the app's model validator (Hub.swift,
// over a memory-mapped buffer) and the memory-admission helper (packaging/admission.swift,
// over a bounded Data prefix). Both binaries compile this file; each parser keeps
// its own endianness policy and higher-level semantics on top of these primitives.
protocol GGUFBytesSource {
    var count: Int { get }
    func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R
}

extension Data: GGUFBytesSource {}

extension UnsafeRawBufferPointer: GGUFBytesSource {
    // The buffer's element count without recursing into the protocol's own `count`.
    var count: Int { distance(from: startIndex, to: endIndex) }
    func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R { try body(self) }
}

/// File-format constants shared by every GGUF parser.
enum GGUFMagic {
    /// "GGUF" as a little-endian UInt32.
    static let magicLE: UInt32 = 0x4655_4747
}

struct GGUFReader<Source: GGUFBytesSource> {
    var offset = 0
    let data: Source

    init(_ data: Source) { self.data = data }

    /// Advances `offset` by `n` if the range is in bounds; returns the start or nil.
    mutating func take(_ n: Int) -> Int? {
        guard n >= 0, n <= data.count - offset else { return nil }
        defer { offset += n }
        return offset
    }

    /// Native-order unaligned read; the caller applies its endianness policy.
    mutating func raw<T: FixedWidthInteger>(_ type: T.Type) -> T? {
        guard let at = take(MemoryLayout<T>.size) else { return nil }
        return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: T.self) }
    }
}