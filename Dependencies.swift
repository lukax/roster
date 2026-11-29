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
        guard hasChecked, let item = LocalComponent.allCases.first(where: { $0.required && checks[$0]?.state != .ready }) else { return nil }
        let check = result(for: item)
        return "\(item.title): \(check.detail.prefix(while: { !$0.isNewline }))"
    }

    static let restoreAdvice = "Stop your models and quit Local Models. Reinstall the complete app from a trusted offline copy or use ./repair.sh restore /path/to/trusted-recovery.zip. Keep your model weights in place."
    var report: String {
        guard hasChecked else { return "" }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        var lines = ["Local Models \(version) · Local services"]
        for item in LocalComponent.allCases {
            let check = result(for: item)
            lines.append("\(item.title) [\(check.state.rawValue)]: \(check.detail)")
        }
        if !healthy { lines.append(Self.restoreAdvice) }
        return lines.joined(separator: "\n")
    }

    func check() {
        guard !checking else { return }
        checking = true
        ModelActivity.shared.record("Checking local services and offline recovery.")
        let bundle = Bundle.main.bundleURL
        Task {
            checks = await Task.detached(priority: .utility) { Self.inspect(bundle) }.value
            checking = false
            if let blockerSummary {
                ModelActivity.shared.record("\(blockerSummary) See Settings → Local services.", error: true)
            } else {
                let recovery = result(for: .recovery)
                ModelActivity.shared.record(recovery.detail, error: recovery.state == .failed)
            }
            didCheck?()
        }
    }

    private nonisolated static func inspect(_ bundle: URL) -> [LocalComponent: ComponentCheck] {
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

        // Never run bundled code, including the inventory script, to diagnose a broken seal.
        let seal = run("/usr/bin/codesign", ["--verify", "--strict", "--deep", bundle.path])
        guard seal.ok else {
            let detail = seal.output.replacingOccurrences(of: bundle.path, with: bundle.lastPathComponent)
            let skipped = ComponentCheck(state: .notChecked, detail: "Skipped because the app signature could not be verified.")
            var checks = Dictionary(uniqueKeysWithValues: LocalComponent.allCases.map { ($0, skipped) })
            checks[.signature] = ComponentCheck(state: .failed, detail: "The app signature is invalid or the installation is incomplete.\n\(detail)")
            return checks
        }
        var checks: [LocalComponent: ComponentCheck] = [.signature: ComponentCheck(state: .ready, detail: "The signed app and its bundled files passed verification.")]
        let scripts = bundle.appendingPathComponent("Contents/Resources/scripts")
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
        if !valid || inventory.ok != !probes.contains(where: { checks[$0]?.state == .failed }) {
            for item in probes { checks[item] = nil }
        }
        for item in probes where checks[item] == nil {
            checks[item] = ComponentCheck(state: .notChecked, detail: "The bundled check did not return a valid result.")
        }
        guard probes.allSatisfy({ checks[$0]?.state == .ready }) else {
            checks[.recovery] = ComponentCheck(state: .notChecked, detail: "Recovery maintenance was skipped until the required local services pass.")
            return checks
        }
        let installed = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Local Models.app")
        guard bundle.standardizedFileURL.path == installed.standardizedFileURL.path else {
            checks[.recovery] = ComponentCheck(state: .notChecked, detail: "Open ~/Applications/Local Models.app to check and maintain its offline recovery kit.")
            return checks
        }
        let physicalApp = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().appendingPathComponent("Applications/Local Models.app")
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

struct ComponentDetails: View {
    let item: LocalComponent
    @ObservedObject var inventory: ToolInventory
    private static let restoreCommand = "\"$HOME/Library/Application Support/Local Models/Recovery/restore.command\""

    var body: some View {
        let check = inventory.result(for: item)
        Text(verbatim: check.detail).textSelection(.enabled)
        if item == .recovery {
            Text("The offline kit is for reinstalling the app. A missing kit does not prevent models from running.")
            if inventory.hasKit {
                Text("Stop your models and quit Local Models, then run this command in Terminal. Your weights stay in place.")
                Text(verbatim: Self.restoreCommand).font(.caption.monospaced()).textSelection(.enabled)
                Button("Copy restore command") { copy(Self.restoreCommand) }
            } else if inventory.hasChecked {
                Text(ToolInventory.restoreAdvice)
            }
        } else if inventory.hasChecked && check.state != .ready {
            Text(ToolInventory.restoreAdvice)
            Text("If you saved the offline recovery kit, stop running models, quit the app and run its restore command in Terminal.")
            Button("Copy offline restore command") { copy(Self.restoreCommand) }
                .help("Copies the command for the default recovery kit. Nothing is run or downloaded.")
        }
        HStack {
            Button("Check again", action: inventory.check).disabled(inventory.checking)
                .help("Verify the app and its tools locally. If they pass, restore missing offline kit files from the installed app.")
            Button("Copy report") { copy(inventory.report) }.disabled(!inventory.hasChecked)
                .help("Copy local component checks to the clipboard. Nothing is uploaded.")
        }.controlSize(.small)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
