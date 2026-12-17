import AppKit
import Darwin
import IOKit
import Metal
import SwiftUI

struct ActivityEntry: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case operation, failure }
    let id: UUID, timestamp: Date, kind: Kind, message: String, model: String?

    var summary: String { model.map { "\(message) · \($0)" } ?? message }

    fileprivate var validSize: Bool {
        !message.isEmpty && message.utf8.count <= 240 && (model?.utf8.count ?? 0) <= 96
    }
}

// The sole file writer runs off the main actor. Atomic snapshots keep the error
// acknowledgement and bounded event history consistent across an interrupted save.
private actor ActivityFile {
    struct Snapshot: Codable, Sendable {
        var entries: [ActivityEntry] = []
        var pendingError: ActivityEntry?
    }
    static let capacity = 256
    private static let byteLimit = 1 << 20
    private let root: URL, path: String
    // Darwin's temporary directory can begin with /var (a symlink). Foundation
    // can shorten /private/var back to /var; preserve the POSIX spelling for
    // O_NOFOLLOW_ANY. Never resolve a link beneath the supplied store root.
    private lazy var url: URL = {
        guard let canonical = realpath(root.path, nil) else { return root.appendingPathComponent(path) }
        defer { free(canonical) }
        return URL(fileURLWithPath: String(cString: canonical), isDirectory: true).appendingPathComponent(path)
    }()

    init(root: URL, path: String) { self.root = root; self.path = path }

    func load() throws -> Snapshot {
        let data: Data
        do { data = try readLocalModelRecord(url, upTo: Self.byteLimit, privateFile: true) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return Snapshot() }
        let saved = try JSONDecoder().decode(Snapshot.self, from: data)
        guard saved.entries.count <= Self.capacity, Set(saved.entries.map(\.id)).count == saved.entries.count,
              saved.entries.allSatisfy(\.validSize), saved.pendingError?.validSize != false,
              saved.pendingError == nil || saved.pendingError?.kind == .failure else { throw CocoaError(.fileReadCorruptFile) }
        return saved
    }

    func save(_ snapshot: Snapshot) throws {
        let data = try JSONEncoder().encode(snapshot)
        guard data.count <= Self.byteLimit else { throw CocoaError(.fileWriteOutOfSpace) }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dir = Darwin.open(directory.path, O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard dir >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { Darwin.close(dir) }
        let temporary = ".activity-\(UUID().uuidString)"
        let fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { unlinkat(dir, temporary, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard renameat(dir, temporary, dir, url.lastPathComponent) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

@MainActor final class ModelActivity: ObservableObject {
    static let shared: ModelActivity = {
        #if PANEL_TEST
        return ModelActivity(root: FileManager.default.temporaryDirectory, path: "LocalModelsPanel-\(UUID().uuidString)/activity.json")
        #else
        let env = ProcessInfo.processInfo.environment
        let home = (env["CFFIXED_USER_HOME"] ?? env["HOME"]).map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.homeDirectoryForCurrentUser
        return ModelActivity(root: home, path: "Library/Application Support/Local Models/Activity/activity.json")
        #endif
    }()
    static let capacity = ActivityFile.capacity

    enum StorageIssue: Equatable {
        case read, write
        var message: String {
            switch self {
            case .read: return "Could not read saved activity."
            case .write: return "Could not save activity."
            }
        }
    }
    @Published private(set) var entries: [ActivityEntry] = [] // oldest first, in observation order
    @Published private(set) var pendingError: ActivityEntry?
    @Published private(set) var storageIssue: StorageIssue?
    @Published private var storageAcknowledged = false
    var visibleError: String? {
        if let storageIssue, !storageAcknowledged { return storageIssue.message }
        return pendingError?.summary
    }
    let file: URL
    private let disk: ActivityFile
    private var worker: Task<Void, Never>?
    private var restored = false, dirty = false, changedPendingError = false
    private var clearedStatusModels = Set<String>()
    private var clearedDependencyErrors = false

    convenience init(file: URL) { self.init(root: file.deletingLastPathComponent(), path: file.lastPathComponent) }

    private init(root: URL, path: String) {
        file = root.appendingPathComponent(path)
        disk = ActivityFile(root: root, path: path)
        startWorker()
    }

    // Only app-authored operation labels, counts, and model display names belong
    // here. Do not pass runtime error text, console output, conversation content,
    // tool payloads, paths or URLs. Those never need to cross this boundary.
    func record(_ message: String, model: String? = nil, error: Bool = false) {
        let text = Self.label(message, bytes: 240)
        guard !text.isEmpty else { return }
        let label = model.map { Self.label($0, bytes: 96) }
        let entry = ActivityEntry(id: UUID(), timestamp: Date(), kind: error ? .failure : .operation,
                                  message: text, model: label?.isEmpty == false ? label : nil)
        if entries.count == Self.capacity { entries.removeFirst() }
        entries.append(entry)
        if error {
            if text == "Could not verify server status.", let m = entry.model { clearedStatusModels.remove(m) }
            if Self.isDependencyVerificationError(entry) { clearedDependencyErrors = false }
            pendingError = entry; changedPendingError = true
        }
        markDirty()
    }

    private static func label(_ input: String, bytes: Int) -> String {
        // Bound bytes, not Characters (a single grapheme can be arbitrarily long).
        var end = input.unicodeScalars.startIndex, count = 0
        while end != input.unicodeScalars.endIndex {
            let scalar = input.unicodeScalars[end]
            let kind = scalar.properties.generalCategory
            guard kind != .control, kind != .format, kind != .lineSeparator, kind != .paragraphSeparator,
                  count + scalar.utf8.count <= bytes else { break }
            count += scalar.utf8.count
            input.unicodeScalars.formIndex(after: &end)
        }
        return String(input.unicodeScalars[..<end]).trimmingCharacters(in: .whitespaces)
    }

    func acknowledgeVisibleError() {
        if storageIssue != nil, !storageAcknowledged { storageAcknowledged = true }
        else { acknowledgeError() }
    }

    func acknowledgeError() {
        guard pendingError != nil else { return }
        pendingError = nil
        changedPendingError = true
        markDirty()
    }

    private static func isDependencyVerificationError(_ entry: ActivityEntry) -> Bool {
        entry.model == nil && entry.message.hasSuffix(" See Settings → Local services.")
    }

    func clearDependencyVerificationError() {
        clearedDependencyErrors = true
        guard let current = pendingError, Self.isDependencyVerificationError(current) else { return }
        pendingError = nil
        changedPendingError = true
        markDirty()
    }

    func clearStatusVerificationError(for model: String) {
        let label = Self.label(model, bytes: 96)
        guard !label.isEmpty else { return }
        clearedStatusModels.insert(label)
        guard let current = pendingError,
              current.model == label,
              current.message == "Could not verify server status." else { return }
        pendingError = nil
        changedPendingError = true
        markDirty()
    }

    private func markDirty() {
        dirty = true
        if storageIssue == nil { startWorker() }
    }

    func retryStorage() { startWorker() }

    // Join pending restore/writes without blocking AppKit (including on quit).
    func flush() async {
        while let worker { await worker.value }
    }

    private func startWorker() {
        guard worker == nil else { return }
        worker = Task {
            defer { worker = nil }
            if !restored {
                do {
                    let saved = try await disk.load()
                    if !saved.entries.isEmpty, entries.count < Self.capacity {
                        entries.insert(contentsOf: saved.entries.suffix(Self.capacity - entries.count), at: 0)
                    }
                    if !changedPendingError {
                        if let savedError = saved.pendingError {
                            let clearedStatus = savedError.message == "Could not verify server status." &&
                                savedError.model.map { clearedStatusModels.contains($0) } == true
                            let clearedDependency = clearedDependencyErrors && Self.isDependencyVerificationError(savedError)
                            if clearedStatus || clearedDependency {
                                pendingError = nil
                                changedPendingError = true
                                dirty = true
                            } else {
                                pendingError = saved.pendingError
                            }
                        } else {
                            pendingError = nil
                        }
                    }
                    restored = true
                } catch { report(.read); return } // Never overwrite an unreadable history.
            }
            while dirty {
                dirty = false
                do { try await disk.save(.init(entries: entries, pendingError: pendingError)) }
                catch { dirty = true; report(.write); return }
            }
            if storageIssue != nil { storageIssue = nil; storageAcknowledged = false }
        }
    }

    private func report(_ issue: StorageIssue) {
        if storageIssue != issue { storageIssue = issue; storageAcknowledged = false }
    }
}

@MainActor struct ActivityStatusView: View {
    let open: () -> Void
    @ObservedObject private var activity = ModelActivity.shared

    init(open: @escaping () -> Void) { self.open = open }

    var body: some View {
        let latest = activity.entries.last?.summary, failure = activity.visibleError
        HStack(spacing: 6) {
            Button(action: open) {
                HStack(spacing: 6) {
                    Label("Activity", systemImage: "clock.arrow.circlepath").fixedSize()
                    Text("·").foregroundStyle(.secondary)
                    if let failure {
                        Label { Text(verbatim: failure) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                            .foregroundStyle(.orange).fontWeight(.semibold)
                    } else {
                        Text(verbatim: latest ?? "No activity yet").foregroundStyle(.secondary)
                    }
                }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6).padding(.vertical, 4).contentShape(Rectangle())
                    .hoverSurface(cornerRadius: 6)
            }.padding(.leading, -6).help(failure ?? latest ?? "Open model activity history")
            if failure != nil {
                Button(action: activity.acknowledgeVisibleError) { Image(systemName: "xmark.circle") }
                    .help("Acknowledge error; keep history").accessibilityLabel("Acknowledge error")
            }
            Divider().frame(height: 14)
            ResourceReadout(compact: true).fixedSize()
        }.font(.caption).buttonStyle(.borderless).padding(.horizontal, 14).frame(height: 36)
    }
}

private struct ResourceReading: Sendable {
    var cpu: Int?
    var gpu: Int?
    var availableGiB: Double?
    var gpuAvailableGiB: Double?
}

// One sampler per visible interval. Only the previous CPU tick counters are
// needed for a delta; no readings go into the activity store.
private actor ResourceSampler {
    private var previous: host_cpu_load_info_data_t?
    private let recommendedBytes = MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize

    func read(includeGPU: Bool) -> ResourceReading {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let stats = acceleratorStats()
        let ram = availableGiB(host)
        var headroom: Double?
        if !includeGPU, let ram, let used = stats?["In use system memory"] as? NSNumber, used.doubleValue >= 0 {
            var mb: UInt64 = 0, size = MemoryLayout<UInt64>.size
            if sysctlbyname("iogpu.wired_limit_mb", &mb, &size, nil, 0) == 0,
               let limit = mb > 0 ? Double(mb) / 1024 : recommendedBytes.map({ Double($0) / 1_073_741_824 }) {
                headroom = min(ram, max(0, limit - used.doubleValue / 1_073_741_824))
            }
        }
        let load = (stats?["Device Utilization %"] as? NSNumber)?.doubleValue
        return ResourceReading(cpu: cpuPercent(host), gpu: load.flatMap { (0...100).contains($0) ? Int($0.rounded()) : nil }, availableGiB: ram, gpuAvailableGiB: headroom)
    }

    private func cpuPercent(_ host: host_t) -> Int? {
        var cpu = host_cpu_load_info_data_t()
        let capacity = MemoryLayout.size(ofValue: cpu) / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &cpu) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { previous = nil; return nil }
        defer { previous = cpu }
        guard let old = previous?.cpu_ticks else { return nil }
        let ticks = cpu.cpu_ticks // user, system, idle, nice; 32-bit counters can wrap.
        let busy = UInt64(ticks.0 &- old.0) + UInt64(ticks.1 &- old.1) + UInt64(ticks.3 &- old.3)
        let total = busy + UInt64(ticks.2 &- old.2)
        return total == 0 ? nil : Int((100 * Double(busy) / Double(total)).rounded())
    }

    private func acceleratorStats() -> NSDictionary? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSDictionary { return stats }
        }
        return nil
    }

    private func availableGiB(_ host: host_t) -> Double? {
        var vm = vm_statistics64_data_t(), page: vm_size_t = 0
        let capacity = MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &vm) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS, host_page_size(host, &page) == KERN_SUCCESS, page > 0 else { return nil }
        // Match packaging/admission.swift: inactive pages count as available.
        return (Double(vm.free_count) + Double(vm.inactive_count)) * Double(page) / 1_073_741_824
    }
}

// The popover retains its hosting controller when closed. Observe the actual
// window as well as SwiftUI teardown so a retained Activity never polls unseen.
private struct VisibleResourceMonitor: NSViewRepresentable {
    let includeGPU: Bool
    let update: (ResourceReading) -> Void

    final class Probe: NSView {
        var includeGPU = false
        var update: ((ResourceReading) -> Void)?
        private var polling: Task<Void, Never>?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged(_:)),
                                                       name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
            visibilityChanged(nil)
        }

        @objc private func visibilityChanged(_ notification: Notification?) {
            guard window?.occlusionState.contains(.visible) == true else { stop(); return }
            guard polling == nil else { return }
            polling = Task { @MainActor [weak self] in
                let sampler = ResourceSampler()
                while !Task.isCancelled {
                    guard let includeGPU = self?.includeGPU else { return }
                    let reading = await sampler.read(includeGPU: includeGPU)
                    guard !Task.isCancelled, let self else { return }
                    self.update?(reading)
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }

        func stop() { polling?.cancel(); polling = nil }
    }

    func makeNSView(context: Context) -> Probe { Probe(frame: .zero) }
    func updateNSView(_ view: Probe, context: Context) {
        view.includeGPU = includeGPU
        view.update = update
    }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.update = nil; view.stop() }
}

