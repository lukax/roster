import AppKit
import Metal
import ServiceManagement
import SwiftUI

enum PreferenceKind { case memory, login, caps }

private enum PreferenceChange {
    case memory(fromMB: UInt64, toGiB: UInt64)
    case login(enable: Bool)

    var question: String {
        switch self {
        case let .memory(_, gib):
            let target = gib == 0 ? "macOS automatic" : "\(gib) GiB"
            return "Set the wired GPU budget to \(target)?"
        case let .login(enable):
            return enable ? "Open Local Models when you log in?" : "Stop opening Local Models at login?"
        }
    }
}

private final class PreferenceForm: ObservableObject {
    @Published var draft = 0.0
    @Published var review: PreferenceChange?
    @Published var message = ""
    @Published var loginError = false
    @Published var capsDrafts: [String: String] = [:]
    @Published var capsSaved: [String: String] = [:]
    @Published var capsSavedAt: [String: Date] = [:]
}

// One capability string per model id, stored beside the managed jobs so the
// launch script can pass it to llama-server as --capabilities. Empty = the
// patched runtime's truthful default (completion + chat + tools for chat models).
private enum CapabilityStore {
    static func file(_ id: String, directory: URL) -> URL { directory.appendingPathComponent(id) }
    static func read(_ id: String, directory: URL) -> String {
        (try? String(contentsOf: file(id, directory: directory), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
    }
    static func save(_ id: String, value: String, directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let trimmed = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: ",")
        if trimmed.isEmpty { try? FileManager.default.removeItem(at: file(id, directory: directory)) }
        else { try? Data((trimmed + "\n").utf8).write(to: file(id, directory: directory)) }
    }
}

@MainActor
struct PanelPreferences: View {
    let kind: PreferenceKind
    let current: () -> SettingsStatus
    let changed: () -> Void
    let capsDirectory: URL?
    let library: () -> [(id: String, name: String, running: Bool)]
    let restartModel: (String) -> Void
    @StateObject private var form = PreferenceForm()

    init(kind: PreferenceKind, current: @escaping () -> SettingsStatus, changed: @escaping () -> Void,
         capsDirectory: URL? = nil, library: @escaping () -> [(id: String, name: String, running: Bool)] = { [] },
         restartModel: @escaping (String) -> Void = { _ in }) {
        self.kind = kind
        self.current = current
        self.changed = changed
        self.capsDirectory = capsDirectory
        self.library = library
        self.restartModel = restartModel
    }

    private static let gib: UInt64 = 1 << 30
    private static let physical = ProcessInfo.processInfo.physicalMemory
    private static let maximum = (physical - 1) / gib
    private static let recommended = MTLCreateSystemDefaultDevice().map { memoryLabel($0.recommendedMaxWorkingSetSize) } ?? "Unavailable"
    private static let recommendedGiB = MTLCreateSystemDefaultDevice().map { Double($0.recommendedMaxWorkingSetSize) / Double(gib) }

    private static func memoryLabel(_ bytes: UInt64) -> String {
        (Double(bytes) / Double(gib)).formatted(.number.precision(.fractionLength(0...1))) + " GiB"
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 3)) { _ in
            let status = current()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch kind {
                    case .memory: memory(status)
                    case .login: login(status)
                    case .caps: caps()
                    }
                    if let change = form.review {
                        Divider()
                        Text(change.question).font(.headline)
                        if case .memory = change {
                            Text("macOS will ask for administrator approval.").foregroundStyle(.secondary)
                        }
                        HStack {
                            Button("Cancel") { form.review = nil }
                            Button("Confirm change") { apply(change) }.buttonStyle(.borderedProminent)
                        }
                    }
                    if !form.message.isEmpty { Text(form.message).font(.callout).textSelection(.enabled) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
        }
        .onAppear(perform: reset)
        .onChange(of: kind) { _, _ in reset() }
    }

    private func reset() {
        form.draft = current().wiredMB.map { Double($0) / 1024 } ?? 0
        form.review = nil
        form.message = ""
        form.loginError = false
    }

