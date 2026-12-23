import CryptoKit
import Darwin
import Foundation
import MachO
import Metal
import Security

private let gib = 1_073_741_824.0
private struct Unavailable: Error { let reason: String; init(_ reason: String) { self.reason = reason } }

// Another registered job: its whole reservation, and the memory its processes hold wired.
private struct Claim {
    let reservation: Double
    var wired = 0.0
}

// Inputs and results are in GiB. Other jobs may be queued, only partly loaded, asleep or
// fully resident. Every reservation counts against the budget. Against live memory (free
// plus inactive pages) a job is credited only what it demonstrably holds outside those
// counts, its wired pages, so just the rest of that reservation is still to be taken.
// The rest of a footprint may be inactive, and so already counted as live, or compressed.
// Without that evidence, or outside normal memory pressure, a job is charged in full.
private func plan(physical: Double, metal: Double, live: Double, candidate: Double, claims: [Claim], creditWired: Bool, allowsTrial: Bool = false, compactHeadroom: Bool = false, normalSplash: Bool = false, rotation: Bool = false) -> String {
    let active = claims.reduce(0) { $0 + $1.reservation }
    let wired = creditWired ? claims.reduce(0) { $0 + min($1.reservation, $1.wired) } : 0
    let reserve = ModelFootprint.reserveGiB(physical: physical)
    let budget = ModelFootprint.budgetGiB(physical: physical, metal: metal)
    // Splash is charged its full pool cap. For a lone launch at normal pressure,
    // require that cap to fit live memory without subtracting the OS reserve again.
    // The physical/Metal budget above still includes the normal OS reserve.
    let margin = normalSplash && active == 0 ? 0.0 : compactHeadroom && active == 0 ? 1.0 : reserve
    let available = min(physical, live) - margin
    // Optional concurrency must never require a switch, a swap warning, or
    // borrowing the OS reserve. Re-admit the same window with two slots.
    if rotation && (!creditWired || candidate + active > budget || candidate + active - wired > available) {
        return "compact"
    }
    // The library shows the first clause before launch; the remaining clauses are the full estimate.
    let need = String(format: "needs about %.1f GiB", candidate)
    let registered = String(format: "; registered %.1f GiB", active) + (wired >= 0.05 ? String(format: " (%.1f GiB wired)", wired) : "")
    let facts = registered + String(format: "; model budget %.1f GiB (Metal %.1f GiB); live %.1f GiB before %.1f GiB headroom.", max(0, budget), metal, live, margin)
    if candidate > budget { return "blocked " + need + String(format: ", budget is %.1f GiB", max(0, budget)) + facts }
    if candidate + active <= budget, candidate + active - wired <= available { return "start " + need + facts }
    // Release is only a best case, so it stays the whole reservation: a stop also returns
    // memory that was never wired. The launcher must check again after stopping.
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

private func processUsage(_ pid: pid_t) -> rusage_info_v4? {
    var usage = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &usage) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    return status == 0 ? usage : nil
}

private func processOwner(_ pid: pid_t) -> (parent: pid_t, user: uid_t)? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return (pid_t(info.pbi_ppid), info.pbi_uid)
}

// KERN_PROCARGS2: argc, the executable path and its padding, argc arguments, then the
// environment the process was launched with, up to an empty string.
private func launchEnvironment(_ pid: pid_t, contains entry: String) -> Bool {
    var name = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
    let header = MemoryLayout<Int32>.size
    guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > header else { return false }
    var block = [UInt8](repeating: 0, count: size)
    guard sysctl(&name, 3, &block, &size, nil, 0) == 0, size > header, size <= block.count else { return false }
    var arguments = block.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
    var index = block[header..<size].firstIndex(of: 0) ?? size
    while index < size, block[index] == 0 { index += 1 }
    while arguments > 0, let end = block[index..<size].firstIndex(of: 0) { index = end + 1; arguments -= 1 }
    guard arguments == 0 else { return false }
    return block[index..<size].split(separator: 0, omittingEmptySubsequences: false).prefix { !$0.isEmpty }
        .contains { $0.elementsEqual(entry.utf8) }
}

// The processes of one registered job: the one launchd reported for it and its descendants
// (a Splash engine is the worker's child and holds nearly all of the job's memory).
// A PID alone is not the job. Trust it only while it is a launchd child of this user that
// was launched with the registration's own reservation, and is still the same process
// after being read. Empty when any of that cannot be shown; nothing here signals a process.
private func jobProcesses(_ root: pid_t, launchedWith entry: String) -> [(pid: pid_t, footprint: UInt64, wired: UInt64)] {
    let user = getuid()
    guard root > 1, let before = processUsage(root), let owner = processOwner(root), owner.parent == 1, owner.user == user,
          launchEnvironment(root, contains: entry), let usage = processUsage(root),
          usage.ri_proc_start_abstime == before.ri_proc_start_abstime else { return [] }
    var found = [(pid: root, footprint: usage.ri_phys_footprint, wired: usage.ri_wired_size)], next = 0
    var children = [pid_t](repeating: 0, count: 1024)
    while next < found.count {
        let parent = found[next].pid
        next += 1
        let count = Int(proc_listchildpids(parent, &children, Int32(children.count * MemoryLayout<pid_t>.size)))
        for child in children.prefix(max(0, count)) where !found.contains(where: { $0.pid == child }) {
            // Read first, then confirm the parent: a recycled PID is not this job's memory.
            guard let usage = processUsage(child), let owner = processOwner(child),
                  owner.parent == parent, owner.user == user else { continue }
            found.append((pid: child, footprint: usage.ri_phys_footprint, wired: usage.ri_wired_size))
        }
    }
    return found
}

private func hardwareLimits() throws -> (physical: Double, metal: Double) {
    #if ADMISSION_TEST
    // Deterministic static limits for file-backed fixtures. Production never
    // consults the environment for a hardware budget.
    guard let value = ProcessInfo.processInfo.environment["ADMISSION_TEST_METAL_GIB"],
          let metal = Double(value), metal.isFinite, metal >= 0 else { throw Unavailable("Missing test memory budget.") }
    return (128, metal)
    #else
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
    return (Double(ProcessInfo.processInfo.physicalMemory) / gib, metal)
    #endif
}

private func snapshot() throws -> (physical: Double, metal: Double, live: Double) {
    let limits = try hardwareLimits()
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
    return (limits.physical, limits.metal, (Double(vm.free_count) + Double(vm.inactive_count)) * Double(page) / gib)
}

