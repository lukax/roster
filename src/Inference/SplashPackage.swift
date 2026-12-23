import CryptoKit
import Darwin
import Foundation

// Trust only receipts written outside the supplied model directory. A receipt pins the
// identities *after* preparation hashed the exact bytes; no multi-GB poll/startup reads.
struct SplashPackage {
    typealias Asset = (bytes: Int64, sha256: String)
    typealias Companion = (repo: String, revision: String, path: String, destination: String, bytes: Int64)
    /// One reviewed GGUF build at a pinned Hub revision. The offsets index the string
    /// tables in its first shard's metadata; every other pin is a length and SHA-256.
    struct Variant {
        let model, repo, revision, folder, first, second: String
        private(set) var assets: [String: Asset]
        let vocab, added, merges, templateStart: Int
        let bos: String?
        var path: String { folder + first }
        var directoryName: String { first + ".splash" }
        var withVision: Variant {
            var result = self
            result.assets[SplashPackage.visionCompanion.destination] = SplashPackage.visionWeights
            result.assets["config.json"] = SplashPackage.visionConfig
            result.assets["tokenizer/config.json"] = SplashPackage.visionConfig
            return result
        }
        var descriptor: Data {
            let format = assets[SplashPackage.visionCompanion.destination] == nil ? "none" : "gguf"
            return Data("{\"version\":1,\"model\":\"\(model)\",\"target_format\":\"gguf\",\"vision_format\":\"\(format)\"}\n".utf8)
        }
        init(model: String, repo: String, revision: String, folder: String, first: String, shards: (Asset, Asset),
             tokenizerConfig: Asset, template: Asset, vocab: Int, added: Int, merges: Int, templateStart: Int, bos: String?) {
            self.model = model; self.repo = repo; self.revision = revision; self.folder = folder; self.first = first
            second = first.replacingOccurrences(of: "-00001-of-", with: "-00002-of-")
            self.vocab = vocab; self.added = added; self.merges = merges; self.templateStart = templateStart; self.bos = bos
            assets = SplashPackage.shared.merging([
                "target/" + first: shards.0, "target/" + second: shards.1,
                "tokenizer/tokenizer_config.json": tokenizerConfig, "tokenizer/chat_template.jinja": template
            ]) { $1 }
        }
    }
    private static let textConfig: Asset = (317, "941881caf66e530923ac061ec6e6a52f2c7283a0e8ffaf1d3fb8f65f695c1494")
    private static let visionConfig: Asset = (680, "c1e02db743240be4c43e8ac57d62b25ee5a58743cd3dbe117882346892e3a653")
    private static let visionWeights: Asset = (899_283_104, "2cbab98319622627295d8bc182e79e504e5417c868633119fe1c0037561f1855")
    // Both reviewed DFlash2 drafts use the same config and tensor geometry. Accept the
    // original pin for offline preparation and installed receipts, never an arbitrary draft.
    private static let radixArk: Asset = (790_326_352, "50dd263ecee4e8e8ec26c1a7c3d3b9630450305483c35cad2f4b60cb7ad3dc9d")
    private static let draftWeights = "draft/model.safetensors"
    private static let shared: [String: Asset] = [
        draftWeights: (790_326_328, "9b707b7f542bedc150929ccaa303f1d9a86214d9ea8dabdb24f09189373881a1"),
        "draft/config.json": (2_072, "62812584d0cb5a1824a8141d7996cd546a97df952fe785a8e6e0c07e96a0801f"),
        "config.json": textConfig,
        "tokenizer/config.json": textConfig,
        "tokenizer/tokenizer.json": (10_085_554, "aaa11f4df413fe6adfc94feb135ba1cfecf0f9df04183057d1f2ef5096c32304")
    ]
    /// Qwen's own weights as quantized by Unsloth; its GGUF names no BOS token.
    static let original = Variant(
        model: "unsloth/Qwen4-35B-A3B-UD-IQ4_XS", repo: "unsloth/Qwen4-35B-A3B-GGUF",
        revision: "3260a77d6f04ad2a5b227b1915b6a1d148140fad", folder: "UD-IQ4_XS/",
        first: "Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf",
        shards: ((20_516_282_464, "9ac1d6d207656af457571f7acd06896f0af1a71c40cd14ea1c99d2c1d2bd1832"),
                 (11_520_258_240, "419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4")),
        tokenizerConfig: (6_181, "15cc625097ff522aebc535e6ff1b530b1dadb496ef8ef4aa239f2f7f2fe827b9"),
        template: (11_373, "50383841da44f207c2963a785171af043576cd160e905140878537cf72dd4e78"),
        vocab: 2_969, added: 4_851_007, merges: 5_849_701, templateStart: 10_936_284, bos: nil)
    /// SC117's abliteration of the same Unsloth quantization: the original's metadata, template
    /// and second shard, with edited weights in the first.
    static let abliterated = Variant(
        model: "SC117/Qwen4-35B-A3B-abliterated-UD-IQ4_XS", repo: "SC117/Qwen4-35B-A3B-abliterated-UD-GGUF",
        revision: "8e83888d9935112e126c806a859fa32c17a6cba7", folder: "UD-IQ4_XS/",
        first: "Qwen4-35B-A3B-abliterated-UD-IQ4_XS-00001-of-00002.gguf",
        shards: ((20_516_282_464, "7cfc30e5159a67346061c2084cf4e65f068b2b0ad17c12f255903767acdf317f"),
                 (11_520_258_240, "419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4")),
        tokenizerConfig: (6_181, "15cc625097ff522aebc535e6ff1b530b1dadb496ef8ef4aa239f2f7f2fe827b9"),
        template: (11_373, "50383841da44f207c2963a785171af043576cd160e905140878537cf72dd4e78"),
        vocab: 2_969, added: 4_851_007, merges: 5_849_701, templateStart: 10_936_284, bos: nil)
    static let uncensored = Variant(
        model: "AtomicChat/Qwen4-35B-A3B-Uncensored-AD-IQ4_XS", repo: "AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF",
        revision: "220263cd4e7087d6f95292b1facd6445b2326a07", folder: "",
        first: "Qwen4-35B-A3B-Uncensored-AD-IQ4_XS-00001-of-00002.gguf",
        shards: ((22_629_933_344, "e7b03195f657e6e226fc2357efa631821794abc744bbbef049685f58c892cf47"),
                 (12_800_286_912, "e9fc67c0527a3c4f3e38f58da39378a276bd32f9b4583968964c75e45ac0b1f4")),
        tokenizerConfig: (6_192, "7d5402263cf6b49f2242f4685c9a57b0577b8edce76e2a31d7155e994bcdb482"),
        template: (11_670, "fa5c7fb06ab489f810663114f507c0473460162d89721c3b6b85081a1b65da4f"),
        vocab: 2_822, added: 4_850_860, merges: 5_849_554, templateStart: 10_936_180, bos: "<|endoftext|>")
    /// The first is what the catalog recommends.
    static let variants = [original, uncensored, abliterated]
    static func variant(for model: URL) -> Variant? {
        variants.first { $0.first == model.lastPathComponent }
    }
    private static func variant(of model: URL) throws -> Variant {
        guard let variant = variant(for: model) else { throw Failure("select the first shard of a supported IQ4_XS build") }
        return variant
    }

