import Darwin
import Foundation

enum ModelRuntimeProfileError: LocalizedError {
    case invalidIdentifier
    case invalidSplashContext
    case unsafeLocation

    var errorDescription: String? {
        switch self {
        case .invalidIdentifier: return "Invalid model identifier."
        case .invalidSplashContext: return "Unsupported Splash context window."
        case .unsafeLocation: return "Cannot write setting to an unsafe or symlinked location."
        }
    }
}

private enum SafeProfileFile {
    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func readLine(subdirectory: String, id: String, controlRoot: URL) -> String? {
        guard validID(id) else { return nil }
        let file = controlRoot.appendingPathComponent(subdirectory, isDirectory: true).appendingPathComponent(id, isDirectory: false)
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 0, info.st_size <= 128,
              let data = try? handle.read(upToCount: 128) else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func writeLine(_ content: String?, subdirectory: String, id: String, controlRoot: URL) throws {
        guard validID(id) else { throw ModelRuntimeProfileError.invalidIdentifier }
        let dir = controlRoot.appendingPathComponent(subdirectory, isDirectory: true)
        let file = dir.appendingPathComponent(id, isDirectory: false)
        let fm = FileManager.default
        if isSymlink(controlRoot) || isSymlink(dir) || isSymlink(file) {
            throw ModelRuntimeProfileError.unsafeLocation
        }
        guard let content else {
            do { try fm.removeItem(at: file) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
            return
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if isSymlink(dir) || isSymlink(file) { throw ModelRuntimeProfileError.unsafeLocation }
        try Data((content + "\n").utf8).write(to: file, options: .atomic)
    }

    private static func isSymlink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }
}

enum SplashPreference: String {
    case automatic, llama, splash

    static func read(id: String, controlRoot: URL) -> Self {
        guard let value = SafeProfileFile.readLine(subdirectory: "backend", id: id, controlRoot: controlRoot) else { return .automatic }
        return Self(rawValue: value) ?? .llama
    }

    static func write(_ choice: Self, id: String, controlRoot: URL) throws {
        try SafeProfileFile.writeLine(choice == .automatic ? nil : choice.rawValue, subdirectory: "backend", id: id, controlRoot: controlRoot)
    }
}

enum SplashContextPreference {
    static let minimumTokens = 4096
    static let options = [minimumTokens, 8192, 16384, 32768, 65536, 131072, 262144, 524288]
    static let automaticCeiling = 65_536

    // The reservation is the engine's Metal memory cap plus what the job holds outside it, measured
    // for the prepared BF16 package on a 128 GiB M5 Max (governance/PROGRESS.md, "Splash context"
    // and "Splash lanes"). The engine allocates KV as prompts arrive and fills what the window
    // leaves with cached prefixes, so its footprint grows toward its cap and stops below it.

    /// Hardware qualification, not a memory need: Splash has only run on Macs with this budget.
    static let qualifiedBudgetMiB = 52 * 1024
    /// The engine's plan before any KV with every expert resident, for the largest reviewed build
    /// (AtomicChat AD-IQ4_XS): 23,016 MiB of weights, arenas and reserves plus 218 MiB of minimum
    /// dynamic memory. The UD-IQ4_XS builds need 21,513 MiB and keep the difference as cache room.
    /// Under this plus the window's KV the engine streams experts from disk and decodes about
    /// 40% slower.
    static let residentBaseMiB = 23_234
    /// Unrelated side prompts (titles, probes) of up to 32K tokens stay cached beside a full
    /// window: their KV plus a quarter for their cached states and whole KV extents.
    static let sidePrefixMiB = kvMiB(tokens: 32_768) * 5 / 4
    /// Cached states of the window's own request (up to 0.3 GiB observed) and extent rounding.
    static let runtimeMarginMiB = 512
    /// One more lane once it has served a request: its recurrent state (135 MiB in the engine's
    /// plan), wider decode buffers and its draft state. The engine's footprint with two lanes in
    /// use was 151, 303 and 201 MiB above one lane's at 4K, 128K and 512K; an unused lane costs
    /// nothing measurable.
    static let additionalLaneMiB = 320

    /// BF16 KV takes 675,840 bytes per 32-token page: 165 MiB per 8,192 tokens.
    static func kvMiB(tokens: Int) -> Int { (tokens * 165 + 8191) / 8192 }

    static func reservationMiB(for tokens: Int, lanes: Int) -> Int {
        let mib = residentBaseMiB + kvMiB(tokens: tokens) + sidePrefixMiB + runtimeMarginMiB + (lanes - 1) * additionalLaneMiB
            + SplashPackage.outsideEngineMiB
        return (mib + 1023) / 1024 * 1024
    }

    /// Automatic: the largest window up to 64K whose reservation fits the model
    /// budget, so coding agents fit by default. 4K is the smallest window offered.
    static func automatic(budgetGiB: Double, lanes: Int) -> Int {
        options.last { $0 <= automaticCeiling && Double(reservationMiB(for: $0, lanes: lanes)) <= budgetGiB * 1024 } ?? minimumTokens
    }

    /// An explicit window, or nil for Automatic.
    static func read(id: String, controlRoot: URL) -> Int? {
        guard let line = SafeProfileFile.readLine(subdirectory: "splash-ctx", id: id, controlRoot: controlRoot),
              let tokens = Int(line), options.contains(tokens) else { return nil }
        return tokens
    }

    static func write(_ tokens: Int?, id: String, controlRoot: URL) throws {
        guard tokens.map({ options.contains($0) }) ?? true else { throw ModelRuntimeProfileError.invalidSplashContext }
        try SafeProfileFile.writeLine(tokens.map(String.init), subdirectory: "splash-ctx", id: id, controlRoot: controlRoot)
    }
}

enum KVCacheQuantization: String, CaseIterable, Equatable, Hashable, Sendable {
    case f16
    case q8
    case q4

    var shortLabel: String {
        switch self {
        case .f16: return "F16"
        case .q8: return "Q8"
        case .q4: return "Q4"
        }
    }

    var label: String {
        switch self {
        case .f16: return "F16 (Full)"
        case .q8: return "Q8 (Compact)"
        case .q4: return "Q4 (Ultra-compact)"
        }
    }

    var memoryMultiplier: Double {
        switch self {
        case .f16: return 1.0
        case .q8: return 0.55
        case .q4: return 0.31
        }
    }
}

enum ContextPreference: Equatable, Sendable {
    case auto
    case fixed(tokens: Int, kv: KVCacheQuantization)

    static let minTokens = 4_096
    static let maxTokens = 1_048_576
    static let presets = [4, 8, 16, 24, 32, 48, 64, 96, 128, 192, 256, 384, 512, 768, 1024].map { $0 * 1024 }

    static func formatTokens(_ tokens: Int) -> String {
        if tokens >= 1_048_576 && tokens % 1_048_576 == 0 { return "\(tokens / 1_048_576)M" }
        if tokens >= 1024 && tokens % 1024 == 0 { return "\(tokens / 1024)K" }
        return "\(tokens)"
    }

    var shortLabel: String? {
        switch self {
        case .auto: return nil
        case let .fixed(tokens, kv):
            let base = Self.formatTokens(tokens)
            return kv == .f16 ? base : "\(base) \(kv.shortLabel)"
        }
    }

    static func read(id: String, controlRoot: URL) -> ContextPreference {
        guard let line = SafeProfileFile.readLine(subdirectory: "ctx", id: id, controlRoot: controlRoot) else { return .auto }
        let parts = line.split(whereSeparator: \.isWhitespace)
        guard (1...2).contains(parts.count),
              let tokens = Int(parts[0]), (minTokens...maxTokens).contains(tokens), tokens % 1024 == 0 else { return .auto }
        if parts.count == 2 {
            switch parts[1] {
            case "q8": return .fixed(tokens: tokens, kv: .q8)
            case "q4": return .fixed(tokens: tokens, kv: .q4)
            default: return .auto
            }
        }
        return .fixed(tokens: tokens, kv: .f16)
    }

    static func write(_ pref: ContextPreference, id: String, controlRoot: URL) throws {
        switch pref {
        case .auto:
            try SafeProfileFile.writeLine(nil, subdirectory: "ctx", id: id, controlRoot: controlRoot)
        case let .fixed(tokens, kv):
            guard (minTokens...maxTokens).contains(tokens), tokens % 1024 == 0 else {
                throw ModelRuntimeProfileError.invalidIdentifier
            }
            let text = kv == .f16 ? "\(tokens)" : "\(tokens) \(kv.rawValue)"
            try SafeProfileFile.writeLine(text, subdirectory: "ctx", id: id, controlRoot: controlRoot)
        }
    }
}

enum ReasoningBudget: Equatable, Hashable, Sendable {
    case runtimeDefault
    case off
    case tokens(Int)
    case unlimited

    static let tokenPresets: [Int] = [2048, 4096, 8192, 16384]

    static var allOptions: [ReasoningBudget] {
        [.runtimeDefault, .off] + tokenPresets.map(ReasoningBudget.tokens) + [.unlimited]
    }

    var label: String {
        switch self {
        case .runtimeDefault: return "Default"
        case .off: return "Off"
        case .tokens(let n): return "\(ContextPreference.formatTokens(n)) tokens"
        case .unlimited: return "Unlimited"
        }
    }

    static func read(id: String, controlRoot: URL) -> ReasoningBudget {
        guard let line = SafeProfileFile.readLine(subdirectory: "reasoning", id: id, controlRoot: controlRoot) else {
            return .runtimeDefault
        }
        if line == "off" { return .off }
        if line == "unlimited" { return .unlimited }
        if let n = Int(line), (512...65_536).contains(n) { return .tokens(n) }
        return .runtimeDefault
    }

    static func write(_ budget: ReasoningBudget, id: String, controlRoot: URL) throws {
        switch budget {
        case .runtimeDefault:
            try SafeProfileFile.writeLine(nil, subdirectory: "reasoning", id: id, controlRoot: controlRoot)
        case .off:
            try SafeProfileFile.writeLine("off", subdirectory: "reasoning", id: id, controlRoot: controlRoot)
        case .unlimited:
            try SafeProfileFile.writeLine("unlimited", subdirectory: "reasoning", id: id, controlRoot: controlRoot)
        case .tokens(let n):
            guard (512...65_536).contains(n) else { throw ModelRuntimeProfileError.invalidIdentifier }
            try SafeProfileFile.writeLine("\(n)", subdirectory: "reasoning", id: id, controlRoot: controlRoot)
        }
    }
}

/// Parsed once from admission's launch manifest. Sharing the parser keeps
/// the library recommendation and the settings preview on the same contract.
struct NextStartProfile {
    enum Backend: String {
        case cpu, metal, mlx, splash
        var title: String {
            switch self {
            case .cpu: "llama.cpp (CPU)"
            case .metal: "llama.cpp (Metal)"
            case .mlx: "MLX"
            case .splash: "Splash"
            }
        }
    }
    let backend: Backend
    let context: Int, slots: Int, kv: String, reservedMiB: Int
    let speculation: SpeculationStrategy?
    let draftPath: String?, projectorPath: String?, packagePath: String?

    init?(_ manifest: String, expectedPath: String?) {
        self.init(lines: manifest.split(separator: "\n")[...], expectedPath: expectedPath)
    }

    init?(lines: ArraySlice<Substring>, expectedPath: String?) {
        guard let header = lines.first else { return nil }
        let parts = header.split(separator: " "), files = lines.dropFirst()
        guard (7...8).contains(parts.count), let backend = Backend(rawValue: String(parts[1])),
              files.count == (backend == .splash ? 4 : 3),
              let target = files.first, expectedPath.map({ $0 == target }) ?? true,
              let mib = Int(parts[0]), mib > 0, let pool = Int(parts[2]), pool > 0,
              let slots = Int(parts[3]), ParallelSlotsPreference.options.contains(slots), pool.isMultiple(of: slots) else { return nil }
        switch backend {
        case .splash:
            guard SplashContextPreference.options.contains(pool), mib >= SplashContextPreference.reservationMiB(for: pool, lanes: slots),
                  parts[4] == "bf16", files.last == target + ".splash" else { return nil }
        case .cpu: guard slots == 1, parts[4] == "f16" else { return nil }
        case .metal, .mlx:
            guard backend != .mlx || slots == 1, KVCacheQuantization(rawValue: String(parts[4])) != nil else { return nil }
        }
        let strategy = parts.count == 8 ? SpeculationStrategy(rawValue: String(parts[7])) : nil
        guard parts.count == 7 || strategy != nil else { return nil }
        self.backend = backend; reservedMiB = mib; self.slots = slots
        // llama.cpp divides its pool among the slots; every Splash lane may hold the whole window.
        context = backend == .splash ? pool : pool / slots; kv = parts[4].uppercased(); speculation = strategy
        let draft = files[files.startIndex + 1], projector = files[files.startIndex + 2]
        draftPath = draft == "-" ? nil : String(draft)
        projectorPath = projector == "-" ? nil : String(projector)
        packagePath = backend == .splash ? files.last.map(String.init) : nil
    }
}

struct ModelContextInfo: Equatable, Sendable {
    let trainedContext: Int
    var defaultTokens: Int
    let kvBytesPerToken: Double
    let baseGiB: Double
    let budgetGiB: Double
    let draftKVBytesPerToken: Double
    let allowsOverrides: Bool
    let supportsQuantizedKV: Bool
    var extraReplayBytesPerSlot = 0.0

    static func parse(_ line: String) -> ModelContextInfo? {
        let parts = line.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isWhitespace)
        guard (7...8).contains(parts.count),
              let trained = Int(parts[0]), trained > 0,
              let defaultTokens = Int(parts[1]), defaultTokens > 0,
              let kvPerToken = Double(parts[2]), kvPerToken.isFinite, kvPerToken >= 0,
              let base = Double(parts[3]), base.isFinite, base >= 0,
              let budget = Double(parts[4]), budget.isFinite, budget >= 0,
              let draftKV = Double(parts[5]), draftKV.isFinite, draftKV >= 0,
              parts[6] == "fixed" || (["adjustable", "adjustable-f16"].contains(parts[6]) && kvPerToken > 0) else { return nil }
        let replay = parts.count == 8 ? Double(parts[7]) : 0
        guard let replay, replay.isFinite, replay >= 0 else { return nil }
        return ModelContextInfo(trainedContext: trained, defaultTokens: defaultTokens, kvBytesPerToken: kvPerToken,
                                baseGiB: base, budgetGiB: budget, draftKVBytesPerToken: draftKV,
                                allowsOverrides: parts[6] != "fixed", supportsQuantizedKV: parts[6] == "adjustable",
                                extraReplayBytesPerSlot: replay)
    }

    static let maxYarnFactor = 4

    var maxSelectableTokens: Int {
        guard allowsOverrides else { return defaultTokens }
        let cap = ContextPreference.maxTokens
        let extended = trainedContext >= cap / Self.maxYarnFactor ? cap : trainedContext * Self.maxYarnFactor
        return min(cap, max(trainedContext, extended))
    }

    func isExtended(_ tokens: Int) -> Bool {
        allowsOverrides && tokens > trainedContext
    }

    func yarnExtension(for tokens: Int) -> (scale: String, origCtx: Int)? {
        guard isExtended(tokens), trainedContext > 0 else { return nil }
        if tokens % trainedContext == 0 {
            return ("\(tokens / trainedContext)", trainedContext)
        }
        let hundredths = Int(ceil(Double(tokens) * 100.0 / Double(trainedContext)))
        let whole = hundredths / 100
        let frac = hundredths % 100
        let scale: String
        if frac == 0 { scale = "\(whole)" }
        else if frac % 10 == 0 { scale = "\(whole).\(frac / 10)" }
        else { scale = String(format: "%d.%02d", whole, frac) }
        return (scale, trainedContext)
    }

    func effectiveCache(for pref: ContextPreference) -> KVCacheQuantization {
        guard supportsQuantizedKV else { return .f16 }
        switch pref {
        case .auto: return .q8
        case let .fixed(_, kv): return kv
        }
    }

    typealias Estimate = (tokens: Int, totalGiB: Double, kvDeltaGiB: Double, fitsBudget: Bool)

    func estimate(for pref: ContextPreference, parallel: Int = 1) -> Estimate {
        let slots = Double(allowsOverrides ? max(1, parallel) : 1)
        let perToken = kvBytesPerToken * effectiveCache(for: pref).memoryMultiplier
        let coveredKV = kvBytesPerToken * 8192
        let baseWithReplay = baseGiB + extraReplayBytesPerSlot * slots / ModelFootprint.gib
        func price(_ tokens: Int) -> Estimate {
            let pool = Double(tokens) * slots
            let delta = (max(0, perToken * pool - coveredKV) + draftKVBytesPerToken * pool) / ModelFootprint.gib
            let total = baseWithReplay + delta
            // Preflight and live admission receive whole MiB, rounded up.
            return (tokens, total, delta, ceil(total * 1024) <= budgetGiB * 1024)
        }

        guard allowsOverrides else { return price(defaultTokens) }
        if case let .fixed(tokens, _) = pref { return price(min(tokens, maxSelectableTokens)) }

        // Preserve a native (possibly non-aligned) ceiling if affordable. Below
        // it, search in 1K steps without ever trying an extended context or Q4.
        let ceiling = min(trainedContext, 65_536)
        let full = price(ceiling)
        if full.fitsBudget || ceiling <= ContextPreference.minTokens { return full }
        var low = ContextPreference.minTokens / 1024, high = (ceiling - 1) / 1024
        while low < high {
            let mid = (low + high + 1) / 2
            if price(mid * 1024).fitsBudget { low = mid } else { high = mid - 1 }
        }
        // If even the minimum cannot fit, return its actual cost; don't discount
        // weights, replay, or the draft to manufacture a positive admission.
        return price(low * 1024)
    }
}

enum ParallelSlotsPreference: Equatable, Sendable {
    static let options: [Int] = [1, 2, 4]
    /// Splash serves two lanes unless another count was saved: a side request (a title, a
    /// subagent) then runs beside a session's reply instead of waiting for it to end
    /// (governance/PROGRESS.md, "Splash lanes").
    static let splashDefault = 2

