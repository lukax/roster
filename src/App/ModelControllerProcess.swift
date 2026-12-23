import Foundation

func control(_ verb: String, _ model: LocalModel? = nil, argument: String? = nil, input: FileHandle = .nullDevice) -> (Bool, String) {
    let task = Process(), pipe = Pipe()
    task.executableURL = Bundle.main.resourceURL?.appendingPathComponent("scripts/models.sh")
    #if PANEL_TEST
    // A restarted launchd worker must outlive the disposable panel test bundle.
    if let app = ProcessInfo.processInfo.environment["PANEL_TEST_LIVE_CONTROLLER"] {
        task.executableURL = URL(fileURLWithPath: app).appendingPathComponent("Contents/Resources/scripts/models.sh")
    }
    #endif
    task.arguments = (model.map { [verb, $0.id] } ?? [verb]) + (argument.map { [$0] } ?? [])
    task.environment = ProcessInfo.processInfo.environment.merging(["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]) { _, new in new }
    task.standardInput = input; task.standardOutput = pipe
    // Only controller stdout is suitable for a shareable report. System tools can
    // put private paths and environment-specific diagnostics on stderr.
    task.standardError = FileHandle.standardError
    do { try task.run() } catch { return (false, "Could not run the model controller (error \((error as NSError).code)).") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile(); task.waitUntilExit()
    let ok = task.terminationStatus == 0
    let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return (ok, !ok && text.isEmpty ? "Model controller exited with status \(task.terminationStatus)." : text)
}
