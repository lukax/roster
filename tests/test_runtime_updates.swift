import Foundation

@main enum RuntimeUpdateChecks {
    @MainActor static func main() async {
        precondition(RuntimeRelease.build("b12977\r\n") == 12977)
        for value in ["", "12977", "b", "b0", "b-1", "b+1", "b01", "b1.2", "b1\nb2", "b１２", "b999999999999999999999999", "<html>not found</html>"] {
            precondition(RuntimeRelease.build(value) == nil, value)
        }
        precondition(RuntimeRelease.bundledBuild(marker: "upstream b123\n") == 123)
        for marker in ["b123", "upstream /path/b123", "patched unknown b999"] {
            precondition(RuntimeRelease.bundledBuild(marker: marker) == nil)
        }
        try! RuntimeRelease.validate(status: 200)
        for (status, reason) in [(404, RuntimeRelease.Failure.missing), (204, .unavailable), (302, .unavailable), (500, .unavailable)] {
            do { try RuntimeRelease.validate(status: status); fatalError("Accepted HTTP \(status)") }
            catch { precondition(error as? RuntimeRelease.Failure == reason) }
        }
        let asset = "github.com/ggml-org/llama.cpp/releases/download/v1.1.1/nightly-tag.txt"
        for valid in ["https://" + asset, "https://release-assets.githubusercontent.com/github-production-release-asset/123/example?sig=abc"] {
            precondition(RuntimeRelease.permittedRedirect(URL(string: valid)!))
        }
        for bad in ["http://" + asset, "https://user@" + asset, "https://" + asset + ".exe", "https://example.org/" + asset,
                    "https://github.com/other/repo/releases/download/v1/nightly-tag.txt", "https://release-assets.githubusercontent.com/other"] {
            precondition(!RuntimeRelease.permittedRedirect(URL(string: bad)!))
        }

        let suite = "roster.test.runtime-updates.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var clock = Date(timeIntervalSince1970: 1_800_000_000), calls = 0
        var reply: Result<Int, RuntimeRelease.Failure> = .success(120)
        var alerts: [Int] = []
        func checker(installed: Int?) -> RuntimeUpdates {
            let updates = RuntimeUpdates(installed: installed, defaults: defaults, now: { clock }, fetch: {
                calls += 1
                return try reply.get()
            })
            updates.onAvailable = { alerts.append($0) }
            return updates
        }
        let old = checker(installed: 99)
        old.scheduleAutomaticCheck()
        guard old.automatic, let automatic = old.currentCheck else { fatalError("Automatic checks should start by default") }
        let manual = old.checkNow()
        old.scheduleAutomaticCheck()
        await automatic.value
        await manual.value
        precondition(calls == 1 && old.status == "A newer runtime is available.", "Concurrent actions must share one request")
        let verified = old.result.verified
        precondition(old.result.latest == 120 && verified == clock)
        precondition(alerts == [120])
        await checker(installed: 99).checkNow().value
        precondition(alerts == [120], "A previously announced build must not alert again after relaunch")

        clock.addTimeInterval(86_399)
        let updated = checker(installed: 120)
        updated.scheduleAutomaticCheck()
        precondition(updated.automatic && updated.currentCheck == nil && updated.status == "Up to date at last check.", "Relaunch must use this bundle, not the previous comparison")
        precondition(checker(installed: 121).status == "Installed build is ahead of stable.")
        precondition(checker(installed: nil).status == "Installed build unknown.")
        clock.addTimeInterval(1)
        reply = .failure(.offline)
        updated.scheduleAutomaticCheck()
        guard let due = updated.currentCheck else { fatalError("Daily check was skipped") }
        await due.value
        precondition(calls == 3 && updated.result.latest == 120 && updated.result.verified == verified)
        precondition(updated.result.failure == .offline && updated.status != "Up to date at last check.")
        let relaunched = checker(installed: 120)
        relaunched.scheduleAutomaticCheck()
        precondition(relaunched.currentCheck == nil && relaunched.result.failure == .offline, "Offline attempts should throttle across launches")
        for reason in [RuntimeRelease.Failure.timeout, .missing, .malformed] {
            reply = .failure(reason)
            await relaunched.checkNow().value
            precondition(relaunched.result.failure == reason && relaunched.result.verified == verified)
        }
        defaults.set(false, forKey: AutoUpdates.key)
        relaunched.scheduleAutomaticCheck()
        clock.addTimeInterval(86_450)
        let optedOut = checker(installed: 120)
        optedOut.scheduleAutomaticCheck()
        precondition(!optedOut.automatic && optedOut.currentCheck == nil)
        reply = .success(130)
        await optedOut.checkNow().value
        precondition(optedOut.result.latest == 130 && optedOut.result.failure == nil && optedOut.result.verified == clock)
        precondition(!optedOut.automatic && calls == 7 && alerts == [120, 130], "Manual checks must report new builds without enabling daily checks")
        await checkAppAndMigration()
        print("Verified shared automatic checks, opt-out migration, independent manual checks and release alerts.")
    }

