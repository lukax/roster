import AppKit
import ServiceManagement
import SwiftUI

@MainActor struct ReleaseDetails<Version: Comparable & Codable>: View {
    @ObservedObject var updates: ReleaseUpdates<Version>
    let installedLabel: String, latestLabel: String, format: (Version) -> String

    var body: some View {
        let hasUpdate = updates.availableBuild != nil
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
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

struct PreferenceDisclosure: View {
    let title: String, icon: String
    let expanded: Bool
    var value: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary)
                    .padding(.trailing, 4).accessibilityHidden(true)
                Text(title).lineLimit(1).minimumScaleFactor(0.9)
                Spacer(minLength: 0)
                if let value {
                    Text(value).font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                }
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold)).frame(width: 24, height: 20).accessibilityHidden(true)
            }.padding(.vertical, 8).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}

struct PanelTransparencyRow: View {
    private final class Expansion: ObservableObject { @Published var open = false }
    @StateObject private var expansion = Expansion()
    private var transparency = PanelTransparency()
    let revealForSearch: Bool

    init(revealForSearch: Bool = false) {
        self.revealForSearch = revealForSearch
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                PreferenceDisclosure(title: "Panel transparency", icon: "circle.lefthalf.filled",
                                     expanded: expansion.open) {
                    expansion.open.toggle()
                }.help("Customize panel transparency")
                Toggle("Panel transparency", isOn: Binding(get: { transparency.isOn }, set: { transparency.isOn = $0 }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .disabled(transparency.overrideReason != nil)
                    .help("Turn panel transparency on or off without changing the saved level.")
            }.settingsRowHover()
            if let reason = transparency.overrideReason {
                Text("The panel stays solid while \(reason) is on in macOS. Your setting is saved.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 28).padding(.bottom, 8)
            } else if expansion.open && !transparency.isOn {
                Text("Turn on panel transparency to adjust the level.")
                    .font(.caption).foregroundStyle(.secondary).padding(.leading, 28).padding(.bottom, 8)
            }
            if expansion.open {
                Divider().padding(.leading, 28)
                HStack(spacing: 8) {
                    Slider(value: transparency.$percent, in: 1...100, step: 1)
                        .accessibilityLabel("Transparency level")
                        .accessibilityValue("\(Int(transparency.percent))%")
                    Text("\(Int(transparency.percent))%")
                        .monospacedDigit().foregroundStyle(Color.panelDetail).frame(width: 42, alignment: .trailing)
                    Button("Reset") { transparency.percent = PanelTransparency.defaultPercent }
                        .controlSize(.small).disabled(transparency.percent == PanelTransparency.defaultPercent)
                        .help("Reset panel transparency to \(Int(PanelTransparency.defaultPercent))%.")
                }.controlSize(.small).padding(.leading, 28).padding(.vertical, 8)
                    .disabled(!transparency.isOn || transparency.overrideReason != nil)
            }
        }.onChange(of: revealForSearch, initial: true) { _, reveal in
            if reveal { expansion.open = true }
        }
    }
}

enum PreferenceKind { case memory, login, modelCaps }

private enum PreferenceChange {
    case memory(fromMB: UInt64, toMB: UInt64)
    case login(enable: Bool)

}

private final class PreferenceForm: ObservableObject {
    @Published var expanded = false
    @Published var customBudget = false
    @Published var draftGiB = 1.0
    var originalBudgetMB: UInt64?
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
    let revealForSearch: Bool
    @StateObject private var form = PreferenceForm()

    init(kind: PreferenceKind, current: @escaping () -> SettingsStatus, changed: @escaping () -> Void,
         capsDirectory: URL? = nil, model: PanelModel? = nil, revealForSearch: Bool = false,
         restartModel: @escaping (String) -> Void = { _ in }) {
        self.kind = kind
        self.current = current
        self.changed = changed
        self.capsDirectory = capsDirectory
        self.model = model
        self.restartModel = restartModel
        self.revealForSearch = revealForSearch
    }

    private static let gib: UInt64 = 1 << 30
    private static let physical = ProcessInfo.processInfo.physicalMemory
    private static let maximum = (physical - 1) / gib


    var body: some View {
        Group {
            if kind == .memory {
                let status = current()
                let custom = form.expanded ? form.customBudget : (status.wiredMB ?? 0) > 0
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        let label = form.expanded ? (custom ? "Custom" : "Auto") : status.wiredLabel
                        PreferenceDisclosure(title: "GPU memory budget", icon: "memorychip",
                                             expanded: form.expanded, value: status.wiredMB == nil ? nil : label) {
                            form.expanded.toggle()
                            if form.expanded { reset() }
                        }.help("Current GPU memory budget: \(status.wiredLabel)")
                        Toggle("Custom GPU memory budget", isOn: Binding(get: { custom }, set: { enabled in
                            if !form.expanded {
                                loadBudget(status.wiredMB)
                                form.expanded = true
                            }
                            form.message = ""
                            form.customBudget = enabled
                        })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                            .disabled(status.wiredMB == nil)
                            .help("Off lets macOS manage GPU memory. On lets you choose a custom limit.")
                    }.settingsRowHover()
                    if form.expanded {
                        Divider().padding(.leading, 28)
                        memory(status).padding(.leading, 28).padding(.vertical, 8)
                    }
                }.font(.callout)
                    .onChange(of: revealForSearch, initial: true) { _, reveal in
                        if reveal && !form.expanded {
                            form.expanded = true
                            reset()
                        }
                    }
            } else if kind == .login {
                VStack(alignment: .leading, spacing: 4) {
                    let status = current()
                    SettingsSwitchRow("Open at login", icon: "person.crop.circle", isOn: Binding(
                        get: { status.login == "On" },
                        set: { enable in
                            form.loginError = false
                            apply(.login(enable: enable))
                        }
                    ))
                    if form.loginError {
                        Button("Open Login Items in System Settings") { SMAppService.openSystemSettingsLoginItems() }
                            .buttonStyle(.link).padding(.vertical, 8).settingsRowHover()
                        Text(form.message).font(.caption).textSelection(.enabled).padding(.bottom, 8)
                    }
                }
            } else {
                caps()
            }
        }.onAppear(perform: reset).onChange(of: kind) { _, _ in reset() }
    }