    static func fallback(splash: Bool) -> Int { splash ? splashDefault : 1 }

    /// The saved count; without one, or with one that is not offered, the backend's default.
    static func read(id: String, controlRoot: URL, splash: Bool = false) -> Int {
        guard let line = SafeProfileFile.readLine(subdirectory: "parallel", id: id, controlRoot: controlRoot),
              let value = Int(line), options.contains(value) else { return fallback(splash: splash) }
        return value
    }

    static func write(_ slots: Int, id: String, controlRoot: URL, splash: Bool = false) throws {
        guard options.contains(slots) else { throw ModelRuntimeProfileError.invalidIdentifier }
        try SafeProfileFile.writeLine(slots == fallback(splash: splash) ? nil : "\(slots)", subdirectory: "parallel", id: id, controlRoot: controlRoot)
    }
}

enum DraftModelPreference: Equatable, Sendable {
    static func read(id: String, controlRoot: URL) -> String? {
        guard let line = SafeProfileFile.readLine(subdirectory: "draft", id: id, controlRoot: controlRoot),
              line != id, SafeProfileFile.validID(line) else { return nil }
        return line
    }

    static func write(_ draftID: String?, id: String, controlRoot: URL) throws {
        if let draftID {
            guard draftID != id, SafeProfileFile.validID(draftID) else { throw ModelRuntimeProfileError.invalidIdentifier }
            try SafeProfileFile.writeLine(draftID, subdirectory: "draft", id: id, controlRoot: controlRoot)
        } else {
            try SafeProfileFile.writeLine(nil, subdirectory: "draft", id: id, controlRoot: controlRoot)
        }
    }
}

enum SlotCachePreference: Equatable, Sendable {
    static func read(id: String, controlRoot: URL) -> Bool {
        SafeProfileFile.readLine(subdirectory: "slotcache", id: id, controlRoot: controlRoot) != "off"
    }