    @MainActor static func checkAppAndMigration() async {
        let suite = "roster.test.app-updates.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let installed = AppVersion(installed: "1.2.0")!, next = AppVersion(installed: "1.10.0")!
        let subsequent = AppVersion(installed: "2.0.0")!
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        var reply: Result<AppVersion, RuntimeRelease.Failure> = .success(next)
        var alerts: [AppVersion] = [], appCalls = 0, runtimeAlerts: [Int] = []
        func app(_ version: AppVersion?) -> AppUpdates {
            let updates = AppUpdates(installed: version, defaults: defaults, now: { clock }, fetch: {
                appCalls += 1
                return try reply.get()
            })
            updates.onAvailable = { alerts.append($0) }
            return updates
        }
        var runtimeReply = 123
        func runtime() -> RuntimeUpdates {
            let updates = RuntimeUpdates(installed: 99, defaults: defaults, now: { clock }, fetch: { runtimeReply })
            updates.onAvailable = { runtimeAlerts.append($0) }
            return updates
        }

        // Original runtime plist and setting, written before app releases were checked.
        let legacy: [String: Any] = ["attempted": clock, "verified": clock, "latest": 123, "alertedBuild": 123]
        defaults.set(try! PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0),
                     forKey: "runtimeUpdateResult")
        defaults.set(true, forKey: "automaticallyCheckAppUpdates")
        defaults.set(false, forKey: "automaticallyCheckRuntimeUpdates")
        let llama = runtime(), roster = app(installed)
        roster.scheduleAutomaticCheck()
        precondition(!roster.automatic && roster.currentCheck == nil && roster.result.latest == nil)
        precondition(!llama.automatic && llama.availableBuild == 123 && llama.result.verified == clock)
        AutoUpdates.set(true, in: defaults, runtime: llama, app: roster)
        precondition(llama.currentCheck == nil && app(installed).automatic, "One setting must enable both feeds")

        guard let check = roster.currentCheck else { fatalError("Checking Roster must not use the runtime attempt date") }
        let manual = roster.checkNow()
        await check.value
        await manual.value
        await llama.checkNow().value
        precondition(runtimeAlerts.isEmpty, "The alert in the legacy plist must still suppress duplicates")
        precondition(appCalls == 1 && alerts == [next] && roster.availableBuild == next)
        precondition(roster.status == "A newer version of Roster is available." && runtime().result.latest == 123)
        let refreshed = app(installed)
        refreshed.scheduleAutomaticCheck()
        precondition(refreshed.currentCheck == nil && refreshed.result.verified == clock)
        await refreshed.checkNow().value
        precondition(alerts == [next], "Relaunch must not repeat the app release alert")
        precondition(app(next).status == "Up to date at last check." && app(subsequent).availableBuild == nil)
        precondition(app(nil).status == "Installed app version unknown.")

        let verified = refreshed.result.verified
        clock.addTimeInterval(86_400)
        reply = .failure(.missing)
        refreshed.scheduleAutomaticCheck()
        guard let due = refreshed.currentCheck else { fatalError("Roster daily check must run when due") }
        await due.value
        let failed = app(installed)
        precondition(failed.result.latest == next && failed.result.verified == verified && failed.availableBuild == nil)
        precondition(failed.status == "No stable Roster release is published." && alerts == [next])
        failed.scheduleAutomaticCheck()
        precondition(failed.currentCheck == nil)
        AutoUpdates.set(false, in: defaults, runtime: llama, app: failed)
        clock.addTimeInterval(86_400)
        llama.scheduleAutomaticCheck()
        failed.scheduleAutomaticCheck()
        precondition(llama.currentCheck == nil && failed.currentCheck == nil)
        reply = .success(subsequent)
        await failed.checkNow().value
        runtimeReply = 124
        await llama.checkNow().value
        precondition(alerts == [next, subsequent] && runtimeAlerts == [124])
        precondition(!app(installed).automatic && !runtime().automatic && runtime().availableBuild == 124)
        precondition(app(installed).availableBuild == subsequent && appCalls == 4)
    }
}
