import AppKit
import SwiftUI

@MainActor final class ToolInventory: ObservableObject {
    static let shared = ToolInventory()
    @Published private(set) var report = ""
    @Published private(set) var checking = false
    @Published private(set) var healthy = false
    @Published private(set) var hasKit = false
    @Published private(set) var recoveryStatus = ""
    var didCheck: (() -> Void)?

    func check() {
        guard !checking else { return }
        checking = true
        ModelActivity.shared.record("Checking local dependencies and offline recovery.")
        let bundle = Bundle.main.bundleURL
        let installed = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Local Models.app")
        let maintainKit = bundle.standardizedFileURL.path == installed.standardizedFileURL.path
        Task {
            let result = await Task.detached(priority: .utility) {
                let fm = FileManager.default
                func run(_ program: String, _ arguments: [String]) -> (Bool, String) {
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
                // Never run code from the bundle as part of diagnosing a broken seal.
                guard run("/usr/bin/codesign", ["--verify", "--strict", "--deep", bundle.path]).0 else {
                    return (false, "Installation signature invalid. Restore the complete app from your trusted offline kit.", false, "Automatic repair skipped.")
                }
                let scripts = bundle.appendingPathComponent("Contents/Resources/scripts")
                let (ok, report) = run("/bin/sh", [scripts.appendingPathComponent("tool-inventory.sh").path, bundle.path, "--already-verified"])
                guard ok else { return (false, report, false, "Automatic repair skipped: dependency check failed.") }
                guard maintainKit else {
                    return (true, report, false, "Recovery maintenance runs from ~/Applications/Local Models.app.")
                }
                let physicalApp = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().appendingPathComponent("Applications/Local Models.app")
                let script = scripts.appendingPathComponent("ensure-recovery.sh")
                let helper = bundle.appendingPathComponent("Contents/Helpers/recovery-kit")
                guard installed.resolvingSymlinksInPath().standardizedFileURL.path == physicalApp.standardizedFileURL.path,
                      [script, helper].allSatisfy({ $0.resolvingSymlinksInPath().standardizedFileURL.path == $0.standardizedFileURL.path }) else {
                    return (true, report, false, "Automatic repair refused a linked recovery tool or installation path.")
                }
                let (ready, detail) = run("/bin/sh", [script.path, bundle.path])
                return (true, report, ready, detail)
            }.value
            healthy = result.0; report = result.1; hasKit = result.2; recoveryStatus = result.3
            checking = false
            ModelActivity.shared.record(result.0 ? result.3 : "Dependency check failed. See Settings → Dependencies.", error: !result.0 || (maintainKit && !result.2))
            didCheck?()
        }
    }
}

struct Dependencies: View {
    @ObservedObject private var inventory = ToolInventory.shared
    let models: [PanelModel], settings: SettingsStatus, busy: Bool
    let restart: (String) -> Void, review: (PanelNotice) -> Void
    private static let command = "\"$HOME/Library/Application Support/Local Models/Recovery/restore.command\""
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(inventory.checking ? "Checking installation…" : inventory.healthy ? "Installation verified" : "Check installation", systemImage: inventory.healthy ? "checkmark.circle" : "shippingbox").font(.headline)
                    Spacer()
                    Button("Check again", action: inventory.check).disabled(inventory.checking)
                }
                RepairAssistant(models: models, settings: settings, busy: busy, restart: restart, review: review)
                if !inventory.report.isEmpty { Text(verbatim: inventory.report).font(.callout).textSelection(.enabled) }
                Text("The model server includes its own Llama Chat web interface. Neither requires Homebrew, Node, or a separate web server.").font(.callout).foregroundStyle(.secondary)
                Divider()
                Text("Offline repair").font(.headline)
                Text(verbatim: inventory.recoveryStatus).font(.caption).foregroundStyle(.secondary)
                if inventory.hasKit {
                    Text("Stop your models, quit Local Models, then run this command in Terminal to reinstall the app and its tools. Your weights stay in place.")
                    Text(verbatim: Self.command).font(.caption.monospaced()).textSelection(.enabled)
                    Button("Copy restore command") {
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(Self.command, forType: .string)
                    }
                } else if !inventory.checking {
                    Text("If the app or kit is damaged, stop models and quit the app. Restore from a separate trusted backup with ./repair.sh restore /path/to/recovery.zip.")
                }
            }.font(.callout).padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