    @ViewBuilder private func memory(_ status: SettingsStatus) -> some View {
        Label("GPU memory budget", systemImage: "memorychip").font(.title2.bold())
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow { Text("Wired limit"); Text(status.wiredLabel).fontWeight(.semibold) }
            GridRow { Text("Unified memory"); Text(Self.memoryLabel(Self.physical)) }
            GridRow { Text("Metal recommendation"); Text(Self.recommended) }
        }.monospacedDigit()
            .padding(12).rowSurface()
        Divider()
        if form.review == nil {
            let gib = Int(form.draft.rounded())
            HStack {
                Text(gib == 0 ? "Automatic (macOS)" : "\(gib) GiB").font(.headline).monospacedDigit()
                Spacer()
                Text("Current: \(status.wiredLabel)").font(.caption).foregroundStyle(.secondary)
            }
            Slider(value: $form.draft, in: 0...Double(max(Self.maximum, 1)), step: 1)
                .disabled(Self.maximum == 0)
                .accessibilityLabel("GPU memory budget")
                .accessibilityValue(gib == 0 ? "Automatic" : "\(gib) GiB")
                .onChange(of: form.draft) { _, _ in form.message = "" }
            MemoryRangeMarks(maximum: Double(Self.maximum),
                             current: status.wiredMB.map { Double($0) / 1024 },
                             recommended: Self.recommendedGiB)
            Text("0 = macOS automatic. A custom budget lasts until reboot; leave room for other apps.").font(.caption).foregroundStyle(.secondary)
            if status.wiredMB == nil { Text("Cannot read this Mac’s wired GPU limit.").font(.callout) }
            let unchanged = status.wiredMB.map { UInt64(gib) * 1024 == $0 } ?? false
            Button("Review change…", action: reviewMemory).disabled(status.wiredMB == nil || unchanged)
        }
    }

    private func reviewMemory() {
        guard let mb = current().wiredMB else { form.message = "Cannot read the current limit."; return }
        let gib = UInt64(form.draft.rounded())
        guard gib <= Self.maximum else { form.message = "Enter a whole number from 0 through \(Self.maximum)."; return }
        guard gib * 1024 != mb else { form.message = "The budget is already set to that value."; return }
        form.message = ""
        form.review = .memory(fromMB: mb, toGiB: gib)
    }

    @ViewBuilder private func login(_ status: SettingsStatus) -> some View {
        Label("Open at login", systemImage: "person.crop.circle").font(.title2.bold())
        HStack(spacing: 8) {
            Circle().fill(Self.loginTint(status.login)).frame(width: 9, height: 9)
            Text(verbatim: status.login).fontWeight(.semibold)
            Text("· current setting").font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        Text("Only the menu bar controls open at login. This does not start an inference server.").foregroundStyle(.secondary)
        if form.review == nil {
            switch status.login {
            case "On", "Off":
                Button(status.login == "On" ? "Turn off…" : "Turn on…") {
                    form.message = ""; form.loginError = false
                    form.review = .login(enable: status.login == "Off")
                }
            case "Needs approval": Text("Allow Local Models in Login Items to finish enabling it.")
            default: Text("macOS could not find this app’s login item.")
            }
        }
        if status.login == "Needs approval" || form.loginError {
            Button("Open Login Items in System Settings") { SMAppService.openSystemSettingsLoginItems() }.buttonStyle(.link)
        }
    }

    private static func loginTint(_ state: String) -> Color {
        switch state {
        case "On": return .green
        case "Needs approval": return .orange
        default: return .secondary
        }
    }

    private func apply(_ change: PreferenceChange) {
        switch change {
        case let .memory(previous, gib):
            guard current().wiredMB == previous else {
                form.message = "The current GPU limit changed. Review the new value before applying."; return
            }
            let target = gib * 1024
            var error: NSDictionary?
            let command = "do shell script \"/usr/sbin/sysctl -w iogpu.wired_limit_mb=\(target)\" with administrator privileges"
            if NSAppleScript(source: command)?.executeAndReturnError(&error) == nil {
                if (error?[NSAppleScript.errorNumber] as? Int) == -128 { form.message = "Change canceled." }
                else { form.message = error?[NSAppleScript.errorMessage] as? String ?? "macOS could not apply the GPU budget." }
            } else {
                let applied = current().wiredMB == target
                if applied { form.draft = Double(target) / 1024 }
                if !applied { form.message = "macOS did not report the requested budget." }
            }
        case let .login(enable):
            guard current().login == (enable ? "Off" : "On") else {
                form.message = "The login setting changed. Review its current status before continuing."; return
            }
            do {
                if enable { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                form.message = current().login == "Needs approval" ? "" : "Login setting updated."
            } catch {
                form.message = error.localizedDescription
                form.loginError = true
            }
        }
        changed()
    }

    private static let capabilityChips = ["completion", "chat", "tools", "embedding"]

    private func caps() -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let directory = capsDirectory {
                let models = library()
                if models.isEmpty {
                    Text("No models installed yet.").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(models, id: \.id) { model in
                        capsRow(model, directory: directory)
                    }
                }
            } else {
                Text("Capabilities are unavailable in this build.").font(.caption).foregroundStyle(.secondary)
            }
            if !form.message.isEmpty {
                Text(form.message).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var standardChips: Set<String> { Set(Self.capabilityChips) }

    private func draftTokens(_ id: String, directory: URL) -> Set<String> {
        Set((form.capsDrafts[id] ?? CapabilityStore.read(id, directory: directory))
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    private func spareTokens(_ id: String, directory: URL) -> String {
        draftTokens(id, directory: directory).subtracting(standardChips).sorted().joined(separator: ",")
    }

    private func setDraft(_ value: Set<String>, for id: String, directory: URL, save: Bool) {
        let joined = value.sorted().joined(separator: ",")
        form.capsDrafts[id] = joined
        if save { commit(id, draft: joined, directory: directory) }
    }

    private func toggleChip(_ token: String, for id: String, directory: URL) {
        var tokens = draftTokens(id, directory: directory)
        if tokens.contains(token) { tokens.remove(token) } else { tokens.insert(token) }
        setDraft(tokens, for: id, directory: directory, save: true)
    }

    private func commit(_ id: String, draft: String, directory: URL) {
        CapabilityStore.save(id, value: draft, directory: directory)
        form.capsSaved[id] = CapabilityStore.read(id, directory: directory)
        form.capsSavedAt[id] = .now
        form.message = "Saved. \(library().first { $0.id == id }?.name ?? "The model") restarts to apply."
    }

    private func capsRow(_ model: (id: String, name: String, running: Bool), directory: URL) -> some View {
        let id = model.id
        let active = draftTokens(id, directory: directory)
        let saved = form.capsSaved[id] ?? CapabilityStore.read(id, directory: directory)
        let savedTokens = Set(saved.split(separator: ",").map { String($0) })
        let dirty = (form.capsDrafts[id] ?? saved) != saved
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(model.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Circle().fill(model.running ? Color.green : Color.secondary).frame(width: 7, height: 7)
                Text(model.running ? "Running" : "Stopped").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                if dirty {
                    Button("Undo") {
                        form.capsDrafts[id] = saved
                    }.buttonStyle(.borderless).font(.callout)
                }
                Button("Reset") {
                    setDraft([], for: id, directory: directory, save: true)
                }.buttonStyle(.borderless).font(.callout)
                    .disabled(active.isEmpty && !dirty)
            }
            HStack(spacing: 6) {
                ForEach(Self.capabilityChips, id: \.self) { token in
                    chip(token, isOn: active.contains(token)) { toggleChip(token, for: id, directory: directory) }
                }
                TextField("extra, tokens", text: Binding(
                    get: { spareTokens(id, directory: directory) },
                    set: {
                        let extras = Set($0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
                        let merged = active.intersection(standardChips).union(extras)
                        form.capsDrafts[id] = merged.sorted().joined(separator: ",")
                    }
                ))
                .textFieldStyle(.roundedBorder).font(.caption).frame(width: 96)
                .help("Any extra capability tokens beyond the standard set")
            }
            HStack(spacing: 6) {
                Text(saved.isEmpty ? "Defaults: completion, chat, tools" : "Serving: \(saved)").font(.caption2).foregroundStyle(.secondary)
                if dirty {
                    Text("changed — restart to apply").font(.caption2).foregroundStyle(.orange)
                } else if active == savedTokens {
                    Text("up to date").font(.caption2).foregroundStyle(.green)
                    Spacer()
                    if model.running {
                        Button("Restart") { restartModel(id) }
                            .buttonStyle(.bordered).font(.caption)
                            .help("Restart now to serve the current capabilities")
                    }
                }
            }
        }
        .padding(10).rowSurface()
    }

    private func chip(_ token: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(token).font(.caption.weight(isOn ? .semibold : .regular))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(isOn ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.12), in: Capsule())
                .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
        }.buttonStyle(.plain)
    }
}

// Where the current limit and Metal's recommendation sit on the slider's own
// scale, so a budget becomes a position rather than a magic number.
private struct MemoryRangeMarks: View {
    let maximum: Double
    let current: Double?
    let recommended: Double?

    @ViewBuilder var body: some View {
        if recommended != nil || current != nil {
            VStack(alignment: .leading, spacing: 4) {
                GeometryReader { geo in
                    let width = geo.size.width
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color(nsColor: .separatorColor).opacity(0.5))
                        if let recommended { marker(at: recommended, width: width, color: Color.accentColor) }
                        if let current { marker(at: current, width: width, color: .secondary) }
                    }
                }.frame(height: 8)
                HStack(spacing: 10) {
                    if recommended != nil {
                        HStack(spacing: 4) {
                            Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                            Text("Metal recommendation").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    if current != nil {
                        HStack(spacing: 4) {
                            Circle().fill(.secondary).frame(width: 6, height: 6)
                            Text("Current limit").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func marker(at value: Double, width: Double, color: Color) -> some View {
        let fraction = maximum > 0 ? min(max(value / maximum, 0), 1) : 0
        return Capsule().fill(color).frame(width: 2, height: 8)
            .position(x: 1 + fraction * max(0, width - 2), y: 4)
    }
}