private let models = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Models")
private let splitName = try! NSRegularExpression(pattern: #"^(.+-)([0-9]+)(-of-([0-9]+)\.gguf)$"#, options: .caseInsensitive)
private struct InstalledEntry {
    let url: URL, bytes: Double, sourceDevice: dev_t?
    var projector: (url: URL, bytes: Int64)?
    var mlx: MLXMetadata?
}

// Never return a path until the entire shard set and its grant have been checked.
private func hubEntry(_ key: String, asDraft: Bool) throws -> InstalledEntry {
    guard !key.isEmpty, key.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { throw Unavailable("Invalid registry key.") }
    struct Record: Decodable { let path: String; let sizes: [Int64]?; let sourceRoot: String?; let mmprojPath: String?; let mmprojBytes: Int64?; let backend: String? }
    let app = models.appendingPathComponent("LocalModels", isDirectory: true)
    let file = app.appendingPathComponent("installed/\(key).json", isDirectory: false)
    let record = try JSONDecoder().decode(Record.self, from: readLocalModelRecord(file, upTo: modelRegistryRecordLimit))
    let path = record.path
    let invalid = Unavailable("Invalid or no longer approved model location.")
    guard ModelFolderGrant.clean(path), !SplashPackage.contains(URL(fileURLWithPath: path)) else { throw invalid }
    if record.backend == "mlx" {
        guard !asDraft else { throw Unavailable("MLX models cannot be used as llama.cpp draft models.") }
        let entry = URL(fileURLWithPath: path, isDirectory: true)
        let device: dev_t?
        if let root = record.sourceRoot {
            guard record.sizes?.isEmpty == false,
                  ModelFolderGrant.registryKey(for: path) == key,
                  let approved = ModelFolderGrant.device(for: path, sourceRoot: root, in: app) else { throw invalid }
            device = approved
        } else {
            guard path.hasPrefix(models.appendingPathComponent("Hub", isDirectory: true).path + "/") else { throw invalid }
            device = nil
        }
        guard let mlx = MLXMetadata.inspect(directory: entry, device: device, expectedSizes: record.sizes) else {
            throw Unavailable("Missing or incomplete installed MLX model files.")
        }
        return InstalledEntry(url: entry, bytes: Double(mlx.totalWeightBytes), sourceDevice: device, mlx: mlx)
    }
    let entry = URL(fileURLWithPath: path, isDirectory: false)
    guard entry.pathExtension.lowercased() == "gguf", !entry.lastPathComponent.lowercased().contains("mmproj") else { throw invalid }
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
    var projector: (url: URL, bytes: Int64)?
    if !asDraft, record.mmprojPath != nil || record.mmprojBytes != nil {
        guard ModelFolderGrant.registryKey(for: path) == key,
              let path = record.mmprojPath, ModelFolderGrant.clean(path), let size = record.mmprojBytes else {
            throw Unavailable("Invalid model projector association.")
        }
        let file = URL(fileURLWithPath: path)
        guard ModelProjector.matches(file, model: entry), ModelProjector.valid(file, expectedBytes: size, device: device) else {
            throw Unavailable("The associated model projector is invalid or incomplete.")
        }
        projector = (file, size)
    }
    func memberBytes(_ url: URL, index: Int, count: Int) throws -> Double {
        guard sizes == nil || sizes?.count == count,
              let bytes = GGUFMagic.fileBytes(url, expectedBytes: sizes?[index], parts: count, sourceDevice: device,
                                              validateEntrypoint: (asDraft || device != nil) && index == 0) else {
            throw Unavailable("Missing or incomplete installed GGUF files.")
        }
        return Double(bytes)
    }
    var total = 0.0
    try visitFamily(entry) { file, index, count in
        total += try memberBytes(file, index: index, count: count)
    }
    return InstalledEntry(url: entry, bytes: total, sourceDevice: device, projector: projector)
}

private func visitFamily(_ entry: URL, _ visit: (URL, Int, Int) throws -> Void) throws {
    let name = entry.lastPathComponent as NSString
    guard let m = splitName.firstMatch(in: name as String, range: NSRange(location: 0, length: name.length)) else {
        return try visit(entry, 0, 1)
    }
    let number = name.substring(with: m.range(at: 2)), suffix = name.substring(with: m.range(at: 3))
    guard Int(number) == 1, let n = Int(name.substring(with: m.range(at: 4))), (1...65535).contains(n), number.count <= 8 else { throw Unavailable("Invalid GGUF shard entry.") }
    let prefix = name.substring(with: m.range(at: 1)), directory = entry.deletingLastPathComponent()
    for i in 1...n {
        let digits = String(i), padded = String(repeating: "0", count: max(0, number.count - digits.count)) + digits
        try visit(directory.appendingPathComponent(prefix + padded + suffix), i - 1, n)
    }
}

private extension MeasuredStrategy {
    static func preferred(id: String, path: String, context: Int, slots: Int, kv: KVCacheQuantization,
                          projector: String?, controlRoot: URL, hasMTP: Bool,
                          publisher: @autoclosure () -> String) -> SpeculationStrategy? {
        let records = ModelBenchmarkResult.load(id: id, controlRoot: controlRoot)
        guard records.count >= 2 else { return nil }
        var files = [URL]()
        do { try visitFamily(URL(fileURLWithPath: path)) { file, _, _ in files.append(file) } }
        catch { return nil }
        if let projector { files.append(URL(fileURLWithPath: projector)) }
        guard let artifact = artifact(files) else { return nil }
        var target = ModelBenchmarkResult.Config(modelID: id, artifact: artifact, backend: "metal", contextTokens: context,
                                                 kvCache: kv.rawValue, parallelSlots: slots, draftPath: nil, mtp: hasMTP)
        let defaults = publisher()
        target.resolveSettings(controlRoot: controlRoot, publisher: defaults == "default" ? nil : defaults)
        return winner(in: records, matching: target, hasMTP: hasMTP)
    }
}

private let baseContext = 8192
private let controlRoot = models.appendingPathComponent("LocalModels")

private func installed(_ id: String, asDraft: Bool = false) throws -> InstalledEntry {
    if id.hasPrefix("hub-") { return try hubEntry(String(id.dropFirst(4)), asDraft: asDraft) }
    if id == CoderModel.id {
        guard CoderModel.installed(in: models) else { throw Unavailable("Missing or incomplete pinned DeepSeek V4.1 Coder shards.") }
        return InstalledEntry(url: models.appendingPathComponent(CoderModel.directory + "/" + CoderModel.firstShard), bytes: 0, sourceDevice: nil)
    }
    let files: [(String, Int64)]
    switch id {
    case "qwen": files = [("Qwen3.6-35B-A3B/Qwen3.6-35B-A3B-UD-Q4_K_M.gguf", 22_134_528_992)]
    case "deepseek": files = [5_257_664, 49_956_780_160, 40_964_890_464].enumerated().map {
        ("DeepSeek-V4-Flash-0731/UD-IQ2_M/DeepSeek-V4-Flash-0731-UD-IQ2_M-0000\($0.offset + 1)-of-00003.gguf", $0.element)
    }
    default: throw Unavailable("Unknown model identifier.")
    }
    for (path, size) in files {
        guard GGUFMagic.fileBytes(models.appendingPathComponent(path), expectedBytes: size, parts: files.count,
                                  allowLinkedDirectories: true, validateEntrypoint: asDraft) != nil else {
            throw Unavailable("Missing or incomplete installed starter model files.")
        }
    }
    return InstalledEntry(url: models.appendingPathComponent(files[0].0), bytes: files.reduce(0) { $0 + Double($1.1) }, sourceDevice: nil)
}

// Only a declared distribution is actionable. Missing filters are neutral,
// never inferred from the name, architecture, or a family preset.
private func samplingLine(temp: Double, topP: Double, minP: Double?, repeatPenalty: Double?) -> String {
    let minP = minP ?? 0, repeatPenalty = repeatPenalty ?? 1
    guard SamplingPreset.valid(temp, topP, minP, repeatPenalty) else { return "default" }
    let locale = Locale(identifier: "en_US_POSIX")
    func decimal(_ value: Double) -> String {
        var text = String(format: "%.6f", locale: locale, value == 0 ? 0 : value)
        while text.hasSuffix("0") && text.count > 4 { text.removeLast() }
        return text
    }
    return "\(decimal(temp)) \(decimal(topP)) \(decimal(minP)) \(decimal(repeatPenalty))"
}

private func publisherSamplingDefaults(id: String) -> String {
    guard let entry = try? installed(id) else { return "default" }
    if entry.mlx != nil {
        guard let config = MLXMetadata.generationConfig(directory: entry.url, device: entry.sourceDevice),
              config.do_sample != false else { return "default" }
        return samplingLine(temp: config.temperature, topP: config.top_p, minP: config.min_p, repeatPenalty: config.repetition_penalty)
    }
    return GGUFMetadata(entry.url, device: entry.sourceDevice, allowLinkedDirectories: id == "qwen" || id == CoderModel.id)?
        .publisherSamplingDefaults ?? "default"
}

// Pinned starters use a fixed window. The DeepSeek flash shard carries a 1M
// trained window and 2 KiB per token of MLA cache at F16. Pick the largest
// preset that fits the machine budget — 64K where the wired limit allows it,
// 32K on a 96 GiB limit — and keep the compact profile if metadata cannot size it.
private func pinnedContext(for id: String, meta: GGUFMetadata?, base: Double, budget: Double) -> (tokens: Int, kv: Double) {
    if id == CoderModel.id { return (CoderModel.contextTokens, 0) }
    if id == "deepseek", let meta, let trained = meta.trainedContext, let kv = meta.kvBytesPerToken, kv > 0 {
        let native = min(trained, 65_536)
        guard budget > base else { return (ModelFootprint.compactContext, kv) }
        let available = budget - base
        let covered = kv * 8_192
        let tokens = [65_536, 32_768, 8_192].first { $0 <= native && Double($0) * kv - covered <= available * ModelFootprint.gib }
        return (tokens ?? ModelFootprint.compactContext, kv)
    }
    return (ModelFootprint.compactContext, 0)
}

private func contextInfo(metadata: GGUFMetadata?, configurable: Bool, compactCandidate: Bool, weightBytes: Double,
                         targetBase: Double, auxiliaryGiB: Double, draftKV: Double, budget: Double,
                         defaultTokens: Int = 4096, fixedKV: Double = 0,
                         extraReplayBytesPerSlot: Double = 0) -> (ModelContextInfo, Bool) {
    let trained: Int, tokens: Int, kv: Double, base: Double, adjustable: Bool, cpu: Bool
    if configurable, let context = metadata?.trainedContext, let perToken = metadata?.kvBytesPerToken {
        trained = context
        cpu = compactCandidate && metadata?.isLlama == true
        adjustable = !cpu
        tokens = cpu ? min(context, ModelFootprint.compactContext) : context
        kv = cpu ? 0 : perToken
        base = cpu ? ModelFootprint.compactGiB(bytes: weightBytes, cacheGiB: perToken * Double(tokens) / gib) : targetBase
    } else {
        trained = metadata?.trainedContext ?? (configurable ? baseContext : defaultTokens)
        tokens = min(trained, configurable ? baseContext : defaultTokens)
        kv = configurable ? 0 : fixedKV; base = targetBase; adjustable = false; cpu = false
    }
    return (ModelContextInfo(trainedContext: trained, defaultTokens: tokens, kvBytesPerToken: kv,
                             baseGiB: base + auxiliaryGiB, budgetGiB: budget, draftKVBytesPerToken: draftKV,
                             allowsOverrides: adjustable, supportsQuantizedKV: adjustable && metadata?.supportsQ8KV == true,
                             extraReplayBytesPerSlot: extraReplayBytesPerSlot), cpu)
}

// Use the app's signed Info.plist, not an executable named by a receipt or a preference.
// The inexpensive check is sufficient for a settings preview. Before a launch or
// destructive switch, also verify the app's full resource and nested code seal.
private func verifySplashRuntime(fullSeal: Bool) throws {
    let invalid = Unavailable("The signed Splash runtime is missing or damaged. Use a Roster build with Splash, or select llama.cpp.")
    var chip = [CChar](repeating: 0, count: 128), size = chip.count
    guard #available(macOS 26.4, *),
          sysctlbyname("machdep.cpu.brand_string", &chip, &size, nil, 0) == 0,
          String(cString: chip) == "Apple M5 Max" else {
        throw Unavailable("Splash requires Apple M5 Max and macOS 26.4 or newer.")
    }
    var path = [CChar](repeating: 0, count: Int(PATH_MAX)), capacity = UInt32(path.count)
    guard _NSGetExecutablePath(&path, &capacity) == 0 else { throw invalid }
    let helpers = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath().deletingLastPathComponent()
    let app = helpers.deletingLastPathComponent().deletingLastPathComponent()
    let worker = helpers.appendingPathComponent("splash-worker")
    guard helpers.path == app.appendingPathComponent("Contents/Helpers").path,
          worker.resolvingSymlinksInPath().path == worker.path, access(worker.path, X_OK) == 0 else { throw invalid }
    let resources = app.appendingPathComponent("Contents/Resources/splash-engine")
    let engine = resources.appendingPathComponent("splash")
    for name in ["splash", "splash.metallib", "host-step.metallib"] {
        let file = resources.appendingPathComponent(name)
        var st = stat()
        guard file.resolvingSymlinksInPath().path == file.path, lstat(file.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0 else { throw invalid }
    }
    guard access(engine.path, X_OK) == 0 else { throw invalid }
    func signingInfo(_ url: URL, flags: UInt32) throws -> NSDictionary {
        var code: SecStaticCode?, info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: flags).union(.noNetworkAccess), nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info else { throw invalid }
        return info as NSDictionary
    }
    let owner = try signingInfo(app, flags: fullSeal ? kSecCSCheckNestedCode | kSecCSStrictValidate : kSecCSBasicValidateOnly)
    let signed = try signingInfo(worker, flags: kSecCSStrictValidate)
    if fullSeal { _ = try signingInfo(engine, flags: kSecCSStrictValidate) }
    guard owner[kSecCodeInfoIdentifier as String] as? String == "local.roster.model-controls",
          let plist = owner[kSecCodeInfoPList as String] as? [String: Any],
          let expected = plist["RosterSplashWorkerCDHash"] as? String,
          let hash = signed[kSecCodeInfoUnique as String] as? Data, !hash.isEmpty,
          hash.map({ String(format: "%02x", $0) }).joined() == expected else { throw invalid }
}

private func splashPackage(_ entry: InstalledEntry, id: String, budget: Double? = nil) throws -> SplashPackage {
    guard SplashPackage.variant(for: entry.url) != nil, id.hasPrefix("hub-"), entry.mlx == nil, entry.projector == nil else {
        throw Unavailable("Splash requires a prepared Qwen4 IQ4_XS package with no external llama.cpp projector.")
    }
    let package: SplashPackage
    do { package = try SplashPackage(validating: entry.url) }
    catch { throw Unavailable("Splash preparation is missing or no longer matches the approved model. Prepare its package again or select llama.cpp.") }
    try checkSplashSupport(budget: budget, fullSeal: false)
    return package
}

private func checkSplashSupport(budget: Double? = nil, fullSeal: Bool) throws {
    try verifySplashRuntime(fullSeal: fullSeal)
    let capacity: Double
    if let budget { capacity = budget }
    else {
        let limits = try hardwareLimits()
        capacity = ModelFootprint.budgetGiB(physical: limits.physical, metal: limits.metal)
    }
    guard capacity * 1024 >= Double(SplashContextPreference.qualifiedBudgetMiB) else {
        throw Unavailable("Splash is qualified for a model memory budget of at least \(SplashContextPreference.qualifiedBudgetMiB / 1024) GiB. Select llama.cpp for a smaller profile.")
    }
}

private struct DraftOnly: Error {}

// The picker and the actual launch validate the same installed files, tokenizer
// and cache geometry. A preview is never authority to skip these checks at start.
private struct SpeculativeDraft {
    let entry: InstalledEntry
    let strategy: SpeculationStrategy
    let kvBytesPerToken: Double
    let supportsCodeDraft: Bool

    init(_ id: String, target: InstalledEntry, metadata: GGUFMetadata?) throws {
        guard id == "qwen" || id.hasPrefix("hub-") else { throw Unavailable("Unsupported draft model.") }
        let entry = try installed(id, asDraft: true)
        guard entry.url != target.url,
              let draft = GGUFMetadata(entry.url, device: entry.sourceDevice, allowLinkedDirectories: id == "qwen", tokenizer: true),
              let strategy = draft.draftSpecType else {
            throw Unavailable("Cannot size a speculative draft model. Choose a different draft or turn it off.")
        }
        if strategy == .simple && draft.kvBytesPerToken == nil {
            throw Unavailable("Cannot size an ordinary speculative draft model. Choose a different draft or turn it off.")
        }
        guard let metadata,
              strategy == .simple ? metadata.compatibleTokenizer(with: draft) : metadata.compatibleSpecializedDraftTokenizer(with: draft) else {
            throw Unavailable("The target and draft must have matching tokenizers.")
        }
        self.entry = entry
        self.strategy = strategy
        kvBytesPerToken = draft.kvBytesPerToken ?? 0
        supportsCodeDraft = draft.supportsCodeDraft && draft.kvBytesPerToken != nil
    }

    func plan(for preference: SpeculativePreference, target: GGUFMetadata?) throws -> (strategy: SpeculationStrategy, replay: Double) {
        guard preference.requiresDFlash2 else { return (strategy, 0) }
        guard strategy == .dflash2 else {
            throw Unavailable("This preset needs DFlash2. Choose a compatible draft in Model settings or switch speculative decoding to Auto.")
        }
        if preference == .dflash2Code {
            guard supportsCodeDraft else {
                throw Unavailable("The code preset needs a DFlash2 draft with an eight-position or larger trained block and known cache geometry. Choose a compatible draft or switch to Auto.")
            }
            guard let target, target.kvBytesPerToken != nil, target.trainedContext != nil,
                  let replay = target.codeDraftExtraReplayBytesPerSlot else {
                throw Unavailable("Cannot size the code preset on this target. Select a GGUF with compatible recurrent-state metadata or switch speculative decoding to Auto.")
            }
            return (.dflash2Code, replay)
        }
        return (preference == .dflash2Prob ? .dflash2Prob : .dflash2, 0)
    }
}

private struct LaunchProfile {
    let entry: InstalledEntry
    let info: ModelContextInfo
    let cpu: Bool
    let draftID: String?, draftURL: URL?
    let totalTokens: Int, slots: Int, kvCache: KVCacheQuantization, reservationMiB: Int
    let yarn: (scale: String, origCtx: Int)?
    let speculation: SpeculationStrategy?
    private var package: SplashPackage?
    private let visionEnabled: Bool
    private(set) var options: SpeculationOptions?

    init(_ id: String, physical: Double, budget: Double, registeredGiB: Double = 0, inspectDrafts: [String]? = nil) throws {
        func size(_ context: ModelContextInfo, slots: Int, pref: ContextPreference) throws -> (ModelContextInfo, KVCacheQuantization, Int, Int) {
            var info = context
            let automatic = info.estimate(for: .auto, parallel: slots)
            info.defaultTokens = automatic.tokens
            let estimate = pref == .auto ? automatic : info.estimate(for: pref, parallel: slots)
            guard let reservation = Int(exactly: ceil(estimate.totalGiB * 1024)), reservation > 0 else {
                throw Unavailable("Invalid model memory estimate.")
            }
            return (info, estimate.cache, estimate.tokens * slots, reservation)
        }
        let entry = try installed(id)
        self.entry = entry
        let configurable = id == "qwen" || id.hasPrefix("hub-")
        switch SplashPreference.read(id: id, controlRoot: controlRoot) {
        case .llama: break
        case .splash: package = try splashPackage(entry, id: id, budget: budget)
        case .automatic:
            if SplashPackage.variant(for: entry.url) != nil {
                func identity() -> String? {
                    var files = [URL]()
                    do { try visitFamily(entry.url) { file, _, _ in files.append(file) } }
                    catch { return nil }
                    return MeasuredStrategy.artifact(files)
                }
                if !SplashPreference.measuredLlama(id: id, controlRoot: controlRoot, artifact: identity()) {
                    package = try? splashPackage(entry, id: id, budget: budget)
                }
            }
        }
        if let package {
            // Keep the requested window and fixed slot count ahead of optional vision.
            let fixed = ParallelSlotsPreference.saved(id: id, controlRoot: controlRoot)
            let minimumLanes = fixed ?? ParallelSlotsPreference.splashDefault
            totalTokens = SplashContextPreference.read(id: id, controlRoot: controlRoot)
                ?? SplashContextPreference.automatic(budgetGiB: budget, lanes: minimumLanes)
            let remaining = budget - registeredGiB
            let withVision = SplashContextPreference.reservationMiB(for: totalTokens, lanes: minimumLanes, vision: true)
            visionEnabled = package.hasVision && Double(withVision) <= remaining * 1024 && VisionPreference.enabled(id: id, controlRoot: controlRoot)
            slots = fixed ?? SplashContextPreference.automaticLanes(for: totalTokens, budgetGiB: remaining, vision: visionEnabled)
            reservationMiB = SplashContextPreference.reservationMiB(for: totalTokens, lanes: slots, vision: visionEnabled)
            info = ModelContextInfo(trainedContext: totalTokens, defaultTokens: totalTokens, kvBytesPerToken: 0,
                                    baseGiB: Double(reservationMiB) / 1024, budgetGiB: budget,
                                    draftKVBytesPerToken: 0, allowsOverrides: false, supportsQuantizedKV: false)
            cpu = false; kvCache = .f16; draftID = nil; draftURL = nil; yarn = nil; speculation = nil
            return
        }
        visionEnabled = entry.projector != nil && VisionPreference.enabled(id: id, controlRoot: controlRoot)
        if let mlx = entry.mlx {
            draftID = nil
            draftURL = nil
            cpu = false
            slots = 1
            yarn = nil
            speculation = nil
            let base: Double
            if mlx.isSparseMoE, let kvPerToken = mlx.kvBytesPerToken {
                base = ModelFootprint.sparseMoEBaseGiB(weightBytes: entry.bytes, baseKVGiB: kvPerToken * Double(baseContext) / gib)
            } else {
                base = ModelFootprint.baseGiB(id: id, weightBytes: entry.bytes)
            }
            let trained = mlx.trainedContext ?? baseContext
            // The base reservation covers an 8K cache. Without geometry there
            // is no price for additional tokens, even when the native limit is known.
            let defaultTok = min(trained, baseContext)
            let kv = mlx.kvBytesPerToken ?? 0
            let context = ModelContextInfo(trainedContext: trained, defaultTokens: defaultTok, kvBytesPerToken: kv,
                                           baseGiB: base, budgetGiB: budget, draftKVBytesPerToken: 0, allowsOverrides: kv > 0,
                                           supportsQuantizedKV: kv > 0 && mlx.supportsQuantizedKV)
            let pref = context.allowsOverrides ? ContextPreference.read(id: id, controlRoot: controlRoot) : .auto
            (info, kvCache, totalTokens, reservationMiB) = try size(context, slots: slots, pref: pref)
            return
        }
        let preference = SpeculativePreference.read(id: id, controlRoot: controlRoot)
        let internalMTP = preference == .mtpK1 || preference == .mtpK2
        // A saved pairing remains available when returning to Auto. Modes that
        // do not load it must neither validate the file nor reserve its memory.
        draftID = preference.usesPair ? DraftModelPreference.read(id: id, controlRoot: controlRoot) : nil
        let inspectTokenizer = draftID != nil || (configurable && inspectDrafts?.isEmpty == false)
        let meta = GGUFMetadata(entry.url, device: entry.sourceDevice, allowLinkedDirectories: id == "qwen" || id == CoderModel.id,
                                tokenizer: inspectTokenizer)
        if let type = meta?.draftSpecType, type != .simple { throw DraftOnly() }
        if preference.requiresDFlash2 && draftID == nil {
            throw Unavailable("This preset needs a paired DFlash2 draft. Choose one in Model settings or switch speculative decoding to Auto.")
        }
        let activeProjector = visionEnabled ? entry.projector : nil
        var auxiliary = activeProjector.map { ModelFootprint.baseGiB(weightBytes: Double($0.bytes)) } ?? 0
        var draftKV = 0.0
        var extraReplayBytesPerSlot = 0.0
        var draftStrategy: SpeculationStrategy?
        var selectedDraft: SpeculativeDraft?
        if let draftID {
            guard configurable else { throw Unavailable("Unsupported draft model.") }
            let draft = try SpeculativeDraft(draftID, target: entry, metadata: meta)
            let plan = try draft.plan(for: preference, target: meta)
            selectedDraft = draft
            draftURL = draft.entry.url
            draftKV = draft.kvBytesPerToken
            draftStrategy = plan.strategy
            extraReplayBytesPerSlot = plan.replay
            auxiliary += ModelFootprint.baseGiB(weightBytes: draft.entry.bytes)
        } else { draftURL = nil }
        let compact = id.hasPrefix("hub-") && ModelFootprint.compactCandidate(bytes: entry.bytes, physicalGiB: physical)
        let base: Double
        if id == CoderModel.id {
            base = CoderModel.requiredGiB
        } else if configurable, !compact, meta?.isSparseMoE == true, let perToken = meta?.kvBytesPerToken {
            base = ModelFootprint.sparseMoEBaseGiB(weightBytes: entry.bytes, baseKVGiB: perToken * Double(baseContext) / gib)
        } else {
            base = ModelFootprint.baseGiB(id: id, weightBytes: entry.bytes)
        }
        let pinned = pinnedContext(for: id, meta: meta, base: base, budget: budget)
        let context: ModelContextInfo
        if id == CoderModel.id, let trained = meta?.trainedContext {
            // Adjustable up to the trained window, priced by the engine-measured cost per token.
            context = ModelContextInfo(trainedContext: trained, defaultTokens: CoderModel.contextTokens,
                                       kvBytesPerToken: CoderModel.contextBytesPerToken, baseGiB: CoderModel.baseGiB + auxiliary,
                                       budgetGiB: budget, draftKVBytesPerToken: 0, allowsOverrides: true, supportsQuantizedKV: false)
            cpu = false
        } else {
            let (info, onCPU) = contextInfo(metadata: meta, configurable: configurable, compactCandidate: compact, weightBytes: entry.bytes,
                                            targetBase: base, auxiliaryGiB: auxiliary, draftKV: draftKV, budget: budget,
                                            defaultTokens: pinned.tokens, fixedKV: pinned.kv,
                                            extraReplayBytesPerSlot: extraReplayBytesPerSlot)
            context = info
            cpu = onCPU
        }
        let pref = context.allowsOverrides ? ContextPreference.read(id: id, controlRoot: controlRoot) : .auto
        if !context.allowsOverrides { slots = 1 }
        else if let saved = ParallelSlotsPreference.saved(id: id, controlRoot: controlRoot) { slots = saved }
        else if id.hasPrefix("hub-"), draftID == nil { slots = context.automaticSlots(for: pref) }
        else { slots = 1 }
        (info, kvCache, totalTokens, reservationMiB) = try size(context, slots: slots, pref: pref)
        yarn = info.yarnExtension(for: totalTokens / slots)
        let useMetalSpec = !cpu && id != CoderModel.id
        let hasMTP = useMetalSpec && meta?.hasMTP == true
        if internalMTP && !hasMTP {
            throw Unavailable("MTP needs a model with prediction heads on Metal. Choose Auto in Model settings.")
        }
        if preference == .off { speculation = .off }
        else if let draftStrategy { speculation = draftStrategy }
        else if useMetalSpec, preference == .auto,
                let measured = MeasuredStrategy.preferred(id: id, path: entry.url.path, context: totalTokens / slots,
                                                          slots: slots, kv: kvCache, projector: activeProjector?.url.path,
                                                          controlRoot: controlRoot, hasMTP: hasMTP,
                                                          publisher: meta?.publisherSamplingDefaults ?? "default") {
            speculation = measured
        }
        else if hasMTP && preference != .ngramOnly { speculation = preference == .mtpK1 ? .mtp1 : .mtp2 }
        else { speculation = useMetalSpec ? .ngram : nil }

        if let inspectDrafts {
            var modes: [SpeculativePreference] = [.auto, .off]
            if useMetalSpec { modes.append(.ngramOnly) }
            if hasMTP { modes += [.mtpK1, .mtpK2] }
            var choices = SpeculationOptions(path: entry.url.path, targetModes: modes)
            if configurable, let meta, meta.draftSpecType == .simple {
                for candidate in Set(inspectDrafts) where candidate != id {
                    // Reuse the already validated pairing. Never inspect a candidate
                    // more than once, even when it offers multiple presets.
                    let pair = candidate == draftID ? selectedDraft : (try? SpeculativeDraft(candidate, target: entry, metadata: meta))
                    guard let draft = pair, let bytes = Int64(exactly: draft.entry.bytes) else { continue }
                    let presets = draft.strategy == .dflash2 ? SpeculativePreference.allCases.filter {
                        $0.requiresDFlash2 && (try? draft.plan(for: $0, target: meta)) != nil
                    } : []
                    choices.drafts[candidate] = .init(path: draft.entry.url.path, bytes: bytes, specialized: draft.strategy != .simple, presets: presets)
                }
            }
            if useMetalSpec || !choices.drafts.isEmpty { options = choices }
        }
    }

    // All paths have been validated to contain no control characters; never emit shell syntax.
    var manifest: String {
        let yarnField = yarn.map { "\($0.scale):\($0.origCtx)" } ?? "none"
        let mode = package != nil ? "splash" : entry.mlx != nil ? "mlx" : (cpu ? "cpu" : "metal")
        let specField = speculation.map { " \($0.rawValue)" } ?? ""
        let cache = package != nil ? "bf16" : kvCache.rawValue
        let projector = package.flatMap { $0.hasVision ? $0.root.appendingPathComponent(SplashPackage.visionCompanion.destination) : nil }
            ?? entry.projector?.url
        let projectorField = projector.map { visionEnabled ? $0.path : "off" } ?? "-"
        return "\(reservationMiB) \(mode) \(totalTokens) \(slots) \(cache) \(draftID ?? "none") \(yarnField)\(specField)\n\(entry.url.path)\n\(draftURL?.path ?? "-")\n\(projectorField)" + (package.map { "\n\($0.root.path)" } ?? "")
    }
}

// Reads a bounded GGUF header and metadata prefix; never tensor data. Metadata
// larger than the prefix fails to parse and keeps the base context.
private struct GGUFMetadata {
    private static let recurrentLayers = ".attention.recurrent_layers"
    private static let wanted = [".block_count", ".context_length", ".embedding_length", ".attention.head_count",
                                 ".attention.head_count_kv", ".attention.key_length", ".attention.value_length", ".full_attention_interval",
                                 ".expert_count", ".expert_used_count", ".nextn_predict_layers", recurrentLayers,
                                 ".block_size", ".conv_kernel_size", ".conv_group_size", ".selector_rank", ".selector_top_k",
                                 ".ssm.inner_size", ".ssm.group_count", ".ssm.state_size", ".ssm.time_step_rank",
                                 ".hyper_connection.count", ".ple.layers"]
    private var architecture = "", numbers: [String: [Int]] = [:]
    private var recurrentMasks: [String: Data] = [:]
    private enum SamplingKey: String {
        case temp = "general.sampling.temp"
        case topP = "general.sampling.top_p"
        case minP = "general.sampling.min_p"
        case repeatPenalty = "general.sampling.penalty_repeat"
    }
    private var sampling: [SamplingKey: Double] = [:]

    var publisherSamplingDefaults: String {
        guard let temp = sampling[.temp], let topP = sampling[.topP] else { return "default" }
        return samplingLine(temp: temp, topP: topP, minP: sampling[.minP], repeatPenalty: sampling[.repeatPenalty])
    }

    private var tokenizerFields = [String: SHA256.Digest]()
    private(set) var kvBytesPerToken: Double?

    var draftSpecType: SpeculationStrategy? {
        switch architecture {
        case "clip", "llava": return nil
        case "dflash":
            return ((one(".conv_kernel_size") ?? 0) > 0 || (one(".selector_rank") ?? 0) > 0)
                ? .dflash2 : .dflash
        case "dflash2": return .dflash2
        case "eagle3": return .eagle3
        case "dspark": return .dspark
        default: return .simple
        }
    }
    func compatibleTokenizer(with other: Self) -> Bool {
        tokenizerFields["tokenizer.ggml.model"] != nil && tokenizerFields["tokenizer.ggml.tokens"] != nil && tokenizerFields == other.tokenizerFields
    }
    func compatibleSpecializedDraftTokenizer(with draft: Self) -> Bool {
        guard let draftTokens = draft.tokenizerFields["tokenizer.ggml.tokens"] else { return true }
        return tokenizerFields["tokenizer.ggml.tokens"] == draftTokens
    }
    init?(_ url: URL, device: dev_t?, allowLinkedDirectories: Bool, tokenizer: Bool = false) {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY | (allowLinkedDirectories ? O_NOFOLLOW : O_NOFOLLOW_ANY))
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        if let device, !ModelFolderGrant.matches(fd, device: device) { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        // Headers vary from a few KiB to MiB of tokenizer metadata. Never read
        // a fixed 64 MiB of tensor data on every settings or admission refresh.
        let limit = Int(min(info.st_size, 64 << 20))
        var data = Data(), offset = 0
        func take(_ n: Int) -> Int? {
            guard n >= 0, n <= limit - offset else { return nil }
            let end = offset + n
            if end > data.count {
                let size = min(limit - data.count, max(64 << 10, end - data.count))
                guard let more = try? file.read(upToCount: size), more.count == size else { return nil }
                data.append(more)
            }
            defer { offset = end }
            return offset
        }
        func le<T: FixedWidthInteger>(_ type: T.Type) -> Int? {
            guard let at = take(MemoryLayout<T>.size) else { return nil }
            return data.withUnsafeBytes { Int(exactly: T(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: T.self))) }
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
                if out == nil && inner != 8 {
                    let width: Int
                    switch inner {
                    case 0, 1, 7: width = 1
                    case 2, 3: width = 2
                    case 4, 5, 6: width = 4
                    case 10, 11, 12: width = 8
                    default: return false
                    }
                    return take(count * width) != nil
                }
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
            let start = offset
            guard read(type, into: &kept) else { return nil }
            if let key = SamplingKey(rawValue: key) {
                // A malformed or duplicate field invalidates sampling, not the
                // independent tokenizer and memory metadata in this file.
                if sampling[key] != nil { sampling[key] = .nan }
                else if type == 6 {
                    let bits = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: start, as: UInt32.self) }
                    sampling[key] = Double(Float(bitPattern: UInt32(littleEndian: bits)))
                } else if type == 12 {
                    let bits = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: start, as: UInt64.self) }
                    sampling[key] = Double(bitPattern: UInt64(littleEndian: bits))
                } else { sampling[key] = .nan }
            }
            if tokenizer, ["tokenizer.ggml.model", "tokenizer.ggml.pre", "tokenizer.ggml.tokens", "tokenizer.ggml.bos_token_id",
                           "tokenizer.ggml.eos_token_id", "tokenizer.ggml.add_bos_token", "tokenizer.ggml.add_eos_token"].contains(key) {
                tokenizerFields[key] = SHA256.hash(data: data[start..<offset])
            }
            if let kept { numbers[key] = kept }
        }
        guard !architecture.isEmpty else { return nil }
        kvBytesPerToken = calculateKVBytesPerToken()
    }

    private func list(_ suffix: String) -> [Int]? { numbers[architecture + suffix] }
    private func one(_ suffix: String) -> Int? { list(suffix).flatMap { $0.count == 1 ? $0[0] : nil } }

    var supportsCodeDraft: Bool {
        draftSpecType == .dflash2 && (one(".block_size") ?? 0) >= 8 &&
            [".conv_kernel_size", ".conv_group_size", ".selector_rank", ".selector_top_k"].allSatisfy { (one($0) ?? 0) > 0 }
    }

    // b12977 llama-memory-recurrent.cpp: replay keeps ONE full state per sequence.
    // Each extra pending token extends the F32 conv history, K, V, gate/beta and optional PLE rows.
    // KV capacity and the hybrid verifier's 49 output rows per slot are unchanged (ngram-simple).
    var codeDraftExtraReplayBytesPerSlot: Double? {
        guard architecture == "qwen4exp", let blocks = one(".block_count"), blocks > 0,
              let inner = one(".ssm.inner_size"), inner > 0, let groups = one(".ssm.group_count"), groups > 0,
              let state = one(".ssm.state_size"), state > 0, let rank = one(".ssm.time_step_rank"), rank > 0,
              let hc = one(".hyper_connection.count"), hc > 1, let width = one(".embedding_length"), width > 0 else { return nil }
        let mtp = one(".nextn_predict_layers") ?? 0
        guard mtp >= 0, mtp < blocks else { return nil }
        let layers = blocks - mtp
        let recurrent: Int
        if let mask = recurrentMasks[architecture + Self.recurrentLayers] {
            guard mask.count == blocks, mask.allSatisfy({ $0 <= 1 }) else { return nil }
            recurrent = mask.prefix(layers).reduce(0) { $0 + Int($1) }
        } else {
            let interval = one(".full_attention_interval") ?? 4
            guard interval > 0 else { return nil }
            recurrent = layers - layers / interval
        }
        let ple = list(".ple.layers") ?? []
        guard ple.count <= 1, ple.allSatisfy({ (0..<layers).contains($0) }) else { return nil }
        let k = Double(groups) * Double(state), v = Double(inner)
        let conv = v + 2 * k
        // Round each growing tensor's delta up to a backend alignment (Metal: 32, CPU: 64).
        // This bounds the change in padded sizes even with odd widths and multiple slots.
        func extraBytes(_ row: Double) -> Double { ceil(Double(7 - 3) * 4 * row / 64) * 64 }
        return Double(recurrent) * (extraBytes(conv) + extraBytes(k) + extraBytes(v) + extraBytes(2 * Double(rank)))
            + Double(ple.count) * extraBytes(Double(hc) * Double(width))
    }

    var isLlama: Bool { architecture == "llama" }
    var trainedContext: Int? { one(".context_length").flatMap { $0 > 0 ? $0 : nil } }
    var hasMTP: Bool {
        guard let layers = one(".nextn_predict_layers"), let blocks = one(".block_count") else { return false }
        return layers > 0 && layers < blocks && kvBytesPerToken != nil && trainedContext != nil
    }
    var isSparseMoE: Bool {
        guard let total = one(".expert_count"), let used = one(".expert_used_count"),
              total >= 4, used > 0, used <= total / 2 else { return false }
        return true
    }

    // Head counts can be scalar or per-layer. Prefer declared K/V widths;
    // infer a missing width only when every attention layer agrees.
    private var attentionWidths: (key: Int, value: Int)? {
        guard let heads = list(".attention.head_count"), let blocks = one(".block_count"),
              heads.count == 1 || heads.count == blocks, let first = heads.first(where: { $0 > 0 }) else { return nil }
        var key = one(".attention.key_length"), value = one(".attention.value_length")
        if key == nil || value == nil {
            guard heads.allSatisfy({ $0 == 0 || $0 == first }), let width = one(".embedding_length"),
                  width > 0, width % first == 0 else { return nil }
            key = key ?? width / first
            value = value ?? width / first
        }
        guard let key, let value, key > 0, value > 0 else { return nil }
        return (key, value)
    }

    // F16 K and V per token. An explicit mask identifies full-attention layers
    // directly; older files encode their distribution with head counts or an interval.
    private func calculateKVBytesPerToken() -> Double? {
        guard let blocks = one(".block_count"), blocks > 0, let widths = attentionWidths,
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
        guard kvHeads > 0 else { return nil }
        return kvHeads * (Double(widths.key) + Double(widths.value)) * 2
    }

    var supportsQ8KV: Bool {
        guard let widths = attentionWidths else { return false }
        return widths.key % 32 == 0 && widths.value % 32 == 0
    }
}