    static func write(_ enabled: Bool, id: String, controlRoot: URL) throws {
        try SafeProfileFile.writeLine(enabled ? nil : "off", subdirectory: "slotcache", id: id, controlRoot: controlRoot)
    }
}

enum SpeculativePreference: String, CaseIterable, Equatable, Hashable, Sendable, Identifiable {
    case auto = "auto"
    case mtpK2 = "mtp-k2"
    case mtpK1 = "mtp-k1"
    case dflash2P04 = "dflash2-p04"
    case dflash2Code = "dflash2-code"
    case dflash2Prob = "dflash2-prob"
    case ngramOnly = "ngram-only"
    case off = "off"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Auto (Recommended)"
        case .mtpK2: return "MTP (k=2 · balanced)"
        case .mtpK1: return "MTP (k=1 · prose)"
        case .dflash2P04: return "DFlash2 (p-min 0.4)"
        case .dflash2Code: return "Qwen4 code (DFlash2 · 7)"
        case .dflash2Prob: return "DFlash2 (probabilistic)"
        case .ngramOnly: return "N-gram only"
        case .off: return "Off"
        }
    }

    static func read(id: String, controlRoot: URL) -> Self {
        guard let line = SafeProfileFile.readLine(subdirectory: "spec", id: id, controlRoot: controlRoot),
              let value = Self(rawValue: line) else { return .auto }
        return value
    }

    static func write(_ value: Self, id: String, controlRoot: URL) throws {
        try SafeProfileFile.writeLine(value == .auto ? nil : value.rawValue, subdirectory: "spec", id: id, controlRoot: controlRoot)
    }
}

