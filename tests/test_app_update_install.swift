import Darwin
import Foundation

@main enum AppUpdateInstallChecks {
    static let fm = FileManager.default
    static let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL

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

    static func makeBundle(_ app: URL, version: String) throws {
        let contents = app.appendingPathComponent("Contents")
        let bin = contents.appendingPathComponent("MacOS")
        let resources = contents.appendingPathComponent("Resources")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: false)
        try fm.copyItem(at: executable, to: bin.appendingPathComponent("LocalModels"))
        let info = ["CFBundleIdentifier": "local.roster.model-controls", "CFBundlePackageType": "APPL",
                    "CFBundleExecutable": "LocalModels", "CFBundleShortVersionString": version,
                    "CFBundleVersion": version, "LSMinimumSystemVersion": "14.0"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        try Data(version.utf8).write(to: resources.appendingPathComponent("payload"))
        try sign(app)
    }

    static func main() throws {
        let arguments = CommandLine.arguments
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
        try AppUpdateInstall.apply(staged: ready, version: version, installed: installed)
        let updated = try contents(installed); precondition(updated == "2.0.0")
        precondition(!fm.fileExists(atPath: ready.deletingLastPathComponent().path))
        print("Verified private DMG staging, destination restrictions, capability preservation, ad-hoc signature pinning and atomic update.")
    }
}
