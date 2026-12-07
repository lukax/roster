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
        try await slow.finish(enabled: true)
        precondition(installed.isEmpty && discarded == [bundle], "A late download survived opt-out")

        for enabled in [false, true] {
            discarded.removeAll()
            let updater = AutomaticAppInstaller(prepare: { _ in bundle }, install: { staged, v in
                precondition(staged == bundle); installed.append(v)
            }, discard: { discarded.append($0) })
            updater.consider(version)
            await updater.pending?.value
            precondition(installed.isEmpty, "Installed before quit")
            try await updater.finish(enabled: enabled)
            precondition(enabled ? installed == [version] && discarded.isEmpty : installed.isEmpty && discarded == [bundle])
        }
        print("Verified install-on-quit, staged opt-out, and late download disposal.")
    }
}
