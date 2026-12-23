import AppKit
import SwiftUI

enum LocalComponent: String, CaseIterable {
    case signature, server, package, chat, controls, admission, browser, recovery

    var title: String {
        switch self {
        case .signature: return "App signature"
        case .server: return "llama.cpp server"
        case .package: return "Runtime package"
        case .chat: return "Llama Chat (embedded Web UI)"
        case .controls: return "Model controls"
        case .admission: return "Memory admission helper"
        case .browser: return "Browser continuation"
        case .recovery: return "Offline recovery kit"
        }
    }

    var icon: String {
        switch self {
        case .signature: return "checkmark.shield"
        case .server: return "cpu"
        case .package: return "shippingbox"
        case .chat: return "bubble.left.and.bubble.right"
        case .controls: return "slider.horizontal.3"
        case .admission: return "memorychip"
        case .browser: return "safari"
        case .recovery: return "externaldrive"
        }
    }

    var required: Bool { self != .recovery }
}

struct ComponentCheck {
    enum State: String {
        case ready = "Ready", failed = "Failed", notChecked = "Not checked"
        var color: Color {
            switch self { case .ready: return .green; case .failed: return .red; case .notChecked: return .secondary }
        }
    }
    let state: State
    let detail: String
}

@MainActor final class ToolInventory: ObservableObject {
    static let shared = ToolInventory()
    @Published private var checks = [LocalComponent: ComponentCheck]()
    @Published private(set) var checking = false
    var didCheck: (() -> Void)?

    var hasChecked: Bool { !checking && !checks.isEmpty }
    var healthy: Bool {
        hasChecked && LocalComponent.allCases.allSatisfy { !$0.required || checks[$0]?.state == .ready }
    }
    var hasKit: Bool { hasChecked && checks[.recovery]?.state == .ready }

    func result(for component: LocalComponent) -> ComponentCheck {
        guard !checking else { return ComponentCheck(state: .notChecked, detail: "The local check is running.") }
        return checks[component] ?? ComponentCheck(state: .notChecked, detail: "The local check hasn’t run yet.")
    }

    var blockerSummary: String? {
        guard hasChecked else { return nil }
        // Lead with what needs replacing, not just codesign's generic failure.
        let failedFile = LocalComponent.allCases.first { $0.required && $0 != .signature && checks[$0]?.state == .failed }
        guard let item = failedFile ?? LocalComponent.allCases.first(where: { $0.required && checks[$0]?.state != .ready }) else { return nil }
        return "\(item.title): \(result(for: item).detail.prefix(while: { !$0.isNewline }))"
    }

    static let restoreAdvice = "Stop your models and quit Roster before replacing the app. For /Applications/Roster.app, reinstall the whole app from a trusted Roster disk image. To restore ~/Applications/Roster.app offline, run ./repair.sh restore /path/to/trusted-recovery.zip from a trusted Roster checkout. Neither method requires removing your model weights."
    var report: String {
        guard hasChecked else { return "" }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        var lines = ["Roster \(version) · Local services"]
        for item in LocalComponent.allCases {
            let check = result(for: item)
            lines.append("\(item.title) [\(check.state.rawValue)]: \(check.detail)")
        }
        if !healthy { lines.append(Self.restoreAdvice) }
        return lines.joined(separator: "\n")
    }

    func check() {
        runCheck(settleOnSignatureFailure: false)
    }

    func recheckAfterBundleChange() {
        runCheck(settleOnSignatureFailure: true)
    }

    private func runCheck(settleOnSignatureFailure: Bool) {
        guard !checking else { return }
        checking = true
        ModelActivity.shared.record("Checking local services and offline recovery.")
        let bundle = Bundle.main.bundleURL
        Task {
            var inspected = await Task.detached(priority: .utility) { Self.inspect(bundle) }.value
            if settleOnSignatureFailure, inspected[.signature]?.state == .failed {
                try? await Task.sleep(for: .milliseconds(1000))
                inspected = await Task.detached(priority: .utility) { Self.inspect(bundle) }.value
            }
            checks = inspected
            checking = false
            if let blockerSummary {
                ModelActivity.shared.record("\(blockerSummary) See Settings → Local services.", error: true)
            } else {
                ModelActivity.shared.clearDependencyVerificationError()
                let recovery = result(for: .recovery)
                ModelActivity.shared.record(recovery.detail, error: recovery.state == .failed)
            }
            didCheck?()
        }
    }

