import Foundation

@main struct InstallerChecks {
    @MainActor static func main() async throws {
        let version = AppVersion(tag: "v2.0.0")!
        let bundle = URL(fileURLWithPath: "/test/Roster.app")
        var installed: [AppVersion] = [], discarded: [URL] = []
        var resume: CheckedContinuation<URL, Never>?
        let slow = AutomaticAppInstaller(prepare: { _ in await withCheckedContinuation { resume = $0 } },
            install: { _, version in installed.append(version) }, discard: { discarded.append($0) })
        slow.consider(version)
        while resume == nil { await Task.yield() }
        slow.consider(nil)
        resume!.resume(returning: bundle)
        await slow.pending?.value
        let cancelledInstall = try await slow.finish(enabled: true)
        precondition(!cancelledInstall && !slow.shouldRestart(enabled: true, idle: true))
        precondition(installed.isEmpty && discarded == [bundle], "A late download survived opt-out")

        for enabled in [false, true] {
            discarded.removeAll()
            let updater = AutomaticAppInstaller(prepare: { _ in bundle }, install: { staged, v in
                precondition(staged == bundle); installed.append(v)
            }, discard: { discarded.append($0) })
            updater.consider(version)
            await updater.pending?.value
            precondition(!updater.shouldRestart(enabled: true, idle: false))
            precondition(!updater.shouldRestart(enabled: false, idle: true))
            precondition(updater.shouldRestart(enabled: true, idle: true))
            precondition(installed.isEmpty, "Installed before quit")
            let replaced = try await updater.finish(enabled: enabled)
            precondition(replaced == enabled && !updater.shouldRestart(enabled: true, idle: true))
            precondition(enabled ? installed == [version] && discarded.isEmpty : installed.isEmpty && discarded == [bundle])
        }
        let newer = AppVersion(tag: "v2.1.0")!
        for duringPrepare in [true, false] {
            let alreadyInstalled = AppUpdateInstall.AlreadyInstalled(version: newer)
            var preparations = 0
            let updater = AutomaticAppInstaller(prepare: { _ in
                preparations += 1
                if duringPrepare { throw alreadyInstalled }
                return bundle
            }, install: { _, _ in throw alreadyInstalled }, discard: { _ in })
            updater.consider(version)
            await updater.pending?.value
            if !duringPrepare {
                let replaced = try await updater.finish(enabled: true)
                precondition(!replaced)
            }
            updater.consider(version)
            await updater.pending?.value
            precondition(updater.status == "Roster 2.1.0 is installed. Quit and reopen the app to use it.")
            precondition(preparations == 1 && !updater.shouldRestart(enabled: true, idle: true))
        }
        let failing = AutomaticAppInstaller(prepare: { _ in bundle }, install: { _, _ in throw CocoaError(.fileWriteUnknown) },
                                           discard: { discarded.append($0) })
        failing.consider(version)
        await failing.pending?.value
        do { _ = try await failing.finish(enabled: true); fatalError("Ignored install failure") } catch is CocoaError { }
        precondition(!failing.shouldRestart(enabled: true, idle: true))
        failing.consider(version)
        await failing.pending?.value
        precondition(failing.shouldRestart(enabled: true, idle: true), "A failed idle install must allow the next check to retry")
        print("Verified idle restart eligibility, install-on-quit, opt-out, failed installation, and retry.")
    }
}
