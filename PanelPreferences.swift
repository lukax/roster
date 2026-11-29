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

    var actionTitle: String {
        switch self {
        case .memory: return "Apply budget…"
        case .login(let enable): return enable ? "Enable at login" : "Disable at login"
        }
    }
}

private final class PreferenceForm: ObservableObject {
    @Published var draft = 0.0
    @Published var expanded = false
    @Published var review: PreferenceChange?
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

    @MainActor static func save(_ id: String, tokens: Set<String>, directory: URL) throws {
        do {
            try write(id, tokens: tokens, directory: directory)
            ModelActivity.shared.record("Saved capability settings for next start.", model: id)
        } catch {
            ModelActivity.shared.record("Could not save capability settings.", model: id, error: true)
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
struct ChatActionsMenu<Actions: View>: View {
    let chat: ChatSession
    let directory: URL
    let manage: () -> Void
    @ViewBuilder let actions: () -> Actions
    private final class Selection: ObservableObject {
        @Published var reported = "Reading…"
        @Published var overrides: Set<String>?
        @Published var error: String?
    }
    @StateObject private var selection = Selection()

    var body: some View {
        Menu {
            actions()
            Menu("Model capabilities") { capabilities }
        } label: { Image(systemName: "ellipsis") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .frame(width: 26, height: 24).contentShape(Rectangle())
        .help("More chat actions").accessibilityLabel("More chat actions")
        .task {
            if CapabilityStore.supportsOverrides {
                do { selection.overrides = CapabilityStore.tokens(try CapabilityStore.read(chat.modelID, directory: directory)) }
                catch { selection.error = error.localizedDescription }
            }
            do {
                let live = try await chat.advertisedCapabilities()
                selection.reported = live.isEmpty ? "None advertised" : live.joined(separator: ", ")
            } catch { selection.reported = "Unavailable" }
        }
    }

    @ViewBuilder private var capabilities: some View {
            Text("Reported now: \(selection.reported)")
            if !CapabilityStore.supportsOverrides {
                Text("This runtime uses its own defaults.")
            } else if let overrides = selection.overrides {
                Section("Advertise on next start") {
                    Button { save([]) } label: {
                        if overrides.isEmpty { Label("Runtime defaults", systemImage: "checkmark") }
                        else { Text("Runtime defaults") }
                    }
                    ForEach(CapabilityStore.standard + overrides.subtracting(CapabilityStore.standard).sorted(), id: \.self) { token in
                        Toggle(token, isOn: Binding(get: { overrides.contains(token) }, set: { on in
                            var next = overrides
                            if on { next.insert(token) } else { next.remove(token) }
                            save(next)
                        }))
                    }
                }
            }
            if let error = selection.error { Text(error) }
            Divider()
            Button("Manage model capabilities…", action: manage)
    }

    private func save(_ tokens: Set<String>) {
        do {
            try CapabilityStore.save(chat.modelID, tokens: tokens, directory: directory)
            selection.overrides = tokens
            selection.error = nil
        } catch { selection.error = error.localizedDescription }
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
    private static let metalRecommendation = MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize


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
                            Image(systemName: "memorychip").foregroundStyle(.secondary)
                            Text("GPU memory budget")
                            Spacer()
                            Text(status.wiredLabel).foregroundStyle(.secondary).monospacedDigit()
                            Image(systemName: form.expanded ? "chevron.up" : "chevron.down").font(.caption)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityValue(form.expanded ? "Expanded" : "Collapsed")
                    if form.expanded { Divider(); controls(status) }
                }.font(.callout).padding(10).rowSurface()
            } else {
                TimelineView(.periodic(from: .now, by: 3)) { _ in
                    ScrollView { controls(current()).padding(16) }
                }
            }
        }.onAppear(perform: reset).onChange(of: kind) { _, _ in reset() }
    }

    private func controls(_ status: SettingsStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch kind {
            case .memory: memory(status)
            case .login: login(status)
            case .caps: caps()
            }
            if let change = form.review {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Review change").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(change.question).font(.headline).accessibilityAddTraits(.isHeader)
                    if case .memory = change {
                        Label("macOS will ask an administrator to approve this change.", systemImage: "lock")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("Cancel") { form.review = nil }
                        Button(change.actionTitle) { apply(change) }.buttonStyle(.borderedProminent)
                    }
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading).rowSurface()
            }
            if !form.message.isEmpty { Text(form.message).font(.callout).textSelection(.enabled) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reset() {
        if kind == .memory { form.draft = current().wiredMB.map { Double($0) / 1024 } ?? 0 }
        form.review = nil
        form.message = ""
        form.loginError = false
    }

    @ViewBuilder private func memory(_ status: SettingsStatus) -> some View {
        if form.review == nil {
            let gib = Int(form.draft.rounded())
            let label = gib == 0 ? "Automatic (macOS)" : "\(gib) GiB"
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("Proposed budget", value: label).font(.headline).monospacedDigit()
                Slider(value: $form.draft, in: 0...Double(max(Self.maximum, 1)), step: 1)
                    .simultaneousGesture(TapGesture(count: 2).onEnded { form.draft = 0 })
                    .help("Double-click to select Automatic (macOS).")
                    .disabled(Self.maximum == 0 || status.wiredMB == nil)
                    .accessibilityLabel("Proposed GPU memory budget")
                    .accessibilityValue(label)
                    .onChange(of: form.draft) { _, _ in form.message = "" }
                MemoryRangeMarks(maximum: Double(Self.maximum),
                                 current: status.wiredMB.map { Double($0) / 1024 },
                                 recommended: Self.metalRecommendation.map { Double($0) / Double(Self.gib) })
                    .accessibilityHidden(true)
                Text("Double-click for Auto. Custom limits reset on reboot.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if status.wiredMB == nil {
                Label("The current wired limit could not be read. No change can be applied.", systemImage: "exclamationmark.triangle")
                    .font(.callout)
            } else {
                let unchanged = status.wiredMB == UInt64(gib) * 1024
                HStack {
                    Button("Review budget…", action: reviewMemory)
                        .buttonStyle(.borderedProminent).disabled(unchanged)
                        .help("Review the proposed limit before macOS asks for administrator approval.")
                    Button("Use Automatic") { form.draft = 0 }
                        .disabled(gib == 0)
                }
            }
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
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent("Current setting") {
                Text(verbatim: status.login).font(.callout.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3).pillSurface()
            }.font(.headline)
            Text("Open the menu bar app when you sign in to this Mac. The separate auto-start preference controls whether a model starts.")
                .font(.callout).foregroundStyle(.secondary)
        }.padding(12).rowSurface()
        if form.review == nil {
            switch status.login {
            case "On", "Off":
                Button(status.login == "On" ? "Turn off at login…" : "Turn on at login…") {
                    form.message = ""; form.loginError = false
                    form.review = .login(enable: status.login == "Off")
                }.buttonStyle(.borderedProminent)
            case "Needs approval":
                Label("Approval required", systemImage: "lock").font(.headline)
                Text("Allow Local Models in Login Items to finish enabling it.").font(.callout).foregroundStyle(.secondary)
            default: Text("macOS could not find this app’s login item.").font(.callout)
            }
        }
        if status.login == "Needs approval" || form.loginError {
            Button("Open Login Items in System Settings") { SMAppService.openSystemSettingsLoginItems() }.buttonStyle(.link)
        }
    }

    private func apply(_ change: PreferenceChange) {
        form.review = nil
        switch change {
        case let .memory(previous, gib):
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

    private static let standardTokens = Set(CapabilityStore.standard)

    private func caps() -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !CapabilityStore.supportsOverrides {
                Text("This bundled runtime reports its own defaults. Saved overrides are preserved but aren’t applied.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let directory = capsDirectory {
                Text("Choose what each model reports to API clients. Overrides replace the runtime defaults; they don’t add features. Changes apply the next time the model starts.")
                    .font(.callout).foregroundStyle(.secondary)
                let models = library()
                if models.isEmpty {
                    Label("No models to configure", systemImage: "shippingbox").font(.headline)
                    Text("Models appear here when they’re available in the library.").font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(models, id: \.id) { model in
                        capsRow(model, directory: directory)
                    }
                }
            } else {
                Text("Capabilities are unavailable in this build.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func commit(_ id: String, tokens: Set<String>, directory: URL, keepExtraDraft: Bool = false) {
        do {
            try CapabilityStore.save(id, tokens: tokens, directory: directory)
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
                Text(model.name).font(.headline)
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
            HStack(alignment: .firstTextBaseline) {
                Text(model.name).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                Text(model.running ? "Running" : "Not running").font(.caption.weight(.medium))
                    .padding(.horizontal, 8).padding(.vertical, 3).pillSurface().fixedSize()
            }
            Text(saved.isEmpty ? "Next start: runtime defaults" : "Next start: \(saved)")
                .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            Text("Standard overrides · saves on selection").font(.caption.weight(.semibold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(CapabilityStore.standard, id: \.self) { token in
                    Toggle(token, isOn: Binding(get: { savedTokens.contains(token) }, set: { selected in
                        var next = savedTokens
                        if selected { next.insert(token) } else { next.remove(token) }
                        commit(id, tokens: next, directory: directory, keepExtraDraft: true)
                    })).toggleStyle(.checkbox).font(.callout)
                        .accessibilityLabel("\(token) override for \(model.name)")
                }
            }
            Text("Additional capabilities").font(.caption.weight(.semibold))
            TextField("Comma-separated tokens", text: Binding(get: { form.extraDrafts[id] ?? extras }, set: {
                form.extraDrafts[id] = $0
                form.capabilityFeedback[id] = nil
            })).textFieldStyle(.roundedBorder)
                .accessibilityLabel("Additional capabilities for \(model.name)")
                .onSubmit { if dirty { commit(id, tokens: proposed, directory: directory) } }
            if dirty {
                HStack {
                    Text("Unsaved").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Undo") { form.extraDrafts[id] = nil }
                    Button("Save tokens") { commit(id, tokens: proposed, directory: directory) }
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
                Button("Restore defaults") { commit(id, tokens: [], directory: directory) }
                    .disabled(savedTokens.isEmpty && !dirty)
                    .help("Remove this model’s overrides and use the runtime defaults on its next start.")
                Spacer(minLength: 4)
                if model.running {
                    Button("Restart model") { restartModel(id) }.disabled(dirty)
                        .accessibilityLabel("Restart \(model.name)")
                        .help("Stop and restart this model with the saved capabilities.")
                }
            }.controlSize(.small)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading).rowSurface()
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
