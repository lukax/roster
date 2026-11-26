import AppKit
import Metal
import ServiceManagement
import SwiftUI

enum PreferenceKind { case memory, login }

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
    @Published var draft = ""
    @Published var review: PreferenceChange?
    @Published var message = ""
    @Published var loginError = false
}

@MainActor
struct PanelPreferences: View {
    let kind: PreferenceKind
    let current: () -> SettingsStatus
    let changed: () -> Void
    @StateObject private var form = PreferenceForm()

    init(kind: PreferenceKind, current: @escaping () -> SettingsStatus, changed: @escaping () -> Void) {
        self.kind = kind
        self.current = current
        self.changed = changed
    }

    private static let gib: UInt64 = 1 << 30
    private static let physical = ProcessInfo.processInfo.physicalMemory
    private static let maximum = (physical - 1) / gib
    private static let recommended = MTLCreateSystemDefaultDevice().map { memoryLabel($0.recommendedMaxWorkingSetSize) } ?? "Unavailable"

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
        let mb = current().wiredMB
        form.draft = mb.flatMap { $0 % 1024 == 0 ? String($0 / 1024) : nil } ?? ""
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
        Divider()
        Text("Leave memory for other apps. A custom budget lasts until reboot.").foregroundStyle(.secondary)
        if form.review == nil {
            TextField("Budget in whole GiB", text: $form.draft).textFieldStyle(.roundedBorder)
                .onSubmit { reviewMemory() }
                .onChange(of: form.draft) { _, _ in form.message = "" }
            Text("Enter 0 for macOS automatic, or 1–\(Self.maximum) GiB.").font(.caption).foregroundStyle(.secondary)
            if status.wiredMB == nil { Text("Cannot read this Mac’s wired GPU limit.").font(.callout) }
            Button("Review change…", action: reviewMemory).disabled(status.wiredMB == nil)
        }
    }

    private func reviewMemory() {
        guard let mb = current().wiredMB else { form.message = "Cannot read the current limit."; return }
        guard let gib = UInt64(form.draft.trimmingCharacters(in: .whitespacesAndNewlines)), gib <= Self.maximum else {
            form.message = "Enter a whole number from 0 through \(Self.maximum)."; return
        }
        guard gib * 1024 != mb else { form.message = "The budget is already set to that value."; return }
        form.message = ""
        form.review = .memory(fromMB: mb, toGiB: gib)
    }

    @ViewBuilder private func login(_ status: SettingsStatus) -> some View {
        Label("Open at login", systemImage: "person.crop.circle").font(.title2.bold())
        LabeledContent("Current setting", value: status.login)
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

    private func apply(_ change: PreferenceChange) {
        form.review = nil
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
                form.message = current().wiredMB == target ? "GPU budget updated." : "macOS did not report the requested budget."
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
}
