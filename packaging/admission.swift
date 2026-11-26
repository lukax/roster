import Darwin
import Foundation
import Metal

private let gib = 1_073_741_824.0
private struct Unavailable: Error { let reason: String; init(_ reason: String) { self.reason = reason } }

// Inputs and results are in GiB. Active jobs may be queued, only partly loaded, or
// fully resident. Without evidence of residency never credit them against live demand.
private func plan(physical: Double, metal: Double, live: Double, candidate: Double, active: Double) -> String {
    let reserve = max(2, physical * 0.08)
    let budget = min(metal, physical - reserve)
    let available = min(physical, live) - reserve
    let detail = String(format: "need %.1f GiB; registered %.1f GiB; model budget %.1f GiB (Metal %.1f GiB); live %.1f GiB before %.1f GiB OS reserve.", candidate, active, max(0, budget), metal, live, reserve)
    if candidate > budget { return "blocked Even alone this model exceeds the budget: " + detail }
    if candidate + active <= min(budget, available) { return "start " + detail }
    // Release is only a best case. The launcher must check again after stopping.
    if active > 0, candidate <= available + active { return "switch Stopping registered models may make room: " + detail }
    return "blocked Not enough live memory: " + detail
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
private func fileBytes(_ url: URL) throws -> Int {
    let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
    guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size > 0 else { throw Unavailable("Missing or incomplete model file.") }
    return size
}

private func hubBytes(_ key: String) throws -> Double {
    guard !key.isEmpty, key.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { throw Unavailable("Invalid registry key.") }
    struct Record: Decodable { let path: String }
    let record = models.appendingPathComponent("LocalModels/installed/\(key).json")
    let path = try JSONDecoder().decode(Record.self, from: Data(contentsOf: record)).path
    let entry = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    let root = models.appendingPathComponent("Hub").standardizedFileURL.resolvingSymlinksInPath()
    guard entry.path == path, path.hasPrefix(root.path + "/"), entry.pathExtension.lowercased() == "gguf" else { throw Unavailable("Invalid registered GGUF location.") }
    let name = entry.lastPathComponent as NSString
    let regex = try NSRegularExpression(pattern: #"^(.+-)([0-9]+)(-of-([0-9]+)\.gguf)$"#, options: .caseInsensitive)
    guard let m = regex.firstMatch(in: name as String, range: NSRange(location: 0, length: name.length)) else { return Double(try fileBytes(entry)) }
    let number = name.substring(with: m.range(at: 2)), suffix = name.substring(with: m.range(at: 3))
    guard Int(number) == 1, let n = Int(name.substring(with: m.range(at: 4))), (1...65535).contains(n), number.count <= 8 else { throw Unavailable("Invalid GGUF shard entry.") }
    let prefix = name.substring(with: m.range(at: 1)), directory = entry.deletingLastPathComponent()
    var total = 0.0
    for i in 1...n {
        let digits = String(i), padded = String(repeating: "0", count: max(0, number.count - digits.count)) + digits
        total += Double(try fileBytes(directory.appendingPathComponent(prefix + padded + suffix)))
    }
    return total
}

private func estimate(_ id: String) throws -> Double {
    // Pinned artifact lengths match StarterModels.swift. Reserve the full expected
    // amount even while a starter is downloading, or after a mapped file is removed.
    let artifacts: [(String, Int)]
    switch id {
    case "qwen": artifacts = [("Qwen3.6-35B-A3B/Qwen3.6-35B-A3B-UD-Q4_K_M.gguf", 22_134_528_992)]
    case "deepseek": artifacts = [5_257_664, 49_956_780_160, 40_964_890_464].enumerated().map {
        ("DeepSeek-V4-Flash-0731/UD-IQ2_M/DeepSeek-V4-Flash-0731-UD-IQ2_M-0000\($0.offset + 1)-of-00003.gguf", $0.element)
    }
    default:
        guard id.hasPrefix("hub-") else { throw Unavailable("Unknown model identifier.") }
        return footprint(try hubBytes(String(id.dropFirst(4))))
    }
    var bytes = 0.0
    for (path, expected) in artifacts {
        let url = models.appendingPathComponent(path)
        let actual = fm.fileExists(atPath: url.path) ? try fileBytesAllowingDownload(url) : 0
        bytes += Double(max(expected, actual))
    }
    return footprint(bytes)
}

private func fileBytesAllowingDownload(_ url: URL) throws -> Int {
    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard values.isRegularFile == true, let size = values.fileSize else { throw Unavailable("Cannot size starter model.") }
    return size
}

// Estimated KV cache, Metal compute buffers and server overhead for the launcher's
// single-slot 4K/8K contexts. Weight size alone is not the launch footprint.
private func footprint(_ bytes: Double) -> Double { let weights = bytes / gib; return weights + max(4, weights * 0.20) + 1 }

private let args = Array(CommandLine.arguments.dropFirst())
#if ADMISSION_TEST
// Pure policy harness: physical, Metal, live, candidate footprint, registered footprint (GiB).
private let fixture = args.compactMap(Double.init)
guard args.count == 5, fixture.count == 5, fixture.allSatisfy({ $0.isFinite && $0 >= 0 }) else { exit(2) }
print(plan(physical: fixture[0], metal: fixture[1], live: fixture[2], candidate: fixture[3], active: fixture[4]))
#else
guard let candidate = args.first else { exit(2) }
do {
    let machine = try snapshot(), need = try estimate(candidate)
    let active = try Set(args.dropFirst()).reduce(0.0) { total, id in total + (try estimate(id)) }
    print(plan(physical: machine.physical, metal: machine.metal, live: machine.live, candidate: need, active: active))
} catch let problem as Unavailable { print("blocked " + problem.reason) }
catch { print("blocked Cannot estimate all registered weights and GGUF shards. Check installed model files.") }
#endif