    // Components inside the private preparation are not standalone library entries.
    static func isPackageDirectory(_ name: String) -> Bool {
        variants.contains { name.caseInsensitiveCompare($0.directoryName) == .orderedSame }
    }
    static func contains(_ url: URL) -> Bool {
        url.standardizedFileURL.pathComponents.contains(where: isPackageDirectory)
    }
    // The optional base Qwen4 tower is identical across these quantizations.
    static let visionCompanion: Companion = (uncensored.repo, uncensored.revision, "mmproj-Qwen4-35B-A3B-F16.gguf",
                                              "vision/mmproj.gguf", visionWeights.bytes)
    // Text preparation only needs the draft in addition to the two GGUF shards.
    static let companions: [Companion] = ["config.json", "model.safetensors"].map { name in
        let destination = "draft/" + name
        return ("incoai/Qwen4-35B-A3B-DFlash2", "c5a9152602aa9af9165e518f1df3aa09688217fe",
                name, destination, shared[destination]!.bytes)
    }
    let root: URL
    let target: URL
    let draft: URL
    private let stamps: [String: String]

    var hasVision: Bool { stamps[Self.visionCompanion.destination] != nil }
    var artifactPaths: [String] { stamps.keys.filter { !$0.hasPrefix("selected/") } }

    var currentDraft: Bool {
        (try? Self.inspect(root.appendingPathComponent(Self.draftWeights)).st_size) == Self.shared[Self.draftWeights]!.bytes
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ detail: String) { errorDescription = "Splash package: " + detail }
    }
    struct DigestMismatch: LocalizedError {
        let file: URL
        var errorDescription: String? { "Splash package: SHA-256 mismatch: " + file.path }
    }
    static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
    static func receipt(_ model: URL) -> URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Roster/SplashReceipts", isDirectory: true)
        return dir.appendingPathComponent(hex(SHA256.hash(data: Data(model.standardizedFileURL.path.utf8))) + ".json")
    }
    static func inspect(_ file: URL) throws -> stat {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw Failure("missing " + file.path) }
        return info
    }
    static func stamp(_ s: stat) -> String {
        "\(s.st_dev):\(s.st_ino):\(s.st_size):\(s.st_ctimespec.tv_sec):\(s.st_ctimespec.tv_nsec)"
    }
    static func fileStamp(_ file: URL, bytes: Int64? = nil, alternateBytes: Int64? = nil) throws -> String {
        let s = try inspect(file)
        guard (s.st_mode & S_IFMT) == S_IFREG else { throw Failure("not a regular file: " + file.path) }
        if let bytes, s.st_size != bytes, s.st_size != alternateBytes { throw Failure("size mismatch: " + file.path) }
        return stamp(s)
    }
    static func privateDirectory(_ dir: URL) throws {
        let s = try inspect(dir)
        guard s.st_uid == geteuid(), (s.st_mode & S_IFMT) == S_IFDIR, s.st_mode & 0o077 == 0 else {
            throw Failure("not a private user-owned directory: " + dir.path)
        }
    }
    static func inventory(root: URL, model: URL) throws -> [String: String] {
        let base = try variant(of: model)
        try privateDirectory(root)
        var info = stat()
        let vision = lstat(root.appendingPathComponent("vision").path, &info) == 0
        guard vision || errno == ENOENT else { throw Failure("cannot inspect vision directory") }
        let variant = vision ? base.withVision : base
        let first = variant.first, second = variant.second, assets = variant.assets, descriptor = variant.descriptor
        let names = Array(assets.keys) + ["model.json"]
        for prefix in ["", "target/", "draft/", "tokenizer/", "vision/"] where vision || prefix != "vision/" {
            let dir = prefix.isEmpty ? root : root.appendingPathComponent(String(prefix.dropLast()))
            if !prefix.isEmpty { try privateDirectory(dir) }
            var expected = Set(names.filter { $0.hasPrefix(prefix) }.compactMap { $0.dropFirst(prefix.count).split(separator: "/").first.map(String.init) })
            guard let stream = opendir(dir.path) else { throw Failure("cannot inspect " + dir.path) }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0, expected.isEmpty else { throw Failure("incomplete directory: " + dir.path) }
                    break
                }
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
                if name == "." || name == ".." { continue }
                guard expected.remove(name) != nil else { throw Failure("unexpected asset in " + dir.path) }
            }
        }
        var entries: [String: String] = [:]
        for (name, asset) in assets {
            entries[name] = try fileStamp(root.appendingPathComponent(name), bytes: asset.bytes,
                                          alternateBytes: name == draftWeights ? radixArk.bytes : nil)
        }
        entries["model.json"] = try fileStamp(root.appendingPathComponent("model.json"), bytes: Int64(descriptor.count))
        for shard in [first, second] {
            let url = model.deletingLastPathComponent().appendingPathComponent(shard).resolvingSymlinksInPath()
            entries["selected/" + shard] = try fileStamp(url, bytes: assets["target/" + shard]!.bytes)
        }
        return entries
    }
    init(validating model: URL) throws {
        root = model.standardizedFileURL.appendingPathExtension("splash")
        target = root.appendingPathComponent("target/" + model.lastPathComponent)
        draft = root.appendingPathComponent("draft", isDirectory: true)
        let receipt = Self.receipt(model)
        try Self.privateDirectory(receipt.deletingLastPathComponent())
        let fd = open(receipt.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure("no trusted preparation receipt") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_uid == geteuid(), (s.st_mode & S_IFMT) == S_IFREG,
              s.st_mode & 0o077 == 0, (1...16384).contains(s.st_size),
              let data = try handle.read(upToCount: 16385), data.count == s.st_size else { throw Failure("invalid receipt") }
        stamps = try Self.inventory(root: root, model: model)
        // An upgrade may have stopped on either side of the atomic directory swap.
        // Match one entire signed-off inventory; never mix stamps from the two.
        let decoder = JSONDecoder()
        if let record = try? decoder.decode([String: String].self, from: data) {
            guard record == stamps else { throw Failure("assets changed; prepare again") }
        } else {
            let transition = try decoder.decode([[String: String]].self, from: data)
            guard transition.count == 2, transition.contains(stamps) else { throw Failure("assets changed; prepare again") }
        }
    }

    // Only the verified package can satisfy a repeat install. A same-named directory
    // (even one with the right lengths) is never adopted, repaired in place or removed.
    private static func existingPackage(model: URL, root: URL) throws -> Self? {
        var info = stat()
        if lstat(root.path, &info) != 0 {
            guard errno == ENOENT else { throw Failure("cannot inspect " + root.path) }
            return nil
        }
        do { return try Self(validating: model) }
        catch {
            throw Failure("Cannot use the existing package at \(root.path). It was left unchanged; move it aside before preparing again. \(error.localizedDescription)")
        }
    }

    @discardableResult
    private static func writeNew<D: DataProtocol>(_ bytes: D, to file: URL) throws -> String {
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure("cannot create " + file.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: bytes)
        var stored = stat()
        guard fstat(fd, &stored) == 0 else { throw Failure("cannot inspect " + file.path) }
        try handle.close()
        return stamp(stored)
    }

    // Keep only data from upstream snapshots, never links, ACLs or executable bits.
    // macOS may attach its own provenance xattr even to a newly created data-only file.
    private static func canClone(_ fd: Int32, info: stat) -> Bool {
        guard info.st_flags == 0 else { return false }
        let provenance = "com.apple.provenance".utf8CString
        var names = [CChar](repeating: 0, count: provenance.count)
        let count = flistxattr(fd, &names, provenance.count, 0)
        return count == 0 || (count == provenance.count && names.elementsEqual(provenance))
    }

    private static func persist(_ source: URL, to destination: URL, asset primary: Asset, alternate: Asset? = nil,
                                verifiedStamp: String? = nil) throws -> (source: String, stored: String) {
        try Task.checkCancellation()
        let fd = open(source.resolvingSymlinksInPath().path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Failure("cannot read " + source.path) }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              let asset = before.st_size == primary.bytes ? primary : alternate, before.st_size == asset.bytes else {
            throw Failure("not a regular file of the expected size: " + source.path)
        }
        let clone = canClone(fd, info: before) && fclonefileat(fd, AT_FDCWD, destination.path, UInt32(CLONE_NOOWNERCOPY)) == 0
        let out = clone ? open(destination.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) :
                          open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard out >= 0 else { throw Failure("cannot open " + destination.path) }
        defer { close(out) }
        guard fchmod(out, 0o600) == 0 else { throw Failure("cannot set private permissions") }
        let signature = stamp(before)
        func result() throws -> (source: String, stored: String) {
            var stored = stat()
            guard signature == (try fileStamp(source.resolvingSymlinksInPath())),
                  fstat(out, &stored) == 0, stored.st_size == asset.bytes else { throw Failure("source changed: " + source.path) }
            return (signature, stamp(stored))
        }
        // An APFS clone of an already receipted package file keeps the verified
        // bytes. Never take that shortcut for new inputs or a streaming copy.
        if let verifiedStamp {
            guard signature == verifiedStamp else { throw Failure("package changed during upgrade") }
            if clone { return try result() }
        }
        var sha = SHA256()
        var buffer = [UInt8](repeating: 0, count: min(Int(asset.bytes), 4 << 20))
        // Hash the APFS snapshot, or stream and hash the same bytes on a non-cloning
        // filesystem. Neither path performs an uninterruptible multi-GB copy.
        try buffer.withUnsafeMutableBytes { bytes in
            var left = asset.bytes
            while left > 0 {
                try Task.checkCancellation()
                let count = read(clone ? out : fd, bytes.baseAddress!, min(bytes.count, Int(left)))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Failure("read failed: " + source.path) }
                if !clone {
                    var offset = 0
                    while offset < count {
                        let n = Darwin.write(out, bytes.baseAddress! + offset, count - offset)
                        if n < 0, errno == EINTR { continue }
                        guard n > 0 else { throw Failure("write failed: " + destination.path) }
                        offset += n
                    }
                }
                sha.update(bufferPointer: UnsafeRawBufferPointer(start: bytes.baseAddress, count: count))
                left -= Int64(count)
            }
        }
        guard hex(sha.finalize()) == asset.sha256 else { throw DigestMismatch(file: source) }
        return try result()
    }

    private static func withReceiptLock(_ receipt: URL, publish: () throws -> Void) throws {
        let directory = receipt.deletingLastPathComponent()
        try privateDirectory(directory)
        let lock = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard lock >= 0 else { throw Failure("cannot open receipt directory") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw Failure("cannot lock receipt directory") }
        try Task.checkCancellation()
        try publish()
    }

    private static func publishReceipt(_ data: Data, to receipt: URL) throws {
        let temporary = receipt.deletingLastPathComponent().appendingPathComponent(".preparing-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try writeNew(data, to: temporary)
        guard rename(temporary.path, receipt.path) == 0 else { throw Failure("cannot publish receipt") }
    }

    // Called under the receipt lock after validating the old generation. A crash
    // before or after the swap leaves one complete, authorized inventory. Once the
    // swap commits, compacting the transition receipt is only housekeeping.
    private func swap(_ stage: URL, with directory: URL, updated: [String: String], receipt: URL) throws {
        let encoder = JSONEncoder()
        let final = try encoder.encode(updated)
        try Self.publishReceipt(encoder.encode([stamps, updated]), to: receipt)
        guard renamex_np(stage.path, directory.path, UInt32(RENAME_SWAP)) == 0 else { throw Failure("cannot swap " + directory.path) }
        try? Self.publishReceipt(final, to: receipt)
    }

    private func needsDraftUpgrade(from source: URL) -> Bool {
        !currentDraft && (try? Self.inspect(source.appendingPathComponent("model.safetensors").resolvingSymlinksInPath()).st_size)
            == Self.shared[Self.draftWeights]!.bytes
    }

    /// A draft-only upgrade need not restage the GGUFs or change their stamps.
    private func upgradeDraft(model: URL, source: URL) throws {
        guard needsDraftUpgrade(from: source) else { return }
        let stage = root.deletingLastPathComponent().appendingPathComponent(".roster-splash-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            for item in Self.companions { unlink(stage.appendingPathComponent(item.path).path) }
            rmdir(stage.path)
        }
        var updated = stamps
        for item in Self.companions {
            let file = stage.appendingPathComponent(item.path)
            updated[item.destination] = try Self.persist(source.appendingPathComponent(item.path), to: file,
                                                         asset: Self.shared[item.destination]!).stored
        }
        let receipt = Self.receipt(model)
        try Self.withReceiptLock(receipt) {
            let existing = try Self(validating: model)
            if existing.currentDraft { return }
            guard existing.stamps == stamps else { throw Failure("package changed during draft upgrade") }
            try swap(stage, with: draft, updated: updated, receipt: receipt)
        }
    }

    /// Synchronous; call from the install task off the main actor. An absent/empty
    /// tokenizer directory means derive it; a supplied one must match *all* pins.
    static func prepare(model: URL, draft: URL, tokenizer: URL, projector: URL? = nil) throws {
        try Task.checkCancellation()
        let model = model.standardizedFileURL
        let base = try variant(of: model)
        let root = model.appendingPathExtension("splash")
        let package = try existingPackage(model: model, root: root)
        if let package, projector == nil || package.hasVision {
            return try package.upgradeDraft(model: model, source: draft)
        }
        let variant = projector == nil ? base : base.withVision
        let assets = variant.assets
        let fm = FileManager.default
        let parent = model.deletingLastPathComponent()
        for name in [variant.first, variant.second] {
            _ = try fileStamp(parent.appendingPathComponent(name).resolvingSymlinksInPath(), bytes: assets["target/" + name]!.bytes)
        }
        let stage = parent.appendingPathComponent(".roster-splash-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        for child in ["target", "draft", "tokenizer", "vision"] where child != "vision" || projector != nil {
            try fm.createDirectory(at: stage.appendingPathComponent(child), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        var verified: [String: String] = [:]
        if let projector {
            let path = visionCompanion.destination
            verified[path] = try persist(projector, to: stage.appendingPathComponent(path), asset: visionWeights).stored
        }

        // Adding vision is one whole-package swap, including a newer draft if
        // supplied. Reuse the trusted private copies even if the original inputs
        // (other than the selected weights) are no longer available.
        let supplied: Bool
        if package != nil { supplied = true }
        else {
            do { supplied = try !fm.contentsOfDirectory(atPath: tokenizer.path).isEmpty }
            catch CocoaError.fileReadNoSuchFile { supplied = false }
        }
        if supplied {
            for (path, asset) in assets where path.hasPrefix("tokenizer/") {
                if package != nil && path == "tokenizer/config.json" { continue }
                let source = package?.root.appendingPathComponent(path) ?? tokenizer.appendingPathComponent(String(path.dropFirst("tokenizer/".count)))
                let destination = stage.appendingPathComponent(path)
                // A supplied text tokenizer is also valid for the same model's
                // tower. Replace only its verified text configuration below.
                let config = path == "tokenizer/config.json" && projector != nil
                verified[path] = try persist(source, to: destination, asset: asset, alternate: config ? textConfig : nil,
                                             verifiedStamp: package?.stamps[path]).stored
                if config, try inspect(destination).st_size == textConfig.bytes {
                    try fm.removeItem(at: destination)
                    verified.removeValue(forKey: path)
                }
            }
        }
        let reuseDraft = package.map { !$0.needsDraftUpgrade(from: draft) } ?? false
        for item in companions {
            let path = item.destination
            let source = reuseDraft ? root.appendingPathComponent(path) : draft.appendingPathComponent(item.path)
            verified[path] = try persist(source, to: stage.appendingPathComponent(path), asset: assets[path]!,
                                         alternate: path == draftWeights ? radixArk : nil,
                                         verifiedStamp: reuseDraft ? package?.stamps[path] : nil).stored
        }
        for name in [variant.first, variant.second] {
            let path = "target/" + name
            let source = package?.root.appendingPathComponent(path) ?? parent.appendingPathComponent(name)
            let copy = try persist(source, to: stage.appendingPathComponent(path), asset: assets[path]!, verifiedStamp: package?.stamps[path])
            verified[path] = copy.stored
            verified["selected/" + name] = package?.stamps["selected/" + name] ?? copy.source
        }
        if !supplied { try deriveTokenizer(in: stage, variant, verified: &verified) }
        let config = try modelConfig(vision: projector != nil)
        if verified["tokenizer/config.json"] == nil {
            verified["tokenizer/config.json"] = try writeNew(config, to: stage.appendingPathComponent("tokenizer/config.json"))
        }
        verified["config.json"] = try writeNew(config, to: stage.appendingPathComponent("config.json"))
        verified["model.json"] = try writeNew(variant.descriptor, to: stage.appendingPathComponent("model.json"))

        let receipt = receipt(model), receipts = receipt.deletingLastPathComponent()
        try fm.createDirectory(at: receipts, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try withReceiptLock(receipt) {
            let existing = try existingPackage(model: model, root: root)
            if let existing, existing.stamps != package?.stamps {
                guard projector == nil || existing.hasVision else { throw Failure("package changed during preparation; try again") }
                return
            }
            guard existing?.stamps == package?.stamps else { throw Failure("package removed during preparation") }
            guard try inventory(root: stage, model: model) == verified else { throw Failure("assets changed during preparation") }
            if let package {
                try package.swap(stage, with: root, updated: verified, receipt: receipt)
            } else {
                // Publish the receipt first so a crash cannot leave an unreceipted root.
                try publishReceipt(JSONEncoder().encode(verified), to: receipt)
                guard renamex_np(stage.path, root.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure("cannot publish " + root.path) }
            }
        }
    }

    // install/gguf.py model_config and vision_config for the pinned Qwen4
    // target and qwen3vl_merger tower, serialized with models.json_bytes.
    private static func modelConfig(vision: Bool) throws -> Data {
        let tower = """
        ,
          "vision_config": {
            "deepstack_visual_indexes": [],
            "depth": 27,
            "hidden_act": "gelu_pytorch_tanh",
            "hidden_size": 1152,
            "in_channels": 3,
            "intermediate_size": 4304,
            "num_heads": 16,
            "num_position_embeddings": 2304,
            "out_hidden_size": 2048,
            "patch_size": 16,
            "spatial_merge_size": 2,
            "temporal_patch_size": 2
          }
        """
        let config = """
        {
          "model_type": "qwen4_exp",
          "text_config": {
            "head_dim": 256,
            "hidden_size": 2048,
            "max_position_embeddings": 1048576,
            "model_type": "qwen4_exp_text",
            "num_attention_heads": 16,
            "num_experts": 256,
            "num_hidden_layers": 40,
            "num_key_value_heads": 2,
            "vocab_size": 248320
          }\(vision ? tower : "")
        }

        """
        let asset = vision ? visionConfig : textConfig
        let data = Data(config.utf8)
        guard data.count == asset.bytes, hex(SHA256.hash(data: data)) == asset.sha256 else {
            throw Failure("derived configuration mismatch")
        }
        return data
    }

    // Splash 1.7.8's install/gguf.py: gpt2/qwen4, ByteLevel BPE with ignore_merges.
    // No upstream tokenizer.json is byte-equivalent. Read just the indexed metadata
    // from the already SHA-verified first shard; the offsets and the text profile
    // belong to each variant's immutable GGUF, not to a general-purpose GGUF parser.
    private static func deriveTokenizer(in stage: URL, _ variant: Variant, verified: inout [String: String]) throws {
        let assets = variant.assets
        let target = try FileHandle(forReadingFrom: stage.appendingPathComponent("target/" + variant.first))
        defer { try? target.close() }
        let templatePath = "tokenizer/chat_template.jinja"
        let templateStart = variant.templateStart, end = templateStart + Int(assets[templatePath]!.bytes)
        guard let header = try target.read(upToCount: end), header.count == end else { throw Failure("truncated tokenizer metadata") }
        func store<D: DataProtocol>(_ bytes: D, _ path: String) throws {
            let asset = assets[path]!
            guard bytes.count == Int(asset.bytes), hex(SHA256.hash(data: bytes)) == asset.sha256 else {
                throw Failure("derived tokenizer mismatch: " + path)
            }
            verified[path] = try writeNew(bytes, to: stage.appendingPathComponent(path))
        }
        try store(header[templateStart..<end], templatePath)
        try header.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            // GGUF strings have a little-endian UInt64 length followed by UTF-8.
            func string(at offset: inout Int) throws -> Slice<UnsafeBufferPointer<UInt8>> {
                guard offset <= raw.count - 8 else { throw Failure("truncated GGUF string") }
                let length = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                offset += 8
                guard length <= raw.count - offset else { throw Failure("invalid GGUF string length") }
                let start = offset
                offset += Int(length)
                return bytes[start..<offset]
            }
            let path = "tokenizer/tokenizer.json"
            var json = [UInt8]()
            json.reserveCapacity(Int(assets[path]!.bytes))
            func emit(_ s: String) { json.append(contentsOf: s.utf8) }
            func quote(_ token: Slice<UnsafeBufferPointer<UInt8>>) {
                json.append(34)
                // GGUF's byte-level alphabet contains no literal control characters.
                for byte in token {
                    if byte == 34 || byte == 92 { json.append(92) }
                    json.append(byte)
                }
                json.append(34)
            }
            let bos = variant.bos.map { "\"\($0)\"" } ?? "null"
            var decoder = "{\n  \"added_tokens_decoder\": {"
            emit(#"{"version":"1.0","truncation":null,"padding":null,"added_tokens":["#)
            // The control-token suffix starts here, before the unused [PAD…] tokens.
            var added = variant.added
            for id in 248_044...248_076 {
                let content = String(decoding: try string(at: &added), as: UTF8.self)
                if id != 248_044 { emit(","); decoder += "," }
                emit(#"{"id":\#(id),"content":"\#(content)","single_word":false,"lstrip":false,"rstrip":false,"normalized":false,"special":true}"#)
                decoder += """

                    "\(id)": {
                      "content": "\(content)",
                      "lstrip": false,
                      "normalized": false,
                      "rstrip": false,
                      "single_word": false,
                      "special": true
                    }
                """
            }
            decoder += """

              },
              "bos_token": \(bos),
              "clean_up_tokenization_spaces": false,
              "eos_token": "<|im_end|>",
              "model_max_length": 1048576,
              "pad_token": "<|endoftext|>",
              "tokenizer_class": "TokenizersBackend"
            }

            """
            try store(Data(decoder.utf8), "tokenizer/tokenizer_config.json")
            let byteLevel = #"{"type":"ByteLevel","add_prefix_space":false,"trim_offsets":false,"use_regex":false}"#
            let split = #"{"type":"Split","pattern":{"Regex":"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?[\\p{L}\\p{M}]+|\\p{N}| ?[^\\s\\p{L}\\p{M}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+"},"behavior":"Isolated","invert":false}"#
            emit(#"],"normalizer":null,"pre_tokenizer":{"type":"Sequence","pretokenizers":[\#(split),\#(byteLevel)]},"post_processor":\#(byteLevel),"decoder":{"type":"ByteLevel","add_prefix_space":true,"trim_offsets":true,"use_regex":true},"model":{"type":"BPE","dropout":null,"unk_token":null,"continuing_subword_prefix":null,"end_of_word_suffix":null,"fuse_unk":false,"byte_fallback":false,"ignore_merges":true,"vocab":{"#)
            var vocab = variant.vocab // tokenizer.ggml.tokens, in token ID order
            for id in 0..<248_320 {
                if id & 4095 == 0 { try Task.checkCancellation() }
                if id > 0 { json.append(44) }
                quote(try string(at: &vocab))
                json.append(58)
                emit(String(id))
            }
            emit(#"},"merges":["#)
            var merges = variant.merges // tokenizer.ggml.merges, in rank order
            for rank in 0..<247_587 {
                if rank & 4095 == 0 { try Task.checkCancellation() }
                let pair = try string(at: &merges)
                guard let space = pair.firstIndex(of: 32) else { throw Failure("invalid GGUF merge") }
                if rank > 0 { json.append(44) }
                json.append(91); quote(pair[..<space]); json.append(44); quote(pair[(space + 1)...]); json.append(93)
            }
            emit("]}}")
            try store(json, path)
        }
    }
}
