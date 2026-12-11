import Darwin
import Foundation

@main enum AppUpdateInstallChecks {
    static let fm = FileManager.default
    static let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    static let probeIDPrefix = "local.roster.tests.relaunch."

    static func run(_ url: URL, _ arguments: [String], environment: [String: String]? = nil) throws {
        let p = Process()
        p.executableURL = url; p.arguments = arguments; p.environment = environment
        try p.run(); p.waitUntilExit()
        precondition(p.terminationStatus == 0, "Failed: \(url.lastPathComponent) \(arguments)")
    }

    static func rejected(_ test: () throws -> Void) {
        do { try test(); fatalError("Accepted an unsafe update") } catch { }
    }

    static func sign(_ app: URL) throws {
        try run(URL(fileURLWithPath: "/usr/bin/codesign"), ["--force", "--sign", "-", "--timestamp=none", app.path])
    }

    static func makeBundle(_ app: URL, version: String, identifier: String = "local.roster.model-controls") throws {
        let contents = app.appendingPathComponent("Contents")
        let bin = contents.appendingPathComponent("MacOS")
        let resources = contents.appendingPathComponent("Resources")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: false)
        try fm.copyItem(at: executable, to: bin.appendingPathComponent("LocalModels"))
        var info: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL",
                                  "CFBundleExecutable": "LocalModels", "CFBundleShortVersionString": version,
                                  "CFBundleVersion": version, "LSMinimumSystemVersion": "14.0"]
        if identifier.hasPrefix(probeIDPrefix) { info["LSBackgroundOnly"] = true }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        try Data(version.utf8).write(to: resources.appendingPathComponent("payload"))
        try sign(app)
    }

    static func waitFor(_ description: String, until ready: () throws -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        while try !ready() {
            precondition(ProcessInfo.processInfo.systemUptime < deadline, "Timed out waiting for \(description)")
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    static func checkRelaunch(in home: URL) throws {
        let app = home.appendingPathComponent("Launch Probe '$.app")
        try makeBundle(app, version: "1.0", identifier: probeIDPrefix + UUID().uuidString.lowercased())
        let owner = Process(), gate = Pipe()
        owner.executableURL = executable
        owner.arguments = ["--arm-handoff", app.path]
        owner.standardInput = gate
        try owner.run()
        let armed = home.appendingPathComponent("armed-pid")
        try waitFor("the handoff to arm") { fm.fileExists(atPath: armed.path) }
        func launches() throws -> [String] {
            try fm.contentsOfDirectory(atPath: home.path).filter { $0.hasSuffix(".launch") }
        }
        Thread.sleep(forTimeInterval: 1.25)
        let before = try launches()
        precondition(owner.isRunning && before.isEmpty, "Reopened before updater exit")
        gate.fileHandleForWriting.closeFile()
        owner.waitUntilExit()
        precondition(owner.terminationStatus == 0)
        try waitFor("the installed probe to launch") { try !launches().isEmpty }
        Thread.sleep(forTimeInterval: 1.25)
        let after = try launches()
        precondition(after.count == 1, "Expected one relaunch, got \(after.count)")
        let report = try String(contentsOf: home.appendingPathComponent(after[0]), encoding: .utf8)
        precondition(report == app.path, "Unexpected launch: \(report)")
    }

    static func main() throws {
        let arguments = CommandLine.arguments
        if Bundle.main.bundleIdentifier?.hasPrefix(probeIDPrefix) == true {
            // This is the harmless GUI-session launch, not another invocation of the harness.
            let app = Bundle.main.bundleURL, home = app.deletingLastPathComponent()
            let armed = try? String(contentsOf: home.appendingPathComponent("armed-pid"), encoding: .utf8)
            let gone = armed.flatMap { pid_t($0) }.map { kill($0, 0) == -1 && errno == ESRCH } ?? false
            let report = gone && arguments.contains("--after-update") ? app.path : "premature or unmarked launch"
            try Data(report.utf8).write(to: home.appendingPathComponent(UUID().uuidString + ".launch"), options: .atomic)
            return
        }
        if arguments.count == 3 && arguments[1] == "--arm-handoff" {
            let app = URL(fileURLWithPath: arguments[2])
            precondition(Bundle(url: app)?.bundleIdentifier?.hasPrefix(probeIDPrefix) == true)
            try AppUpdateInstall.relaunchAfterExit(installed: app)
            try Data(String(getpid()).utf8).write(to: app.deletingLastPathComponent().appendingPathComponent("armed-pid"), options: .atomic)
            _ = readLine() // hold this exact PID alive until the test releases it
            return
        }
        if arguments.dropFirst() == ["--worker"] {
            while let line = readLine() {
                print("\(getpid()) \(line)")
                fflush(stdout)
            }
            return
        }
        if arguments.count == 1 {
            // Foundation aliases /private/var to /var. Use a physical home-relative
            // directory, as a real installation does, rather than weakening path checks.
            let home = fm.homeDirectoryForCurrentUser.appendingPathComponent("roster-install-test-" + UUID().uuidString)
            precondition(mkdir(home.path, 0o700) == 0)
            defer { try? fm.removeItem(at: home) }
            var environment = ProcessInfo.processInfo.environment
            environment["HOME"] = home.path; environment["CFFIXED_USER_HOME"] = home.path
            try run(executable, ["--isolated", home.path], environment: environment)
            return
        }
        let home = fm.homeDirectoryForCurrentUser
        precondition(arguments.count == 3 && arguments[1] == "--isolated" && home.path == arguments[2] && home.lastPathComponent.hasPrefix("roster-install-test-"))
        let applications = home.appendingPathComponent("Applications")
        precondition(mkdir(applications.path, 0o700) == 0) // never touch a pre-existing Applications folder
        let installed = applications.appendingPathComponent("Roster.app")
        let layout = home.appendingPathComponent("layout"), dmg = home.appendingPathComponent("test.dmg")
        let source = layout.appendingPathComponent("Roster.app")
        let version = AppVersion(tag: "v2.0.0")!
        try makeBundle(source, version: "2.0.0")
        rejected { try AppUpdateInstall.validateDestination(source) }
        try fm.createSymbolicLink(at: installed, withDestinationURL: source)
        rejected { try AppUpdateInstall.validateDestination(installed) }
        try fm.removeItem(at: installed)
        try makeBundle(installed, version: "1.0.0")
        try AppUpdateInstall.validateDestination(installed)
        try run(URL(fileURLWithPath: "/usr/bin/hdiutil"), ["create", "-quiet", "-fs", "HFS+", "-format", "UDZO", "-srcfolder", layout.path, dmg.path])

        // A portable upstream release mustn't silently downgrade an installed capability-enabled runtime.
        let marker = installed.appendingPathComponent("Contents/Resources/llama-capabilities")
        try Data().write(to: marker); try sign(installed)
        rejected { _ = try AppUpdateInstall.stage(dmg: dmg, version: version, installed: installed) }
        let siblings = try fm.contentsOfDirectory(atPath: applications.path)
        precondition(siblings == ["Roster.app"])
        try fm.removeItem(at: marker); try sign(installed)
        // Standard updates cannot silently replace a signed opt-in Splash build.
        let installedPlist = installed.appendingPathComponent("Contents/Info.plist")
        let originalPlist = try Data(contentsOf: installedPlist)
        try run(URL(fileURLWithPath: "/usr/bin/plutil"), ["-insert", "RosterSplashWorkerCDHash", "-string", String(repeating: "a", count: 40), installedPlist.path])
        try sign(installed)
        rejected { _ = try AppUpdateInstall.stage(dmg: dmg, version: version, installed: installed) }
        try originalPlist.write(to: installedPlist); try sign(installed)

        let staged = try AppUpdateInstall.stage(dmg: dmg, version: version, installed: installed)
        let root = staged.deletingLastPathComponent()
        let mode = try fm.attributesOfItem(atPath: root.path)[.posixPermissions] as! NSNumber
        precondition(mode.intValue & 0o777 == 0o700)
        let payload = "Contents/Resources/payload"
        func contents(_ app: URL) throws -> String { try String(contentsOf: app.appendingPathComponent(payload), encoding: .utf8) }
        let old = try contents(installed); precondition(old == "1.0.0")
        rejected { try AppUpdateInstall.apply(staged: source, version: version, installed: installed) }
        AppUpdateInstall.discard(staged: source, installed: installed)
        AppUpdateInstall.discard(staged: installed, installed: installed)
        precondition(fm.fileExists(atPath: source.path) && fm.fileExists(atPath: installed.path))

        // Re-signing a modified, otherwise valid ad-hoc release must not defeat the DMG pin.
        try Data("replacement".utf8).write(to: staged.appendingPathComponent(payload)); try sign(staged)
        rejected { try AppUpdateInstall.apply(staged: staged, version: version, installed: installed) }
        let untouched = try contents(installed); precondition(untouched == old)
        AppUpdateInstall.discard(staged: staged, installed: installed)
        precondition(!fm.fileExists(atPath: root.path))

        let ready = try AppUpdateInstall.stage(dmg: dmg, version: version, installed: installed)
        // Exercise a running executable from the bundle that will be exchanged and deleted.
        let worker = Process(), input = Pipe(), output = Pipe()
        worker.executableURL = installed.appendingPathComponent("Contents/MacOS/LocalModels")
        worker.arguments = ["--worker"]
        worker.standardInput = input; worker.standardOutput = output
        try worker.run()
        defer { input.fileHandleForWriting.closeFile(); worker.waitUntilExit() }
        func probe(_ message: String) throws {
            let reply = Data("\(worker.processIdentifier) \(message)\n".utf8)
            try input.fileHandleForWriting.write(contentsOf: Data("\(message)\n".utf8))
            let received = output.fileHandleForReading.readData(ofLength: reply.count)
            precondition(received == reply, "Original worker did not answer")
        }
        try probe("before")
        let lockPath = home.appendingPathComponent("Models/LocalModels/lifecycle.lock")
        let fd = open(lockPath.path, O_RDWR | O_EXLOCK | O_NONBLOCK, 0)
        precondition(fd >= 0)
        rejected { try AppUpdateInstall.apply(staged: ready, version: version, installed: installed) }
        close(fd)
        let deferred = try contents(installed); precondition(deferred == old)
        try AppUpdateInstall.apply(staged: ready, version: version, installed: installed)
        try probe("after")
        let updated = try contents(installed); precondition(updated == "2.0.0")
        precondition(!fm.fileExists(atPath: ready.deletingLastPathComponent().path))
        do {
            _ = try AppUpdateInstall.stage(dmg: dmg, version: version, installed: installed)
            fatalError("Staged a release that is already installed")
        } catch let result as AppUpdateInstall.AlreadyInstalled {
            precondition(result.version == version)
        }
        try checkRelaunch(in: home)
        print("Verified private DMG staging, destination restrictions, capability preservation, signature pinning, atomic update with a live worker, and a single post-exit relaunch.")
    }
}
