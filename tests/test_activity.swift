import Foundation

@main struct ActivityCheck {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = fm.homeDirectoryForCurrentUser.appendingPathComponent("activity-check-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("log/activity.json")
        let first = ModelActivity(file: file)
        first.record("Start requested.\nPRIVATE_SUFFIX", model: "Test model\u{2028}PRIVATE_SUFFIX")
        first.record("Start failed.", model: "Test model", error: true)
        let failure = first.pendingError!
        await first.flush()
        precondition(first.storageIssue == nil && first.entries.first?.message == "Start requested.", "First save: \(String(describing: first.storageIssue)), \(first.entries.map(\.message))")
        let saved = try Data(contentsOf: file)
        precondition(saved.range(of: Data("PRIVATE_SUFFIX".utf8)) == nil)
        let attributes = try fm.attributesOfItem(atPath: file.path)
        precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        // Events may arrive before the asynchronous restore has delivered its snapshot.
        let launch = ModelActivity(file: file)
        launch.record("Ready.")
        await launch.flush()
        precondition(launch.entries.map(\.message) == ["Start requested.", "Start failed.", "Ready."])
        precondition(launch.pendingError == failure && launch.visibleError == failure.summary)
        for i in 0...ModelActivity.capacity { launch.record("Status \(i).") }
        await launch.flush()
        let bounded = ModelActivity(file: file)
        await bounded.flush()
        precondition(bounded.entries.count == ModelActivity.capacity && bounded.entries.first?.message == "Status 1.")
        precondition(bounded.entries == launch.entries && bounded.pendingError == failure)
        bounded.acknowledgeError()
        bounded.record("Download failed.", error: true)
        bounded.record("Stopped.")
        bounded.acknowledgeError()
        await bounded.flush()
        let acknowledged = ModelActivity(file: file)
        await acknowledged.flush()
        precondition(acknowledged.pendingError == nil && acknowledged.entries == bounded.entries)
        precondition(acknowledged.entries.dropLast().last?.kind == .failure)

        // An unreadable store is reported, never overwritten by queued activity;
        // restoring the original file and retrying merges the in-memory suffix.
        let healthy = try Data(contentsOf: file)
        let damaged = Data("no saved snapshot".utf8)
        try damaged.write(to: file)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let recovering = ModelActivity(file: file)
        recovering.record("Retry requested.")
        await recovering.flush()
        precondition(recovering.storageIssue == .read && recovering.visibleError != nil)
        let untouched = try Data(contentsOf: file)
        precondition(untouched == damaged)
        recovering.acknowledgeVisibleError()
        precondition(recovering.storageIssue == .read && recovering.visibleError == nil)
        try healthy.write(to: file)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        recovering.retryStorage()
        await recovering.flush()
        precondition(recovering.storageIssue == nil && recovering.entries.dropLast() == acknowledged.entries.dropFirst())
        precondition(recovering.entries.last?.message == "Retry requested.")

        // Force rename failure without relying on chmod or the user's privileges.
        try fm.removeItem(at: file)
        try fm.createDirectory(at: file, withIntermediateDirectories: false)
        recovering.record("Server stopped.")
        await recovering.flush()
        precondition(recovering.storageIssue == .write && recovering.visibleError != nil)
        try fm.removeItem(at: file)
        recovering.retryStorage()
        await recovering.flush()
        let repaired = ModelActivity(file: file)
        await repaired.flush()
        precondition(recovering.storageIssue == nil && repaired.entries == recovering.entries)
        precondition(repaired.entries.last?.message == "Server stopped.")

        // Transient status-verification errors clear automatically once the model is verified healthy.
        repaired.record("Could not verify server status.", model: "stories260K", error: true)
        await repaired.flush()
        precondition(repaired.pendingError?.model == "stories260K")
        let reopened = ModelActivity(file: file)
        reopened.clearStatusVerificationError(for: "stories260K")
        await reopened.flush()
        precondition(reopened.pendingError == nil)
        reopened.record("Start failed.", model: "stories260K", error: true)
        reopened.clearStatusVerificationError(for: "stories260K")
        precondition(reopened.pendingError?.message == "Start failed.")

        // Transient dependency/signature verification errors clear automatically once local services pass.
        reopened.record("App signature: The app signature is invalid or the installation is incomplete. See Settings → Local services.", error: true)
        await reopened.flush()
        precondition(reopened.pendingError?.message.hasSuffix(" See Settings → Local services.") == true)
        let afterRecovery = ModelActivity(file: file)
        afterRecovery.clearDependencyVerificationError()
        await afterRecovery.flush()
        precondition(afterRecovery.pendingError == nil)
        afterRecovery.record("Start failed.", error: true)
        afterRecovery.clearDependencyVerificationError()
        precondition(afterRecovery.pendingError?.message == "Start failed.")
        print("Activity journal: order, bounded retention, sticky errors, private persistence and recovery verified.")
    }
}