// The strategy in a launch manifest is resolved from preferences and inspected
// model metadata. Unlike the preference it describes one actual worker setup.
enum SpeculationStrategy: String {
    case off, ngram = "ngram-simple", mtp2 = "mtp", mtp1 = "mtp-k1"
    case simple = "draft-simple", dflash = "draft-dflash", dflash2 = "draft-dflash2"
    case dflash2Code = "draft-dflash2-code", dflash2Prob = "draft-dflash2-prob"
    case eagle3 = "draft-eagle3", dspark = "draft-dspark"

    var label: String {
        switch self {
        case .off: return "Off"
        case .ngram: return "N-gram"
        case .mtp1: return "MTP · 1 draft token"
        case .mtp2: return "MTP · 2 draft tokens"
        case .simple: return "Draft model"
        case .dflash: return "DFlash"
        case .dflash2: return "DFlash2"
        case .dflash2Code: return "DFlash2 · 7 draft tokens"
        case .dflash2Prob: return "DFlash2 · probabilistic"
        case .eagle3: return "EAGLE-3"
        case .dspark: return "DSpark"
        }
    }
}

enum SamplingPreset: Equatable, Hashable, Sendable {
    case runtimeDefault
    case qwen3
    case deepseek
    case gemma
    case llama
    case custom(temp: Double, topP: Double, minP: Double, repeatPenalty: Double)

