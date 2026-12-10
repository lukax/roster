import AppKit
import ServiceManagement
import SwiftUI

@MainActor struct ReleaseDetails<Version: Comparable & Codable>: View {
    @ObservedObject var updates: ReleaseUpdates<Version>
    let installedLabel: String, latestLabel: String, format: (Version) -> String
    var showAutomaticStatus: Bool = true

    var body: some View {
        let hasUpdate = updates.availableBuild != nil
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                if showAutomaticStatus {
                    LabeledContent("Automatic checks") {
                        Text(updates.automatic ? "On · daily" : "Off").foregroundStyle(.secondary)
                    }
                }
                LabeledContent(installedLabel) {
                    Text(verbatim: updates.installed.map(format) ?? "Unknown")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                LabeledContent(updates.result.failure != nil && updates.result.latest != nil ? "Last known release" : latestLabel) {
                    Text(verbatim: updates.result.latest.map(format) ?? "Unknown")
                        .monospacedDigit()
                        .fontWeight(hasUpdate ? .semibold : .regular)
                        .foregroundStyle(hasUpdate ? Color.orange : Color.secondary)
                }
            }.foregroundStyle(.primary)

            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        if updates.currentCheck != nil {
                            ProgressView().controlSize(.mini).accessibilityHidden(true)
                        } else if hasUpdate {
                            StatusDot(color: .orange, size: 6)
                        } else if updates.result.verified != nil && updates.result.failure == nil {
                            StatusDot(color: .green, size: 6)
                        }
                        Text(updates.status).font(.caption).foregroundStyle(.secondary)
                    }
                    if let verified = updates.result.verified {
                        Text("Last verified: \(verified.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: 4)
                Button("Check Now") { updates.checkNow() }
                    .controlSize(.small).disabled(updates.currentCheck != nil)
            }
        }.font(.callout)
    }
}

enum PreferenceKind { case memory, login, modelCaps }

private enum PreferenceChange {
    case memory(fromMB: UInt64, toGiB: UInt64)
    case login(enable: Bool)

}

private final class PreferenceForm: ObservableObject {
    @Published var draft = 0.0
    @Published var expanded = false
    var editingBudget = false
    var pendingBudget: Task<Void, Never>?
    @Published var message = ""
    @Published var loginError = false
    // Keep the field's unparsed text while typing (including a trailing comma).
    @Published var extraDrafts: [String: String] = [:]
    @Published var capabilityFeedback: [String: String] = [:]
}