    nonisolated static func inspect(_ bundle: URL) -> [LocalComponent: ComponentCheck] {
        let fm = FileManager.default
        func run(_ program: String, _ arguments: [String]) -> (ok: Bool, output: String) {
            let task = Process(), output = Pipe()
            task.executableURL = URL(fileURLWithPath: program)
            task.arguments = arguments
            task.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": fm.homeDirectoryForCurrentUser.path, "LC_ALL": "C"]
            task.standardOutput = output; task.standardError = output
            task.standardInput = FileHandle.nullDevice
            do { try task.run() } catch { return (false, error.localizedDescription) }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return (task.terminationStatus == 0, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let contents = bundle.resolvingSymlinksInPath().appendingPathComponent("Contents")
        func fileProblem(_ path: String, executable: Bool = false) -> String? {
            let url = contents.appendingPathComponent(path)
            guard url.resolvingSymlinksInPath().path == url.path else { return "\(path) is a link or is inside a linked directory." }
            guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return "\(path) is missing or inaccessible." }
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let size = attrs[.size] as? NSNumber, size.uint64Value > 0,
                  fm.isReadableFile(atPath: url.path) else { return "\(path) is not a readable, nonempty file." }
            if executable && !fm.isExecutableFile(atPath: url.path) { return "\(path) is not executable." }
            return nil
        }

        // Never run bundled code, including the inventory script, to diagnose a broken seal.
        let seal = run("/usr/bin/codesign", ["--verify", "--strict", "--deep", "--verbose=1", bundle.path])
        guard seal.ok else {
            let detail = seal.output.replacingOccurrences(of: bundle.path, with: bundle.lastPathComponent)
            let skipped = ComponentCheck(state: .notChecked, detail: "Not verified. No bundled tools were run because the app signature check failed.")
            var checks = Dictionary(uniqueKeysWithValues: LocalComponent.allCases.map { ($0, skipped) })
            checks[.signature] = ComponentCheck(state: .failed, detail: "The app signature is invalid or the installation is incomplete. Reinstall the complete app from a trusted copy.\n\(detail)")
            func diagnose(_ component: LocalComponent, files: [String] = [], executables: [String] = []) {
                let problems = executables.compactMap { fileProblem($0, executable: true) } + files.compactMap { fileProblem($0) }
                if !problems.isEmpty { checks[component] = ComponentCheck(state: .failed, detail: problems.joined(separator: "\n")) }
            }
            // Baseline images in packaging/runtime.sh, independent of the suspect bundle's manifest.
            // Optional backend and host-specific libraries are covered by the seal diagnostic.
            let libraries = ["libllama-server-impl", "libllama-common.1", "libmtmd.1", "libllama.1", "libggml.1",
                             "libggml-base.1", "libggml-cpu.1", "libggml-blas.1", "libggml-metal.1"]
            diagnose(.server, files: libraries.map { "Helpers/\($0).dylib" }, executables: ["Helpers/llama-server"])
            diagnose(.package, files: ["Resources/runtime-kind"])
            diagnose(.chat, files: ["Resources/tool-versions.plist"])
            diagnose(.controls, files: ["Resources/scripts/tool-inventory.sh"],
                     executables: ["MacOS/LocalModels", "Resources/scripts/models.sh", "Resources/scripts/deepseek/run.sh"])
            diagnose(.admission, executables: ["Helpers/model-admission"])
            diagnose(.browser, files: ["Resources/WebChat.html"])
            diagnose(.recovery, files: ["Resources/scripts/ensure-recovery.sh", "Resources/RecoveryKit/install.sh",
                                        "Resources/RecoveryKit/restore.command", "Resources/RecoveryKit/packaging/runtime.sh"],
                     executables: ["Helpers/recovery-kit"])
            return checks
        }
        var checks: [LocalComponent: ComponentCheck] = [.signature: ComponentCheck(state: .ready, detail: "The signed app and its bundled files passed verification.")]
        let scripts = bundle.appendingPathComponent("Contents/Resources/scripts")
        if let problem = fileProblem("Resources/scripts/tool-inventory.sh") ?? fileProblem("Resources/RecoveryKit/packaging/runtime.sh") {
            checks[.controls] = ComponentCheck(state: .failed, detail: problem)
            for item in LocalComponent.allCases where checks[item] == nil {
                checks[item] = ComponentCheck(state: .notChecked, detail: "Skipped because the bundled inventory script is unavailable.")
            }
            return checks
        }
        let inventory = run("/bin/sh", [scripts.appendingPathComponent("tool-inventory.sh").path, bundle.path, "--verified-records"])
        let probes = LocalComponent.allCases.filter { $0 != .signature && $0 != .recovery }
        var valid = true
        for line in inventory.output.split(separator: "\n") {
            let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3, let component = LocalComponent(rawValue: String(fields[0])),
                  probes.contains(component), checks[component] == nil, !fields[2].isEmpty,
                  fields[1] == "ready" || fields[1] == "failed" else { valid = false; break }
            checks[component] = ComponentCheck(state: fields[1] == "ready" ? .ready : .failed, detail: String(fields[2]))
        }
        if !valid || probes.contains(where: { checks[$0] == nil }) ||
            inventory.ok != !probes.contains(where: { checks[$0]?.state == .failed }) {
            let invalid = ComponentCheck(state: .failed, detail: "The bundled inventory script returned an incomplete or invalid report. Reinstall the complete app from a trusted copy.")
            for item in probes { checks[item] = nil }
            checks[.controls] = invalid
        }
        for item in probes where checks[item] == nil {
            checks[item] = ComponentCheck(state: .notChecked, detail: "The bundled check did not return a valid result.")
        }
        guard probes.allSatisfy({ checks[$0]?.state == .ready }) else {
            checks[.recovery] = ComponentCheck(state: .notChecked, detail: "Recovery maintenance was skipped until the required local services pass.")
            return checks
        }
        let installed = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Roster.app")
        guard bundle.standardizedFileURL.path == installed.standardizedFileURL.path else {
            checks[.recovery] = ComponentCheck(state: .notChecked, detail: "Only the installation in ~/Applications/Roster.app maintains an offline recovery kit. For an app installed in /Applications, keep a trusted Roster disk image for reinstallation.")
            return checks
        }
        let physicalApp = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().appendingPathComponent("Applications/Roster.app")
        let script = scripts.appendingPathComponent("ensure-recovery.sh")
        let helper = bundle.appendingPathComponent("Contents/Helpers/recovery-kit")
        guard installed.resolvingSymlinksInPath().standardizedFileURL.path == physicalApp.standardizedFileURL.path,
              [script, helper].allSatisfy({ $0.resolvingSymlinksInPath().standardizedFileURL.path == $0.standardizedFileURL.path }) else {
            checks[.recovery] = ComponentCheck(state: .failed, detail: "Automatic repair refused a linked recovery tool or installation path.")
            return checks
        }
        let kit = run("/bin/sh", [script.path, bundle.path])
        checks[.recovery] = ComponentCheck(state: kit.ok ? .ready : .failed, detail: kit.output.isEmpty ? "The recovery helper returned no details." : kit.output)
        return checks
    }
}

struct ComponentActions: View {
    let item: LocalComponent
    @ObservedObject var inventory: ToolInventory

    var body: some View {
        ComponentCheckButtons(inventory: inventory)
        if inventory.result(for: item).state == .failed || (item == .recovery && inventory.hasKit) {
            Divider()
            ComponentRecoveryButton(hasKit: inventory.hasKit && item == .recovery)
        }
    }
}

struct ComponentCheckButtons: View {
    @ObservedObject var inventory: ToolInventory

    var body: some View {
        Button("Check again", action: inventory.check)
            .disabled(inventory.checking).help("Refresh all local component checks.")
        Button("Copy report") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(inventory.report, forType: .string)
        }.disabled(!inventory.hasChecked).help("Copy the latest local component report.")
    }
}

struct ComponentRecoveryButton: View {
    let hasKit: Bool
    private static let restoreCommand = "\"$HOME/Library/Application Support/Local Models/Recovery/restore.command\""

    var body: some View {
        Button(hasKit ? "Copy offline restore command" : "Copy reinstall instructions") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(hasKit ? Self.restoreCommand : ToolInventory.restoreAdvice, forType: .string)
        }.help("Stop your models and quit Roster before replacing the app. Your weights stay in place.")
    }
}