    static let presets: [SamplingPreset] = [.runtimeDefault, .qwen3, .deepseek, .gemma, .llama]

    var tag: String {
        switch self {
        case .runtimeDefault: return "default"
        case .qwen3: return "qwen3"
        case .deepseek: return "deepseek"
        case .gemma: return "gemma"
        case .llama: return "llama"
        case .custom: return "custom"
        }
    }

    var label: String {
        switch self {
        case .runtimeDefault: return "Runtime default"
        case .qwen3: return "Qwen3 / Qwen4"
        case .deepseek: return "DeepSeek"
        case .gemma: return "Gemma"
        case .llama: return "Llama"
        case .custom: return "Custom"
        }
    }

    var parameters: (temp: Double, topP: Double, minP: Double, repeatPenalty: Double)? {
        switch self {
        case .runtimeDefault: return nil
        case .qwen3: return (0.60, 0.95, 0.00, 1.00)
        case .deepseek: return (0.60, 0.95, 0.05, 1.00)
        case .gemma: return (1.00, 0.95, 0.01, 1.00)
        case .llama: return (0.60, 0.90, 0.05, 1.05)
        case let .custom(temp, topP, minP, repeatPenalty): return (temp, topP, minP, repeatPenalty)
        }
    }

    var summary: String {
        guard let p = parameters else { return "Model and runtime defaults" }
        return String(format: "temp %.2f · top-p %.2f · min-p %.2f · repeat %.2f", p.temp, p.topP, p.minP, p.repeatPenalty)
    }