    private func reset() {
        if kind == .memory && form.expanded { loadBudget(current().wiredMB) }
        form.message = ""
        form.loginError = false
    }

    private func loadBudget(_ mb: UInt64?) {
        form.originalBudgetMB = mb
        guard let mb else { return }
        form.customBudget = mb > 0
        let initial = mb > 0 ? Double(mb) / 1024 : (RecommendedModels.budgetGiB(wiredMB: 0)?.rounded(.down) ?? 1)
        form.draftGiB = min(max(initial, 1), Double(Self.maximum))
    }

    private func memory(_ status: SettingsStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let previous = form.originalBudgetMB, status.wiredMB != nil {
                let draft = UInt64(form.draftGiB * 1024)
                let target = form.customBudget ? draft : 0
                if form.customBudget || revealForSearch {
                    let label = SettingsStatus.wiredLabel(for: draft)
                    HStack(spacing: 8) {
                        Slider(value: $form.draftGiB, in: 1...Double(Self.maximum), step: 1)
                            .accessibilityLabel("Custom GPU memory budget").accessibilityValue(label)
                            .help("Choose a limit from 1 to \(Self.maximum) GiB.")
                        Text(label).monospacedDigit().fixedSize()
                    }.controlSize(.small).disabled(!form.customBudget)
                }
                if !form.customBudget {
                    Text(revealForSearch ? "Turn on a custom budget to adjust the limit." : "Let macOS manage the GPU memory limit.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield").foregroundStyle(.orange).accessibilityHidden(true)
                    Text("Administrator approval required. This affects all apps.")
                        .font(.caption).foregroundStyle(Color.panelDetail).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Apply") { apply(.memory(fromMB: previous, toMB: target)) }
                        .controlSize(.small).disabled(target == previous)
                }
                if target != previous {
                    Text("Current limit: \(status.wiredLabel)").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Current limit unavailable.").font(.caption).foregroundStyle(.secondary)
            }
            if !form.message.isEmpty { Text(form.message).font(.caption).textSelection(.enabled) }
        }
    }

    private func apply(_ change: PreferenceChange) {
        switch change {
        case let .memory(previous, target):
            let before = current().wiredMB
            guard before == previous else {
                loadBudget(before)
                form.message = "The current GPU limit changed. Review the new value before applying."
                ModelActivity.shared.record(form.message, error: true); return
            }
            ModelActivity.shared.record("Requesting GPU memory budget change.")
            var error: NSDictionary?
            let command = "do shell script \"/usr/sbin/sysctl -w iogpu.wired_limit_mb=\(target)\" with administrator privileges"
            let result = NSAppleScript(source: command)?.executeAndReturnError(&error)
            let actual = current().wiredMB
            loadBudget(actual)
            if result == nil {
                if (error?[NSAppleScript.errorNumber] as? Int) == -128 { form.message = "Change canceled." }
                else { form.message = error?[NSAppleScript.errorMessage] as? String ?? "macOS could not apply the GPU budget." }
                let cancelled = (error?[NSAppleScript.errorNumber] as? Int) == -128
                ModelActivity.shared.record(cancelled ? "GPU budget change cancelled." : "macOS could not apply the GPU budget.", error: !cancelled)
            } else {
                let applied = actual == target
                form.message = applied ? "GPU memory budget updated." : "macOS did not report the requested budget."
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

    private func commit(_ id: String, modelName: String, running: Bool, tokens: Set<String>, directory: URL, keepExtraDraft: Bool = false) {
        do {
            try CapabilityStore.save(id, modelName: modelName, tokens: tokens, directory: directory)
            if !keepExtraDraft { form.extraDrafts[id] = nil }
            form.capabilityFeedback[id] = running
                ? "Applying and restarting…"
                : (tokens.isEmpty ? "Runtime defaults restored for next start." : "Saved for next start.")
            if running { restartModel(id) }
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
                        commit(id, modelName: model.name, running: model.running, tokens: next, directory: directory, keepExtraDraft: true)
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
                .onSubmit { if dirty { commit(id, modelName: model.name, running: model.running, tokens: proposed, directory: directory) } }
            if dirty {
                HStack {
                    Text("Unsaved").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Undo") { form.extraDrafts[id] = nil }
                    Button("Save tokens") { commit(id, modelName: model.name, running: model.running, tokens: proposed, directory: directory) }
                        .buttonStyle(.borderedProminent)
                }.controlSize(.small)
            }
            if let feedback = form.capabilityFeedback[id] {
                Text(feedback).font(.caption).textSelection(.enabled)
            }
            Divider()
            if model.running {
                Text("Changes apply immediately and restart the running model.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Restore defaults") { commit(id, modelName: model.name, running: model.running, tokens: [], directory: directory) }
                    .disabled(savedTokens.isEmpty && !dirty)
                    .help("Remove this model’s overrides and use the runtime defaults.")
                Spacer(minLength: 4)
            }.controlSize(.small)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

