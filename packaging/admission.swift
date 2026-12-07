import Darwin
import Foundation
import Metal

private let gib = 1_073_741_824.0
private struct Unavailable: Error { let reason: String; init(_ reason: String) { self.reason = reason } }

// Inputs and results are in GiB. Active jobs may be queued, only partly loaded, or
// fully resident. Without evidence of residency never credit them against live demand.
private func plan(physical: Double, metal: Double, live: Double, candidate: Double, active: Double, allowsTrial: Bool = false, compactHeadroom: Bool = false) -> String {
    let reserve = ModelFootprint.reserveGiB(physical: physical)
    let budget = ModelFootprint.budgetGiB(physical: physical, metal: metal)
    // Live free/inactive memory already excludes the resident OS. Only a lone,
    // bounded CPU launch under normal pressure may use the smaller live margin.
    let margin = compactHeadroom && active == 0 ? 1.0 : reserve
    let available = min(physical, live) - margin
    // The library shows the first clause before launch; the remaining clauses are the full estimate.
    let need = String(format: "needs about %.1f GiB", candidate)
    let facts = String(format: "; registered %.1f GiB; model budget %.1f GiB (Metal %.1f GiB); live %.1f GiB before %.1f GiB headroom.", active, max(0, budget), metal, live, margin)
    if candidate > budget { return "blocked " + need + String(format: ", budget is %.1f GiB", max(0, budget)) + facts }
    if candidate + active <= min(budget, available) { return "start " + need + facts }
    // Release is only a best case. The launcher must check again after stopping.
    if active > 0, candidate <= available + active { return "switch stopping other models may make room; " + need + facts }
    if allowsTrial && active == 0 && available > 0 {
        return String(format: "trial %.1f GiB available after OS reserve; starting may cause swapping; ", available) + need + facts
    }
    let shortfall = need + String(format: ", only %.1f GiB live after headroom", max(0, available)) + facts
    if candidate + active <= budget { return "start-anyway " + shortfall }
    return "blocked " + shortfall
}

private func normalMemoryPressure() -> Bool {
    var level: Int32 = 0, size = MemoryLayout<Int32>.size
    return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0
        && size == MemoryLayout<Int32>.size && level == 1
}

private func snapshot() throws -> (physical: Double, metal: Double, live: Double) {
    // The override is in MiB. Zero or an absent sysctl selects Metal's recommendation.
    var mb: UInt64 = 0, length = MemoryLayout<UInt64>.size
    if sysctlbyname("iogpu.wired_limit_mb", &mb, &length, nil, 0) != 0 {
        guard errno == ENOENT else { throw Unavailable("Cannot read the Metal wired memory limit.") }
        mb = 0
    } else if length != 4 && length != 8 { throw Unavailable("Unknown Metal wired memory limit format.") }
    let metal: Double
    if mb > 0 { metal = Double(mb) / 1024 }
    else {
        guard let device = MTLCreateSystemDefaultDevice(), device.recommendedMaxWorkingSetSize > 0 else { throw Unavailable("Metal memory budget unavailable.") }
        metal = Double(device.recommendedMaxWorkingSetSize) / gib
    }
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    var vm = vm_statistics64_data_t(), page: vm_size_t = 0
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
    let capacity = Int(count)
    let status = withUnsafeMutablePointer(to: &vm) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
            host_statistics64(host, HOST_VM_INFO64, $0, &count)
        }
    }
    guard status == KERN_SUCCESS, host_page_size(host, &page) == KERN_SUCCESS, page > 0 else { throw Unavailable("Live VM statistics unavailable.") }
    return (Double(ProcessInfo.processInfo.physicalMemory) / gib, metal, (Double(vm.free_count) + Double(vm.inactive_count)) * Double(page) / gib)
}