private struct ResourceReadout: View {
    var compact = false
    private final class Snapshot: ObservableObject { @Published var reading = ResourceReading() }
    @StateObject private var snapshot = Snapshot()

    var body: some View {
        let reading = snapshot.reading
        let cpu = reading.cpu.map { "\($0)%" } ?? "—"
        let available = reading.availableGiB.map { $0.formatted(.number.precision(.fractionLength(1))) + " GiB" } ?? "—"
        Group {
            if compact {
                HStack(spacing: 8) {
                    let percent = reading.cpu.map { String(format: "%02d%%", $0) } ?? "––%"
                    let memory = reading.availableGiB.map { String(format: "%02d GiB", Int($0.rounded())) } ?? "–– GiB"
                    HStack(spacing: 3) {
                        Image(systemName: "cpu").font(.caption2).foregroundStyle(.tertiary).accessibilityHidden(true)
                        Text(verbatim: "100%").hidden().overlay(alignment: .trailing) {
                            Text(verbatim: percent).contentTransition(.numericText())
                        }
                    }
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore).accessibilityLabel("CPU \(percent)")
                    .help("CPU utilization: \(percent) (system-wide)")
                    HStack(spacing: 3) {
                        Image(systemName: "memorychip").font(.caption2).foregroundStyle(.tertiary).accessibilityHidden(true)
                        Text(verbatim: memory).contentTransition(.numericText())
                    }
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore).accessibilityLabel("MEM \(memory)")
                    .help(reading.gpuAvailableGiB.map { "Available unified memory: \(memory) (free + inactive) · GPU headroom: \(Int($0.rounded())) GiB" } ?? "Available unified memory: \(memory) (free + inactive)")
                }.font(.caption).monospacedDigit().accessibilityElement(children: .combine)
            } else {
                HStack(spacing: 12) {
                    cell("CPU", cpu, symbol: "cpu")
                    Divider().frame(height: 28)
                    cell("GPU", reading.gpu.map { "\($0)%" } ?? "—", symbol: "sparkles")
                    Divider().frame(height: 28)
                    cell("Available memory", available, symbol: "memorychip")
                }.padding(.horizontal, 12).padding(.vertical, 10).rowSurface()
                    .help("System-wide utilization and available memory (free + inactive). A dash means no current reading.")
            }
        }
        .background { VisibleResourceMonitor(includeGPU: !compact) { snapshot.reading = $0 } }
    }

    private func cell(_ label: String, _ value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(verbatim: label).font(.caption).foregroundStyle(.secondary)
            }
            Text(verbatim: value).font(.title3.weight(.semibold)).monospacedDigit()
                .contentTransition(.numericText())
                .animation(.easeOut(duration: 0.2), value: value)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