@main
struct AdmissionMain {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        #if ADMISSION_TEST
        if args.count == 2, args[0] == "--context" {
            let meta = GGUFMetadata(URL(fileURLWithPath: args[1]), device: nil, allowLinkedDirectories: false)
            let (info, _) = contextInfo(metadata: meta, configurable: true, compactCandidate: false, weightBytes: 0,
                                        targetBase: 0, auxiliaryGiB: 0, draftKV: 0, budget: 96)
            let estimate = info.estimate(for: .auto)
            print(estimate.tokens, estimate.kvDeltaGiB)
            return
        }
        // Reader diagnostic for one "<MiB>:<PID>" claim: PID, footprint and wired bytes of each process.
        if args.count == 2, args[0] == "--job-memory" {
            let fields = args[1].split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 2, let pid = pid_t(fields[1]) else { exit(2) }
            for process in jobProcesses(pid, launchedWith: "ROSTER_RESERVATION_MIB=" + fields[0]) {
                print(process.pid, process.footprint, process.wired)
            }
            return
        }
        // Pure policy harness, in GiB: physical, Metal, live, candidate, then each registered job
        // as "reservation" or "reservation:wired". A trailing "pressure" withholds the wired credit.
        var words = args[...]
        let abnormal = words.last == "pressure"
        if abnormal { words.removeLast() }
        let rotation = words.last == "rotation"
        if rotation { words.removeLast() }
        let normalSplash = words.last == "normal-splash"
        if normalSplash { words.removeLast() }
        let fixture = words.prefix(4).compactMap(Double.init)
        let claims = words.dropFirst(4).compactMap { word -> Claim? in
            let parts = word.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
            guard (1...2).contains(parts.count), let reservation = parts[0], let wired = parts.count == 2 ? parts[1] : 0 else { return nil }
            return Claim(reservation: reservation, wired: wired)
        }
        if fixture.count + claims.count == words.count {
            guard fixture.count == 4, !claims.isEmpty,
                  (fixture + claims.flatMap { [$0.reservation, $0.wired] }).allSatisfy({ $0.isFinite && $0 >= 0 }) else { exit(2) }
            print(plan(physical: fixture[0], metal: fixture[1], live: fixture[2], candidate: fixture[3], claims: claims,
                       creditWired: !abnormal, normalSplash: normalSplash, rotation: rotation))
            return
        }
        #endif
        guard setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else { exit(1) }
        if args.count == 2, args[0] == "--sampling-defaults" {
            print(publisherSamplingDefaults(id: args[1]))
            return
        }
        func reservationGiB(_ text: String) throws -> Double {
            guard let mib = Int(text), mib > 0 else { throw Unavailable("Cannot verify a registered memory reservation.") }
            return Double(mib) / 1024
        }
        if args == ["--verify-splash-runtime"] || args == ["--splash-install-supported"] || (args.count == 2 && args[0] == "--splash-available") {
            do {
                if args == ["--splash-install-supported"] { try checkSplashSupport(fullSeal: true) }
                else if args.count == 1 { try verifySplashRuntime(fullSeal: true) }
                else { _ = try splashPackage(try installed(args[1]), id: args[1]) }
                print("ok")
            } catch let error as Unavailable { print("blocked " + error.reason); exit(1) }
            catch { print("blocked Cannot verify installed model record and weights."); exit(1) }
            return
        }
        if (args.count == 2 && ["--profile", "--context-info", "--recommendation-info", "--check-files"].contains(args[0])) ||
            (args.count == 3 && args[0] == "--speculation-options") || (args.count >= 2 && args[0] == "--preflight") {
            do {
                let limits = try hardwareLimits(), budget = ModelFootprint.budgetGiB(physical: limits.physical, metal: limits.metal)
                let candidates = args[0] == "--speculation-options" ? args[2].split(separator: " ").map(String.init) : nil
                let peers = candidates != nil ? 0 : try args.dropFirst(2).reduce(0.0) { try $0 + reservationGiB($1) }
                let profile = try LaunchProfile(args[1], physical: limits.physical, budget: budget, registeredGiB: peers, inspectDrafts: candidates)
                if candidates != nil {
                    print(String(decoding: try JSONEncoder().encode(profile.options), as: UTF8.self))
                } else if args[0] == "--context-info" || args[0] == "--recommendation-info" {
                    let info = profile.info
                    let mode = info.allowsOverrides ? (info.supportsQuantizedKV ? "adjustable" : "adjustable-f16") : "fixed"
                    let replay = info.extraReplayBytesPerSlot == 0 ? "" : " \(info.extraReplayBytesPerSlot)"
                    print(info.trainedContext, info.defaultTokens, info.kvBytesPerToken, info.baseGiB, info.budgetGiB,
                          info.draftKVBytesPerToken, mode + replay)
                    if args[0] == "--recommendation-info" {
                        print(profile.manifest)
                        // MLX Qwen4 selects MTP from the loaded checkpoint and worker environment.
                        if let mlx = profile.entry.mlx { print(["qwen4_moe", "qwen4_moe_text"].contains(mlx.modelType) ? "runtime" : "off") }
                        else { print(profile.speculation == .mtp1 || profile.speculation == .mtp2 ? "on" : "off") }
                    }
                } else {
                    if args[0] == "--preflight" {
                        let total = Double(profile.reservationMiB) / 1024 + peers
                        guard total <= budget else {
                            throw Unavailable("The proposed profile and other registered models exceed the model memory budget. Reduce the settings or stop another model first.")
                        }
                    }
                    print(args[0] == "--check-files" ? "ok" : profile.manifest)
                }
            } catch is DraftOnly {
                let prefix = args[0] == "--profile" ? "draft-only " : "blocked "
                print(prefix + "This file is a draft helper, not a chat model. Pair it in the target model’s inference settings.")
                exit(1)
            } catch let problem as Unavailable { print("blocked " + problem.reason); exit(1) }
            catch { print("blocked Cannot verify installed model record and weights."); exit(1) }
            return
        }
        guard args.count >= 4, args[0] == "--admit", ["cpu", "metal", "mlx", "splash", "splash-rotation"].contains(args[2]) else { exit(2) }
        do {
            let candidate = args[1], cpu = args[2] == "cpu", splash = args[2] == "splash"
            let candidateGiB = try reservationGiB(args[3])
            // Each other job arrives as "<MiB>", or "<MiB>:<PID>" when launchd reported its process.
            // Under memory pressure the kernel is reclaiming and may unwire idle GPU memory right
            // after this read: credit wired memory at normal pressure only, else charge in full.
            let pressure = normalMemoryPressure()
            var claims: [Claim] = [], counted = Set<pid_t>()
            for text in args.dropFirst(4) {
                let fields = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                var claim = Claim(reservation: try reservationGiB(String(fields[0])))
                if pressure, fields.count == 2, let pid = pid_t(fields[1]) {
                    let wired = jobProcesses(pid, launchedWith: "ROSTER_RESERVATION_MIB=" + fields[0])
                        .reduce(0.0) { counted.insert($1.pid).inserted ? $0 + Double($1.wired) : $0 }
                    // More than the machine has is not evidence.
                    if wired <= Double(ProcessInfo.processInfo.physicalMemory) { claim.wired = wired / gib }
                }
                claims.append(claim)
            }
            // Live memory is read last: what a job wires in between counts as taken, never twice as held.
            let machine = try snapshot()
            let normal = claims.isEmpty && (cpu || splash || candidate == CoderModel.id) && pressure
            print(plan(physical: machine.physical, metal: machine.metal, live: machine.live, candidate: candidateGiB, claims: claims,
                       creditWired: pressure, allowsTrial: normal && candidate == CoderModel.id, compactHeadroom: normal && cpu,
                       normalSplash: normal && splash, rotation: args[2] == "splash-rotation"))
        } catch let problem as Unavailable { print("blocked " + problem.reason) }
        catch { print("blocked Cannot inspect the machine memory budget.") }
    }
}
