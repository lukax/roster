import Foundation
import Darwin
import CryptoKit

let modelRegistryRecordLimit = 2 << 20

// A FIFO or other damaged state file must never block startup or a library refresh.
// Bound the read to the opened inode; don't stat a pathname and then reopen it.
func readLocalModelRecord(_ url: URL, upTo limit: Int, privateFile: Bool = false) throws -> Data {
    let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
    guard fd >= 0 else {
        if errno == ENOENT { throw CocoaError(.fileReadNoSuchFile) }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
          !privateFile || (info.st_uid == geteuid() && info.st_mode & 0o077 == 0 && info.st_flags & UInt32(SF_DATALESS) == 0),
          info.st_size > 0 else { throw CocoaError(.fileReadCorruptFile) }
    guard info.st_size <= limit else { throw CocoaError(.fileReadTooLarge) }
    guard let data = try handle.read(upToCount: Int(info.st_size)), data.count == Int(info.st_size) else { throw CocoaError(.fileReadCorruptFile) }
    return data
}

// A receipt does not grant access. Remember the chosen directory's identity separately,
// so an unplugged disk or a replacement at the same pathname cannot inherit the grant.
struct ModelFolderGrant: Codable, Equatable {
    static let filename = "model-folders.json", byteLimit = 1 << 20
    let path: String, inode: UInt64, birthSeconds: Int, birthNanoseconds: Int, volume: String

    static func registryKey(for path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func clean(_ path: String) -> Bool {
        guard path.utf8.first == 47, (2..<Int(PATH_MAX)).contains(path.utf8.count),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        return path.utf8.dropFirst().split(separator: 47, omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
        }
    }

    func contains(_ entry: String) -> Bool {
        entry.utf8.starts(with: path.utf8) && entry.utf8.dropFirst(path.utf8.count).first == 47
    }

    private static func identity(_ fd: Int32, path: String) throws -> (Self, dev_t) {
        var attrs = stat(), fs = statfs()
        guard fstat(fd, &attrs) == 0, attrs.st_mode & S_IFMT == S_IFDIR, attrs.st_flags & UInt32(SF_DATALESS) == 0,
              fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { throw CocoaError(.fileReadNoPermission) }
        var request = attrlist(), result = (UInt32(0), UInt32(0), UInt32(0), UInt32(0), UInt32(0))
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_UUID)
        let volume: String
        let capacity = MemoryLayout.size(ofValue: result)
        if fgetattrlist(fd, &request, &result, capacity, 0) == 0, result.0 == 20,
           (result.1 | result.2 | result.3 | result.4) != 0 {
            volume = withUnsafeBytes(of: &result) { UUID(uuid: $0.loadUnaligned(fromByteOffset: 4, as: uuid_t.self)).uuidString }
        } else {
            // A filesystem without a persistent UUID may need to be selected again after remount.
            volume = "dev:\(attrs.st_dev)"
        }
        return (Self(path: path, inode: UInt64(attrs.st_ino), birthSeconds: attrs.st_birthtimespec.tv_sec,
                     birthNanoseconds: attrs.st_birthtimespec.tv_nsec, volume: volume), attrs.st_dev)
    }

    static func capture(_ url: URL) throws -> Self {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost", clean(url.path) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        return try identity(fd, path: url.path).0
    }

    func device(ofDirectory fd: Int32) -> dev_t? {
        guard let (live, device) = try? Self.identity(fd, path: path), live == self else { return nil }
        return device
    }

    static func trustedRegistryDirectory(_ fd: Int32) -> Bool {
        var info = stat(), fs = statfs()
        return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid() &&
            info.st_mode & 0o022 == 0 && fstatfs(fd, &fs) == 0 && fs.f_flags & UInt32(MNT_LOCAL) != 0
    }

    static func load(in app: URL) throws -> [Self] {
        // Do not accept a grant from a registry that other users can modify or replace.
        for url in [app.deletingLastPathComponent(), app] {
            let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else {
                if errno == ENOENT { return [] }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { close(fd) }
            guard trustedRegistryDirectory(fd) else { throw CocoaError(.fileReadNoPermission) }
        }
        do {
            let data = try readLocalModelRecord(app.appendingPathComponent(filename, isDirectory: false), upTo: byteLimit, privateFile: true)
            let grants = try JSONDecoder().decode([Self].self, from: data)
            guard grants.count <= 256, grants.allSatisfy({ clean($0.path) }), Set(grants.map(\.path)).count == grants.count else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return grants
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    static func paths(in app: URL) throws -> [String] { try load(in: app).map(\.path) }

    static func device(for path: String, sourceRoot: String, in app: URL) -> dev_t? {
        guard clean(path), let grants = try? load(in: app),
              let grant = grants.first(where: { $0.path.utf8.elementsEqual(sourceRoot.utf8) }), grant.contains(path) else { return nil }
        let fd = Darwin.open(sourceRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return grant.device(ofDirectory: fd)
    }

    static func matches(_ fd: Int32, device: dev_t) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && matches(info, device: device)
    }

    static func matches(_ info: stat, device: dev_t) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_dev == device && info.st_nlink == 1 && info.st_flags & UInt32(SF_DATALESS) == 0
    }
}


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

    // Inventory and admission run often. Read only the fixed header of each shard;
    // when pinned download sizes exist they catch even a truncated tensor payload.
    static func fileBytes(_ url: URL, expectedBytes: Int64?, parts: Int, allowLinkedDirectories: Bool = false,
                          sourceDevice: dev_t? = nil, validateEntrypoint: Bool = false) -> Int64? {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | (allowLinkedDirectories ? O_NOFOLLOW : O_NOFOLLOW_ANY))
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        return fileBytes(fd, expectedBytes: expectedBytes, parts: parts, sourceDevice: sourceDevice, validateEntrypoint: validateEntrypoint)
    }

    static func fileBytes(_ fd: Int32, expectedBytes: Int64?, parts: Int, sourceDevice: dev_t?, validateEntrypoint: Bool = false) -> Int64? {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 24,
              sourceDevice.map({ ModelFolderGrant.matches(info, device: $0) }) ?? true,
              expectedBytes == nil || info.st_size == expectedBytes else { return nil }
        var header: (UInt32, UInt32, UInt64, UInt64) = (0, 0, 0, 0)
        guard withUnsafeMutableBytes(of: &header, { pread(fd, $0.baseAddress!, 24, 0) }) == 24,
              UInt32(littleEndian: header.0) == magicLE else { return nil }
        let little = (2...3).contains(UInt32(littleEndian: header.1))
        guard little || (2...3).contains(UInt32(bigEndian: header.1)) else { return nil }
        let tensors = little ? UInt64(littleEndian: header.2) : UInt64(bigEndian: header.2)
        let keys = little ? UInt64(littleEndian: header.3) : UInt64(bigEndian: header.3)
        let remaining = UInt64(info.st_size - 24)
        // Metadata can occupy a tensor-free first shard in a split model.
        guard (tensors > 0 || (parts > 1 && keys > 0)), keys <= remaining / 13, tensors <= (remaining - keys * 13) / 32 else { return nil }
        if validateEntrypoint {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            guard (try? GGUF.isLocalEntrypoint(handle, bytes: info.st_size, parts: parts)) == true else { return nil }
        }
        return info.st_size
    }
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

// Inspect the GGUF header/metadata without loading weights or executing model code. Old model
// files often omit general.type. Adapters, projection files and vocabulary-only files are not servers.
enum GGUF {
    static func isEntrypoint(_ url: URL, parts: Int) -> Bool {
        guard let mapped = try? Data(contentsOf: url, options: .alwaysMapped) else { return false }
        return decode(mapped, bytes: Int64(mapped.count), parts: parts) == true
    }

    // Arbitrary external files may be truncated while browsing: never mmap them.
    // Grow the prefix only when metadata requires it, with the same 64 MiB bound
    // used by the runtime memory estimator.
    static func isLocalEntrypoint(_ file: FileHandle, bytes: Int64, parts: Int, projector: Bool = false) throws -> Bool {
        guard var data = try file.read(upToCount: 64 << 10) else { return false }
        let limit = Int(min(bytes, 64 << 20))
        while true {
            if let valid = decode(data, bytes: bytes, parts: parts, projector: projector) { return valid }
            guard data.count < limit, !data.isEmpty,
                  let more = try file.read(upToCount: min(data.count, limit - data.count)), !more.isEmpty else { return false }
            data.append(more)
        }
    }

    // nil means the metadata ran past the supplied prefix.
    private static func decode(_ mapped: Data, bytes: Int64, parts: Int, projector: Bool = false) -> Bool? {
        var short = false
        let valid = mapped.withUnsafeBytes { (data: UnsafeRawBufferPointer) -> Bool in
            var reader = GGUFReader(data), big = false
            func take(_ length: Int) -> Int? {
                let offset = reader.take(length)
                if offset == nil { short = true }
                return offset
            }
            func read<T: FixedWidthInteger>(_ type: T.Type) -> T? {
                guard let value = reader.raw(type) else { short = true; return nil }
                return big ? T(bigEndian: value) : T(littleEndian: value)
            }
            func count() -> Int? { read(UInt64.self).flatMap(Int.init(exactly:)) }
            func string() -> String? {
                guard let n = count(), n <= 4096, let at = take(n) else { return nil }
                return String(bytes: reader.data[at..<at+n], encoding: .utf8)
            }
            func skip(_ type: UInt32, _ n: Int) -> Bool {
                let width: Int
                switch type {
                case 0, 1, 7: width = 1
                case 2, 3: width = 2
                case 4, 5, 6: width = 4
                case 10, 11, 12: width = 8
                case 8:
                    guard n <= (reader.data.count - reader.offset) / 8 else { short = true; return false }
                    for _ in 0..<n { guard let length = count(), take(length) != nil else { return false } }
                    return true
                default: return false
                }
                return n <= Int.max / width && take(n * width) != nil
            }
            guard read(UInt32.self) == GGUFMagic.magicLE, var version = read(UInt32.self) else { return false }
            if version > 3 { big = true; version = version.byteSwapped }
            guard version == 2 || version == 3, let tensors = count(), tensors > 0 || parts > 1, let keys = count() else { return false }
            var architecture: String?
            for _ in 0..<keys {
                guard let key = string(), let type = read(UInt32.self) else { return false }
                switch (key, type) {
                case ("general.type", 8):
                    guard let kind = string(), kind == "model" || (projector && kind == "mmproj") else { return false }
                case ("general.architecture", 8): architecture = string()
                case ("split.no", 2): guard read(UInt16.self) == 0 else { return false }
                case ("split.count", 2): guard let n = read(UInt16.self), Int(n) == parts else { return false }
                case (_, 9): guard let element = read(UInt32.self), let n = count(), skip(element, n) else { return false }
                default: guard skip(type, 1) else { return false }
                }
            }
            guard let architecture, !architecture.isEmpty else { return false }
            if projector ? architecture != "clip" : (architecture == "clip" || architecture == "llava") { return false }
            return tensors == 0 || Int64(reader.offset) < bytes
        }
        return !valid && short ? nil : valid
    }
}

// Never infer that a lone projector belongs to every model in its directory.
// Match an explicit model basename in the same directory, ignoring only known
// quantization and shard suffixes. Generic mmproj-f16 and ambiguous pairs stay off.
enum ModelProjector {
    static func family(_ path: String, projector: Bool) -> String? {
        let file = path as NSString
        guard file.pathExtension.lowercased() == "gguf" else { return nil }
        var stem = ((file.lastPathComponent as NSString).deletingPathExtension).lowercased()
        if projector {
            guard stem.hasPrefix("mmproj-") else { return nil }
            stem.removeFirst("mmproj-".count)
        } else {
            stem = stem.replacingOccurrences(of: #"-[0-9]+-of-[0-9]+$"#, with: "", options: .regularExpression)
        }
        stem = stem.replacingOccurrences(of: #"(?:^|-(?:ud-)?)(?:i?q[0-9][a-z0-9_]*|bf16|f16|f32)$"#, with: "", options: .regularExpression)
        return stem.isEmpty ? nil : (file.deletingLastPathComponent as NSString).appendingPathComponent(stem)
    }

    static func matches(_ url: URL, model: URL) -> Bool {
        guard url.deletingLastPathComponent().path.utf8.elementsEqual(model.deletingLastPathComponent().path.utf8),
              let key = family(url.path, projector: true) else { return false }
        return key == family(model.path, projector: false)
    }

    static func valid(_ url: URL, expectedBytes: Int64, device: dev_t? = nil) -> Bool {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, ModelFolderGrant.matches(info, device: device ?? info.st_dev),
              GGUFMagic.fileBytes(fd, expectedBytes: expectedBytes, parts: 1, sourceDevice: device) != nil else { return false }
        return (try? GGUF.isLocalEntrypoint(handle, bytes: expectedBytes, parts: 1, projector: true)) == true
    }
}