@MainActor struct ActivityLogView: View {
    @ObservedObject private var activity = ModelActivity.shared
    @ObservedObject private var router = LocalModelRouter.shared
    var runningModels: [(id: String, name: String, port: Int)] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ResourceReadout()
            if router.ledger.totalRequests > 0 || router.autopilotMode != .localOnly {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: router.autopilotMode.symbol).font(.caption).foregroundStyle(.secondary)
                        Text("Autopilot · \(router.autopilotMode.title)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if let hit = router.ledger.localCacheHitPercent {
                            Text("KV cache \(hit)%").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                .padding(.horizontal, 6).padding(.vertical, 1.5).pillSurface()
                        }
                    }
                    HStack(spacing: 10) {
                        MetricTile(label: "Local share", value: router.ledger.localSharePercent.map { "\($0)%" } ?? "—", tint: .green)
                        MetricTile(label: "Routed", value: "\(router.ledger.totalRequests)")
                        MetricTile(label: "Loops rescued", value: "\(router.ledger.loopsRescued)", tint: router.ledger.loopsRescued > 0 ? .orange : .primary)
                        MetricTile(label: "Est. saved", value: String(format: "$%.2f", router.ledger.estimatedSavedUSD), tint: .teal)
                    }
                    if !router.recentEvents.isEmpty {
                        Divider()
                        ForEach(router.recentEvents.prefix(4)) { ev in
                            HStack(spacing: 6) {
                                StatusDot(color: ev.destination == "Cloud" ? .blue : ev.destination == "Escalated" ? .orange : .green, size: 5.5)
                                Text(verbatim: "\(ev.client) · \(ev.destination)").font(.caption2.weight(.medium))
                                Text(verbatim: ev.modelName).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                                if let note = ev.note {
                                    Text(verbatim: note).font(.caption2).foregroundStyle(.orange).lineLimit(1)
                                } else if let tps = ev.decodeTPS {
                                    Text(String(format: "%.0f tok/s", tps)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }.padding(10).cardSurface()
            }
            if !runningModels.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Active models").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(runningModels, id: \.id) { model in
                        ModelTelemetryRow(name: model.name, port: model.port)
                    }
                }.padding(8).rowSurface()
            }
            Text("Latest first · Up to \(ModelActivity.capacity) local events. Conversation content is not logged.")
                .font(.caption).foregroundStyle(.secondary)
            if let issue = activity.storageIssue {
                Label(issue.message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("New activity is kept in memory. Check the activity folder and retry.").font(.caption)
                HStack {
                    Button("Show folder") { NSWorkspace.shared.activateFileViewerSelecting([activity.file.deletingLastPathComponent()]) }
                    Button("Retry", action: activity.retryStorage)
                }.controlSize(.small)
            }
            if let failure = activity.pendingError {
                HStack(alignment: .firstTextBaseline) {
                    Label { Text(verbatim: failure.summary) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    Spacer(minLength: 0)
                    Button("Acknowledge", action: activity.acknowledgeError)
                }.foregroundStyle(.orange).font(.caption).controlSize(.small)
            }
            Divider()
            if activity.entries.isEmpty {
                PanelEmptyState(symbol: "clock.arrow.circlepath", title: "No activity yet",
                                detail: "Model starts, downloads and repair steps appear here.")
                    .rowSurface()
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        let reversed = Array(activity.entries.reversed())
                        ForEach(reversed.indices, id: \.self) { i in
                            let entry = reversed[i]
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(entry.timestamp.formatted(date: .abbreviated, time: .standard)).monospacedDigit()
                                    if let model = entry.model {
                                        Text(verbatim: model).lineLimit(1).truncationMode(.middle)
                                            .padding(.horizontal, 6).padding(.vertical, 1).pillSurface()
                                    }
                                }.font(.caption).foregroundStyle(.secondary)
                                if entry.kind == .failure {
                                    Label { Text(verbatim: entry.message) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                                        .foregroundStyle(.orange)
                                } else {
                                    Label { Text(verbatim: entry.message) } icon: { Image(systemName: "checkmark.circle").foregroundStyle(.tertiary) }
                                }
                            }.padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityElement(children: .combine)
                            if i + 1 < reversed.count { Divider() }
                        }
                    }.padding(.horizontal, 12).rowSurface().textSelection(.enabled)
                }
            }
        }.panelColumn().padding(14).frame(maxHeight: .infinity, alignment: .top)
    }
}