// One capability string per model id, stored beside the managed jobs so the
// launch script can pass it to llama-server as --capabilities. Empty = the
// patched runtime's truthful default (completion + chat + tools for chat models).
private enum CapabilityStore {
    static let standard = ["completion", "chat", "tools", "embedding"]
    static let supportsOverrides = Bundle.main.url(forResource: "llama-capabilities", withExtension: nil) != nil
    static func file(_ id: String, directory: URL) -> URL { directory.appendingPathComponent(id) }
    static func read(_ id: String, directory: URL) throws -> String {
        do {
            return try String(contentsOf: file(id, directory: directory), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return ""
        }
    }
    static func tokens(_ list: String) -> Set<String> {
        Set(list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    @MainActor static func save(_ id: String, modelName: String, tokens: Set<String>, directory: URL) throws {
        do {
            try write(id, tokens: tokens, directory: directory)
            ModelActivity.shared.record("Saved capability settings for next start.", model: modelName)
        } catch {
            ModelActivity.shared.record("Could not save capability settings.", model: modelName, error: true)
            throw error
        }
    }

    private static func write(_ id: String, tokens: Set<String>, directory: URL) throws {
        let url = file(id, directory: directory)
        if tokens.isEmpty {
            do { try FileManager.default.removeItem(at: url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
        } else {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data((tokens.sorted().joined(separator: ",") + "\n").utf8).write(to: url, options: .atomic)
        }
    }
}


@MainActor
struct PanelPreferences: View {
    let kind: PreferenceKind
    let current: () -> SettingsStatus
    let changed: () -> Void
    let capsDirectory: URL?
    let model: PanelModel?
    let restartModel: (String) -> Void
    @StateObject private var form = PreferenceForm()

    init(kind: PreferenceKind, current: @escaping () -> SettingsStatus, changed: @escaping () -> Void,
         capsDirectory: URL? = nil, model: PanelModel? = nil,
         restartModel: @escaping (String) -> Void = { _ in }) {
        self.kind = kind
        self.current = current
        self.changed = changed
        self.capsDirectory = capsDirectory
        self.model = model
        self.restartModel = restartModel
    }

    private static let gib: UInt64 = 1 << 30
    private static let physical = ProcessInfo.processInfo.physicalMemory
    private static let maximum = (physical - 1) / gib


    var body: some View {
        Group {
            if kind == .memory {
                let status = current()
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        form.expanded.toggle()
                        if form.expanded { reset() }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "memorychip").frame(width: 20).foregroundStyle(.secondary)
                            Text("GPU memory budget")
                            Spacer()
                            Text(form.expanded && status.wiredMB != nil ? budgetLabel : status.wiredLabel)
                                .foregroundStyle(.secondary).monospacedDigit()
                            Image(systemName: form.expanded ? "chevron.up" : "chevron.down").font(.caption)
                        }.padding(.horizontal, 4).padding(.vertical, 2).contentShape(Rectangle())
                            .hoverSurface(cornerRadius: 6)
                    }.buttonStyle(.plain).padding(.horizontal, -4).accessibilityValue(form.expanded ? "Expanded" : "Collapsed")
                    if form.expanded { Divider(); memory(status).onDisappear { form.pendingBudget?.cancel(); form.editingBudget = false } }
                }.font(.callout).padding(.vertical, 8)
            } else if kind == .login {
                VStack(alignment: .leading, spacing: 4) {
                    login(current())
                    if form.loginError { Text(form.message).font(.caption).textSelection(.enabled) }
                }.padding(.vertical, 8)
            } else {
                caps()
            }
        }.onAppear(perform: reset).onChange(of: kind) { _, _ in reset() }
    }

    private func reset() {
        if kind == .memory { form.draft = current().wiredMB.map { Double($0) / 1024 } ?? 0 }
        form.message = ""
        form.loginError = false
    }

    private var budgetLabel: String {
        form.draft == 0 ? "Auto" : "\(Int(form.draft.rounded())) GiB"
    }

    private func memory(_ status: SettingsStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Slider(value: Binding(get: { form.draft }, set: { value in
                form.draft = value
                if !form.editingBudget { scheduleBudget(previous: status.wiredMB) }
            }), in: 0...Double(max(Self.maximum, 1)), step: 1, onEditingChanged: { editing in
                form.editingBudget = editing
                form.pendingBudget?.cancel()
                if !editing { scheduleBudget(previous: status.wiredMB) }
            })
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                form.draft = 0
                scheduleBudget(previous: status.wiredMB)
            })
            .disabled(Self.maximum == 0 || status.wiredMB == nil)
            .accessibilityLabel("GPU memory budget").accessibilityValue(budgetLabel)
            HStack {
                if form.draft > 0, status.wiredMB != nil {
                    Button("Reset to Auto") {
                        form.draft = 0
                        scheduleBudget(previous: status.wiredMB)
                    }
                    .buttonStyle(.borderless).font(.caption2)
                    .foregroundStyle(Color.accentColor)
                    .help("Follow macOS’s automatic GPU memory limit.")
                } else {
                    Text("Auto")
                }
                Spacer()
                Text("\(Self.maximum) GiB")
            }.font(.caption2).monospacedDigit().foregroundStyle(.tertiary)
            Text(status.wiredMB == nil ? "Current limit unavailable." : "Double-click for Auto. Changes require macOS approval.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !form.message.isEmpty { Text(form.message).font(.caption).textSelection(.enabled) }
        }
    }

    private func scheduleBudget(previous: UInt64?) {
        form.pendingBudget?.cancel()
        form.message = ""
        let gib = UInt64(form.draft.rounded())
        guard let previous, gib <= Self.maximum, gib * 1024 != previous else { return }
        // Let a double-click replace the first click before requesting authorization.
        form.pendingBudget = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
            apply(.memory(fromMB: previous, toGiB: gib))
        }
    }

    @ViewBuilder private func login(_ status: SettingsStatus) -> some View {
        Toggle(isOn: Binding(get: { status.login == "On" }, set: { enable in
            form.loginError = false
            apply(.login(enable: enable))
        })) {
            HStack(spacing: 8) {
                Image(systemName: "person.crop.circle").frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
                Text("Open at login")
            }
        }.toggleStyle(SettingsToggleStyle())
        if form.loginError {
            Button("Open Login Items in System Settings") { SMAppService.openSystemSettingsLoginItems() }.buttonStyle(.link)
        }
    }

    private func apply(_ change: PreferenceChange) {
        switch change {
        case let .memory(previous, gib):
            defer { form.draft = current().wiredMB.map { Double($0) / 1024 } ?? 0 }
            guard current().wiredMB == previous else {
                form.message = "The current GPU limit changed. Review the new value before applying."
                ModelActivity.shared.record(form.message, error: true); return
            }
            let target = gib * 1024
            ModelActivity.shared.record("Requesting GPU memory budget change.")
            var error: NSDictionary?
            let command = "do shell script \"/usr/sbin/sysctl -w iogpu.wired_limit_mb=\(target)\" with administrator privileges"
            if NSAppleScript(source: command)?.executeAndReturnError(&error) == nil {
                if (error?[NSAppleScript.errorNumber] as? Int) == -128 { form.message = "Change canceled." }
                else { form.message = error?[NSAppleScript.errorMessage] as? String ?? "macOS could not apply the GPU budget." }
                let cancelled = (error?[NSAppleScript.errorNumber] as? Int) == -128
                ModelActivity.shared.record(cancelled ? "GPU budget change cancelled." : "macOS could not apply the GPU budget.", error: !cancelled)
            } else {
                let applied = current().wiredMB == target
                if applied {
                    form.draft = Double(target) / 1024
                    form.message = "GPU memory budget updated."
                } else { form.message = "macOS did not report the requested budget." }
                ModelActivity.shared.record(form.message, error: !applied)
            }
        case let .login(enable):
            let state = current().login
            guard state == (enable ? "Off" : "On") else {
                form.loginError = true
                switch state {
                case "Needs approval": form.message = "Allow Roster in Login Items."
                case "On", "Off": form.message = "The login setting changed. Try again."
                default: form.message = "macOS couldn’t access this login item."
                }
                changed()
                return
            }
            do {
                if enable { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                form.loginError = current().login == "Needs approval"
                form.message = form.loginError ? "Allow Roster in Login Items." : "Login setting updated."
            } catch {
                form.message = error.localizedDescription
                form.loginError = true
            }
        }
        changed()
    }

    private static let standardTokens = Set(CapabilityStore.standard)

    private func caps() -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !CapabilityStore.supportsOverrides {
                Text("This bundled runtime reports its own defaults. Saved overrides are preserved but aren’t applied.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let directory = capsDirectory, let model {
                Text("Overrides change what API clients see after the next start. They don’t add features.")
                    .font(.callout).foregroundStyle(.secondary)
                capsRow((model.id, model.name, model.running), directory: directory)
            } else {
                Text("Capabilities are unavailable in this build.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func commit(_ id: String, modelName: String, tokens: Set<String>, directory: URL, keepExtraDraft: Bool = false) {
        do {
            try CapabilityStore.save(id, modelName: modelName, tokens: tokens, directory: directory)
            if !keepExtraDraft { form.extraDrafts[id] = nil }
            form.capabilityFeedback[id] = tokens.isEmpty ? "Runtime defaults restored for next start." : "Saved for next start."
        } catch {
            form.capabilityFeedback[id] = "Couldn’t save capabilities: \(error.localizedDescription)"
        }
    }

    @ViewBuilder private func capsRow(_ model: (id: String, name: String, running: Bool), directory: URL) -> some View {
        switch Result(catching: { try CapabilityStore.read(model.id, directory: directory) }) {
        case .success(let saved):
            capabilityEditor(model, saved: saved, directory: directory)
        case .failure(let error):
            VStack(alignment: .leading, spacing: 6) {
                Label("Couldn’t read saved capabilities.", systemImage: "exclamationmark.triangle")
                Text(error.localizedDescription).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading).rowSurface()
        }
    }

    private func capabilityEditor(_ model: (id: String, name: String, running: Bool), saved: String, directory: URL) -> some View {
        let id = model.id
        let savedTokens = CapabilityStore.tokens(saved)
        let extras = savedTokens.subtracting(Self.standardTokens).sorted().joined(separator: ", ")
        let draft = form.extraDrafts[id] ?? extras
        let proposed = savedTokens.intersection(Self.standardTokens).union(CapabilityStore.tokens(draft))
        let dirty = proposed != savedTokens
        return VStack(alignment: .leading, spacing: 8) {
            Text(saved.isEmpty ? "Next start: runtime defaults" : "Next start: \(saved)")
                .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            Text("Standard overrides · saves on selection").font(.caption.weight(.semibold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(CapabilityStore.standard, id: \.self) { token in
                    Toggle(token, isOn: Binding(get: { savedTokens.contains(token) }, set: { selected in
                        var next = savedTokens
                        if selected { next.insert(token) } else { next.remove(token) }
                        commit(id, modelName: model.name, tokens: next, directory: directory, keepExtraDraft: true)
                    })).toggleStyle(SettingsToggleStyle()).font(.callout)
                        .accessibilityLabel("\(token) override for \(model.name)")
                }
            }
            Text("Additional capabilities").font(.caption.weight(.semibold))
            TextField("Comma-separated tokens", text: Binding(get: { form.extraDrafts[id] ?? extras }, set: {
                form.extraDrafts[id] = $0
                form.capabilityFeedback[id] = nil
            })).textFieldStyle(.roundedBorder)
                .accessibilityLabel("Additional capabilities for \(model.name)")
                .onSubmit { if dirty { commit(id, modelName: model.name, tokens: proposed, directory: directory) } }
            if dirty {
                HStack {
                    Text("Unsaved").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Undo") { form.extraDrafts[id] = nil }
                    Button("Save tokens") { commit(id, modelName: model.name, tokens: proposed, directory: directory) }
                        .buttonStyle(.borderedProminent)
                }.controlSize(.small)
            }
            if let feedback = form.capabilityFeedback[id] {
                Text(feedback).font(.caption).textSelection(.enabled)
            }
            Divider()
            if model.running {
                Text("Restarting interrupts this model’s current requests. Saving alone leaves it running.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Restore defaults") { commit(id, modelName: model.name, tokens: [], directory: directory) }
                    .disabled(savedTokens.isEmpty && !dirty)
                    .help("Remove this model’s overrides and use the runtime defaults on its next start.")
                Spacer(minLength: 4)
                if model.running {
                    Button("Restart model") { restartModel(id) }.disabled(dirty)
                        .accessibilityLabel("Restart \(model.name)")
                        .help("Stop and restart this model with the saved capabilities.")
                }
            }.controlSize(.small)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