    private static func valid(_ temp: Double, _ topP: Double, _ minP: Double, _ repeatPenalty: Double) -> Bool {
        temp.isFinite && (0.0...2.0).contains(temp) &&
        topP.isFinite && (0.0...1.0).contains(topP) &&
        minP.isFinite && (0.0...1.0).contains(minP) &&
        repeatPenalty.isFinite && (0.5...2.0).contains(repeatPenalty)
    }

    static func override(id: String, controlRoot: URL) -> SamplingPreset? {
        guard let line = SafeProfileFile.readLine(subdirectory: "sampling", id: id, controlRoot: controlRoot) else { return nil }
        if line == "default" { return .runtimeDefault }
        let parts = line.split(whereSeparator: \.isWhitespace)
        guard (4...5).contains(parts.count),
              let temp = Double(parts[0]),
              let topP = Double(parts[1]),
              let minP = Double(parts[2]),
              let repeatPenalty = Double(parts[3]),
              valid(temp, topP, minP, repeatPenalty) else { return .runtimeDefault }
        let tag = parts.count == 5 ? String(parts[4]) : "custom"
        switch tag {
        case "qwen3": return .qwen3
        case "deepseek": return .deepseek
        case "gemma": return .gemma
        case "llama": return .llama
        default: return .custom(temp: temp, topP: topP, minP: minP, repeatPenalty: repeatPenalty)
        }
    }

