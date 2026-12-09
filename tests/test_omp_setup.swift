import Foundation

@main enum OmpSetupTests {
    static func main() throws {
        if CommandLine.arguments.count == 2 {
            // The integration driver launches this executable inside a temporary
            // ~/Applications/Roster.app so the production bundle-location check runs.
            let mode = CommandLine.arguments[1]
            let result = OmpPluginSetup.installIfNeeded(manual: mode == "manual")
            print(result)
            return
        }
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let cli = root.appendingPathComponent("omp"), plugin = root.appendingPathComponent("bundled plugin"), log = root.appendingPathComponent("linked")
        func inventory(_ json: String) throws {
            let script = """
            #!/bin/sh
            case "$1:$2" in
              plugin:list) printf '%s\\n' '\(json)';;
              plugin:link) printf '%s' "$3" > "${0%/*}/linked";;
              *) exit 1;;
            esac
            """
            try script.write(to: cli, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        }
        let domain = "roster.test.omp." + UUID().uuidString, defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        func install(_ executable: URL?, manual: Bool = false) -> OmpPluginSetup.Outcome {
            OmpPluginSetup.install(cli: executable, plugin: plugin, defaults: defaults, manual: manual)
        }
        precondition(install(nil) == .missingCLI)
        try inventory(#"{"npm":[],"marketplace":[]}"#)
        precondition(install(cli, manual: true) == .linked, "Late omp install must work without relaunch")
        try fm.removeItem(at: log)
        defaults.removePersistentDomain(forName: domain)
        try inventory("{}")
        precondition(install(cli) == .failed && !fm.fileExists(atPath: log.path))
        try inventory(#"{"npm":[{"name":"omp-roster","enabled":false}],"marketplace":[]}"#)
        precondition(install(cli, manual: true) == .existing && !fm.fileExists(atPath: log.path))
        defaults.removePersistentDomain(forName: domain)
        try "#!/bin/sh\ncase \"$2\" in list) echo '{\"npm\":[],\"marketplace\":[]}';; link) exit 1;; esac\n".write(to: cli, atomically: false, encoding: .utf8)
        precondition(install(cli) == .failed && !fm.fileExists(atPath: log.path))
        try inventory(#"{"npm":[],"marketplace":[]}"#)
        precondition(install(cli, manual: true) == .linked, "Retry must recover from a failed link")
        let target = try String(contentsOf: log, encoding: .utf8)
        precondition(target == plugin.path)
        try fm.removeItem(at: log)
        precondition(install(cli) == .skipped && !fm.fileExists(atPath: log.path))
        precondition(install(cli, manual: true) == .linked, "Only an explicit retry may restore a removed plugin")
        print("Verified absent omp, unreadable inventory, disabled plugin preservation, local link and no reinstall after removal.")
    }
}