private let fm = FileManager.default
private let models = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Models")
private let splitName = try! NSRegularExpression(pattern: #"^(.+-)([0-9]+)(-of-([0-9]+)\.gguf)$"#, options: .caseInsensitive)
private struct InstalledEntry {
    let url: URL, bytes: Double, sourceDevice: dev_t?
}

// --entry is also the controller's preflight. Never return a path until the
// entire shard set, and any grant on which that path depends, has been checked.
private func hubEntry(_ key: String) throws -> InstalledEntry {
    guard !key.isEmpty, key.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { throw Unavailable("Invalid registry key.") }
    struct Record: Decodable { let path: String; let sizes: [Int64]?; let sourceRoot: String? }
    let app = models.appendingPathComponent("LocalModels", isDirectory: true)
    let file = app.appendingPathComponent("installed/\(key).json", isDirectory: false)
    let record = try JSONDecoder().decode(Record.self, from: readLocalModelRecord(file, upTo: modelRegistryRecordLimit))
    let path = record.path
    let invalid = Unavailable("Invalid or no longer approved GGUF location.")
    guard ModelFolderGrant.clean(path) else { throw invalid }
    let entry = URL(fileURLWithPath: path, isDirectory: false)
    guard entry.pathExtension.lowercased() == "gguf" else { throw invalid }
    let device: dev_t?
    if let root = record.sourceRoot {
        guard record.sizes?.isEmpty == false, !entry.lastPathComponent.lowercased().contains("mmproj"),
              ModelFolderGrant.registryKey(for: path) == key,
              let approved = ModelFolderGrant.device(for: path, sourceRoot: root, in: app) else { throw invalid }
        device = approved
    } else {
        guard path.hasPrefix(models.appendingPathComponent("Hub", isDirectory: true).path + "/") else { throw invalid }
        device = nil
    }
    let sizes = record.sizes
    func memberBytes(_ url: URL, index: Int, count: Int) throws -> Double {
        guard sizes == nil || sizes?.count == count,
              let bytes = GGUFMagic.fileBytes(url, expectedBytes: sizes?[index], parts: count, sourceDevice: device,
                                              validateEntrypoint: device != nil && index == 0) else {
            throw Unavailable("Missing or incomplete installed GGUF files.")
        }
        return Double(bytes)
    }
    let name = entry.lastPathComponent as NSString
    guard let m = splitName.firstMatch(in: name as String, range: NSRange(location: 0, length: name.length)) else {
        return InstalledEntry(url: entry, bytes: try memberBytes(entry, index: 0, count: 1), sourceDevice: device)
    }
    let number = name.substring(with: m.range(at: 2)), suffix = name.substring(with: m.range(at: 3))
    guard Int(number) == 1, let n = Int(name.substring(with: m.range(at: 4))), (1...65535).contains(n), number.count <= 8 else { throw Unavailable("Invalid GGUF shard entry.") }
    let prefix = name.substring(with: m.range(at: 1)), directory = entry.deletingLastPathComponent()
    var total = 0.0
    for i in 1...n {
        let digits = String(i), padded = String(repeating: "0", count: max(0, number.count - digits.count)) + digits
        total += try memberBytes(directory.appendingPathComponent(prefix + padded + suffix), index: i - 1, count: n)
    }
    return InstalledEntry(url: entry, bytes: total, sourceDevice: device)
}

private func estimate(_ id: String, requireInstalled: Bool, includeContext: Bool = true) throws -> (need: Double, cpu: Bool) {
    // Pinned artifact lengths match StarterModels.swift. Reserve the full expected
    // amount even while a starter is downloading, or after a mapped file is removed.
    let artifacts: [(String, Int)]
    switch id {
    case CoderModel.id:
        guard !requireInstalled || CoderModel.installed(in: models) else { throw Unavailable("Missing or incomplete pinned DeepSeek V4.1 Coder shards.") }
        return (CoderModel.requiredGiB, false)
    case "qwen": artifacts = [("Qwen3.6-35B-A3B/Qwen3.6-35B-A3B-UD-Q4_K_M.gguf", 22_134_528_992)]
    case "deepseek": artifacts = [5_257_664, 49_956_780_160, 40_964_890_464].enumerated().map {
        ("DeepSeek-V4-Flash-0731/UD-IQ2_M/DeepSeek-V4-Flash-0731-UD-IQ2_M-0000\($0.offset + 1)-of-00003.gguf", $0.element)
    }
    default:
        guard id.hasPrefix("hub-") else { throw Unavailable("Unknown model identifier.") }
        let entry = try hubEntry(String(id.dropFirst(4)))
        let profile = includeContext ? context(entry.url, device: entry.sourceDevice, weightBytes: entry.bytes) : (tokens: baseContext, extraGiB: 0.0, cpu: false)
        if profile.cpu { return (ModelFootprint.compactGiB(bytes: entry.bytes, cacheGiB: profile.extraGiB), true) }
        return (ModelFootprint.baseGiB(id: id, weightBytes: entry.bytes) + profile.extraGiB, false)
    }
    var bytes = 0.0
    for (path, expected) in artifacts {
        let url = models.appendingPathComponent(path)
        if requireInstalled {
            guard GGUFMagic.fileBytes(url, expectedBytes: Int64(expected), parts: artifacts.count, allowLinkedDirectories: true) != nil else {
                throw Unavailable("Missing or incomplete installed starter model files.")
            }
            bytes += Double(expected)
            continue
        }
        let actual = fm.fileExists(atPath: url.path) ? try fileBytesAllowingDownload(url) : 0
        bytes += Double(max(expected, actual))
    }
    let extra = includeContext && id == "qwen" ? context(models.appendingPathComponent(artifacts[0].0), allowLinkedDirectories: true).extraGiB : 0
    return (ModelFootprint.baseGiB(id: id, weightBytes: bytes) + extra, false)
}

private func fileBytesAllowingDownload(_ url: URL) throws -> Int {
    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard values.isRegularFile == true, let size = values.fileSize else { throw Unavailable("Cannot size starter model.") }
    return size
}

// Long context lets coding agents fit their tool prompts. Any model whose attention
// cache cannot be sized from its GGUF metadata keeps the 8K context covered above.
private let baseContext = 8_192, longContext = 65_536

private func context(_ id: String, expectedEntry: String? = nil) throws -> (tokens: Int, extraGiB: Double, cpu: Bool) {
    if id == CoderModel.id { return (4096, 0, false) }
    if id == "qwen" {
        return context(models.appendingPathComponent("Qwen3.6-35B-A3B/Qwen3.6-35B-A3B-UD-Q4_K_M.gguf"), allowLinkedDirectories: true)
    }
    if id.hasPrefix("hub-") {
        let entry = try hubEntry(String(id.dropFirst(4)))
        if let expectedEntry, !entry.url.path.utf8.elementsEqual(expectedEntry.utf8) {
            throw Unavailable("Installed model changed during launch.")
        }
        return context(entry.url, device: entry.sourceDevice, weightBytes: entry.bytes)
    }
    return (baseContext, 0, false)
}

private func context(_ url: URL, device: dev_t? = nil, allowLinkedDirectories: Bool = false, weightBytes: Double = 0) -> (tokens: Int, extraGiB: Double, cpu: Bool) {
    guard let meta = GGUFMetadata(url, device: device, allowLinkedDirectories: allowLinkedDirectories),
          let trained = meta.trainedContext, let perToken = meta.kvBytesPerToken else { return (baseContext, 0, false) }
    if meta.isLlama, ModelFootprint.compactCandidate(bytes: weightBytes, physicalGiB: Double(ProcessInfo.processInfo.physicalMemory) / gib) {
        let tokens = min(trained, ModelFootprint.compactContext)
        return (tokens, perToken * Double(tokens) / gib, true)
    }
    let tokens = max(baseContext, min(longContext, trained))
    return (tokens, perToken * Double(tokens - baseContext) / gib, false)
}

// Reads a bounded GGUF header and metadata prefix; never tensor data. Metadata
// larger than the prefix fails to parse and keeps the base context.
private struct GGUFMetadata {
    private static let recurrentLayers = ".attention.recurrent_layers"
    private static let wanted = [".block_count", ".context_length", ".embedding_length", ".attention.head_count",
                                 ".attention.head_count_kv", ".attention.key_length", ".attention.value_length", ".full_attention_interval", recurrentLayers]
    private var architecture = "", numbers: [String: [Int]] = [:]
    private var recurrentMasks: [String: Data] = [:]

    init?(_ url: URL, device: dev_t?, allowLinkedDirectories: Bool) {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY | (allowLinkedDirectories ? O_NOFOLLOW : O_NOFOLLOW_ANY))
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        if let device, !ModelFolderGrant.matches(fd, device: device) { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              let data = try? file.read(upToCount: 64 << 20) else { return nil }
        var reader = GGUFReader(data)
        func take(_ n: Int) -> Int? { reader.take(n) }
        func le<T: FixedWidthInteger>(_ type: T.Type) -> Int? {
            reader.raw(type).flatMap { Int(exactly: T(littleEndian: $0)) }
        }
        func bytes() -> Range<Int>? {
            guard let n = le(UInt64.self), let at = take(n) else { return nil }
            return at..<(at + n)
        }
        func read(_ type: Int, into out: inout [Int]?) -> Bool {
            let value: Int?
            switch type {
            case 0: value = le(UInt8.self)
            case 1: value = le(Int8.self)
            case 2: value = le(UInt16.self)
            case 3: value = le(Int16.self)
            case 4: value = le(UInt32.self)
            case 5: value = le(Int32.self)
            case 10: value = le(UInt64.self)
            case 11: value = le(Int64.self)
            case 6: return take(4) != nil
            case 7: return take(1) != nil
            case 12: return take(8) != nil
            case 8: return bytes() != nil
            case 9:
                guard let inner = le(UInt32.self), inner != 9, let count = le(UInt64.self), count <= 1 << 24 else { return false }
                for _ in 0..<count where !read(inner, into: &out) { return false }
                return true
            default: return false
            }
            guard let value else { return false }
            out?.append(value)
            return true
        }
        guard le(UInt32.self) == Int(GGUFMagic.magicLE), let version = le(UInt32.self), (2...3).contains(version),
              le(UInt64.self) != nil, let count = le(UInt64.self), count <= 65_536 else { return nil }
        for _ in 0..<count {
            guard let name = bytes(), let type = le(UInt32.self) else { return nil }
            let key = String(decoding: data[name], as: UTF8.self)
            if key == "general.architecture", type == 8 {
                guard let value = bytes() else { return nil }
                architecture = String(decoding: data[value], as: UTF8.self)
                continue
            }
            let field = Self.wanted.first(where: key.hasSuffix)
            if field == Self.recurrentLayers {
                // GGUF ARRAY<BOOL>: one byte per block, not a bitset or an integer array.
                guard type == 9, le(UInt32.self) == 7, let count = le(UInt64.self), count <= 1 << 24,
                      let at = take(count) else { return nil }
                recurrentMasks[key] = data[at..<(at + count)]
                continue
            }
            var kept: [Int]? = field == nil ? nil : []
            guard read(type, into: &kept) else { return nil }
            if let kept { numbers[key] = kept }
        }
        guard !architecture.isEmpty else { return nil }
    }

    private func list(_ suffix: String) -> [Int]? { numbers[architecture + suffix] }
    private func one(_ suffix: String) -> Int? { list(suffix).flatMap { $0.count == 1 ? $0[0] : nil } }

    var isLlama: Bool { architecture == "llama" }
    var trainedContext: Int? { one(".context_length").flatMap { $0 > 0 ? $0 : nil } }

    // F16 K and V per token. An explicit mask identifies full-attention layers
    // directly; older files encode their distribution with head counts or an interval.
    var kvBytesPerToken: Double? {
        guard let blocks = one(".block_count"), blocks > 0, let heads = list(".attention.head_count")?.max(), heads > 0,
              let kv = list(".attention.head_count_kv") ?? list(".attention.head_count") else { return nil }
        let mask = recurrentMasks[architecture + Self.recurrentLayers]
        let kvHeads: Double
        if let mask {
            guard mask.count == blocks, kv.count == blocks || kv.count == 1 else { return nil }
            var total = 0.0
            for (layer, recurrent) in mask.enumerated() {
                let count = kv[kv.count == 1 ? 0 : layer]
                guard recurrent <= 1, count >= 0 else { return nil }
                if recurrent == 0 { total += Double(count) }
            }
            kvHeads = total
        } else if kv.count == blocks {
            kvHeads = kv.reduce(0.0) { $0 + Double($1) }
        } else if kv.count == 1 {
            let interval = one(".full_attention_interval") ?? 1
            guard interval > 0 else { return nil }
            kvHeads = Double(kv[0]) * Double(blocks / interval)
        } else { return nil }
        let width = one(".embedding_length").map { $0 / heads }
        guard let key = one(".attention.key_length") ?? width, let value = one(".attention.value_length") ?? width,
              kvHeads > 0, key > 0, value > 0 else { return nil }
        return kvHeads * (Double(key) + Double(value)) * 2
    }
}

@main
struct AdmissionMain {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        #if ADMISSION_TEST
        if args.count == 2, args[0] == "--context" {
            let profile = context(URL(fileURLWithPath: args[1]))
            print(profile.tokens, profile.extraGiB)
            return
        }
        // Pure policy harness: physical, Metal, live, candidate footprint, registered footprint (GiB).
        let fixture = args.compactMap(Double.init)
        guard args.count == 5, fixture.count == 5, fixture.allSatisfy({ $0.isFinite && $0 >= 0 }) else { exit(2) }
        print(plan(physical: fixture[0], metal: fixture[1], live: fixture[2], candidate: fixture[3], active: fixture[4]))
        #else
        guard setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else { exit(1) }
        if args.first == "--launch-profile", args.count == 2 || (args.count == 3 && args[1].hasPrefix("hub-")) {
            guard let result = try? context(args[1], expectedEntry: args.count == 3 ? args[2] : nil) else { exit(1) }
            print("\(result.cpu ? "cpu" : "metal"):\(result.tokens)"); return
        }
        if args.count == 2, args[0] == "--entry", args[1].hasPrefix("hub-") {
            guard let entry = try? hubEntry(String(args[1].dropFirst(4))) else { exit(1) }
            print(entry.url.path); return
        }
        if args.count == 2, args[0] == "--check-files" {
            do { _ = try estimate(args[1], requireInstalled: true, includeContext: false); print("ok") }
            catch let problem as Unavailable { print("blocked " + problem.reason); exit(1) }
            catch { print("blocked Cannot verify installed model files."); exit(1) }
            return
        }
        guard let candidate = args.first else { exit(2) }
        do {
            let machine = try snapshot(), need = try estimate(candidate, requireInstalled: true)
            let active = try Set(args.dropFirst()).reduce(0.0) { total, id in total + (try estimate(id, requireInstalled: false)).need }
            let normal = active == 0 && (need.cpu || candidate == CoderModel.id) && normalMemoryPressure()
            print(plan(physical: machine.physical, metal: machine.metal, live: machine.live, candidate: need.need, active: active, allowsTrial: normal && candidate == CoderModel.id, compactHeadroom: normal && need.cpu))
        } catch let problem as Unavailable { print("blocked " + problem.reason) }
        catch { print("blocked Cannot estimate all registered weights and GGUF shards. Check installed model files.") }
        #endif
    }
}