    static func write(_ preset: SamplingPreset, id: String, controlRoot: URL, explicitDefault: Bool = false) throws {
        guard let p = preset.parameters else {
            try SafeProfileFile.writeLine(explicitDefault ? "default" : nil, subdirectory: "sampling", id: id, controlRoot: controlRoot)
            return
        }
        guard valid(p.temp, p.topP, p.minP, p.repeatPenalty) else {
            throw ModelRuntimeProfileError.invalidIdentifier
        }
        let text = String(format: "%.2f %.2f %.2f %.2f %@", p.temp, p.topP, p.minP, p.repeatPenalty, preset.tag)
        try SafeProfileFile.writeLine(text, subdirectory: "sampling", id: id, controlRoot: controlRoot)
    }
}

enum ModelRole: String, CaseIterable, Identifiable, Sendable {
    case code
    case fast
    case deep
    case vision

    var id: String { rawValue }
    var aliasID: String { "roster/\(rawValue)" }

    var label: String {
        switch self {
        case .code: return "Code"
        case .fast: return "Fast"
        case .deep: return "Deep"
        case .vision: return "Vision"
        }
    }

    var detail: String {
        switch self {
        case .code: return "Primary coding model (default for roster start)"
        case .fast: return "Lightweight model for quick turns or subagents"
        case .deep: return "Frontier or heavy reasoning model for hard turns and escalations"
        case .vision: return "Multimodal model for image inputs"
        }
    }

    static func read(_ role: ModelRole, controlRoot: URL) -> String? {
        guard let line = SafeProfileFile.readLine(subdirectory: "roles", id: role.rawValue, controlRoot: controlRoot),
              SafeProfileFile.validID(line) else { return nil }
        return line
    }

    static func write(_ modelID: String?, for role: ModelRole, controlRoot: URL) throws {
        if let modelID {
            guard SafeProfileFile.validID(modelID) else { throw ModelRuntimeProfileError.invalidIdentifier }
            try SafeProfileFile.writeLine(modelID, subdirectory: "roles", id: role.rawValue, controlRoot: controlRoot)
        } else {
            try SafeProfileFile.writeLine(nil, subdirectory: "roles", id: role.rawValue, controlRoot: controlRoot)
        }
    }

    static func allAssignments(controlRoot: URL) -> [String: String] {
        var map: [String: String] = [:]
        for role in allCases {
            if let target = read(role, controlRoot: controlRoot) {
                map[role.aliasID] = target
            }
        }
        return map
    }
}

enum LiveModelHealth {
    static func scanLog(_ url: URL) -> (overflows: Int, truncations: Int) {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return (0, 0) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return (0, 0) }
        guard let end = try? file.seekToEnd() else { return (0, 0) }
        let length = min(end, 32_768)
        guard (try? file.seek(toOffset: end - length)) != nil,
              let data = try? file.read(upToCount: Int(length)) else { return (0, 0) }
        let text = String(decoding: data, as: UTF8.self)
        var overflows = 0
        var truncations = 0
        for line in text.split(separator: "\n") {
            let lower = line.lowercased()
            if lower.contains("exceeds the available context size") { overflows += 1 }
            if lower.contains("stopped_limit") || lower.contains("\"finish_reason\":\"length\"")
                || lower.contains("\"stop_type\": \"limit\"") || lower.contains("\"stop_type\":\"limit\"") {
                truncations += 1
            }
        }
        return (overflows, truncations)
    }
}
