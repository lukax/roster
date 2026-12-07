import Foundation

enum OmpPluginSetup {
    enum Outcome: Equatable { case skipped, notInstalledHere, missingCLI, linked, existing, failed }
    private static let completed = "didSetUpOmpRosterPlugin"

    static func installIfNeeded(manual: Bool) -> Outcome {
        let home = FileManager.default.homeDirectoryForCurrentUser
        // Don't register a transient copy launched from the DMG, a test, or a build directory.
        guard Bundle.main.bundleURL == home.appendingPathComponent("Applications/Roster.app", isDirectory: true),
              let resources = Bundle.main.resourceURL else { return .notInstalledHere }
        if !manual && UserDefaults.standard.bool(forKey: completed) { return .skipped }
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let dirs = ["/opt/homebrew/bin", "/usr/local/bin", home.path + "/.local/bin", home.path + "/.bun/bin"] + path
        let cli = dirs.lazy.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0).appendingPathComponent("omp") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        return install(cli: cli, plugin: resources.appendingPathComponent("omp-roster"), defaults: .standard, manual: manual)
    }

    static func install(cli: URL?, plugin: URL, defaults: UserDefaults, manual: Bool = false) -> Outcome {
        guard manual || !defaults.bool(forKey: completed) else { return .skipped }
        guard let cli else { return .missingCLI }
        func run(_ args: [String]) -> Data? {
            let task = Process(), pipe = Pipe()
            task.executableURL = cli
            task.arguments = ["plugin"] + args
            task.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
            task.standardInput = FileHandle.nullDevice
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return task.terminationStatus == 0 ? data : nil
        }
        struct Inventory: Decodable {
            struct Plugin: Decodable { let name: String }
            let npm: [Plugin], marketplace: [Plugin]
        }
        guard let data = run(["list", "--json"]), let inventory = try? JSONDecoder().decode(Inventory.self, from: data) else { return .failed }
        let exists = inventory.npm.contains { $0.name == "omp-roster" } || inventory.marketplace.contains { $0.name == "omp-roster" }
        guard exists || run(["link", plugin.path]) != nil else { return .failed }
        defaults.set(true, forKey: completed)
        return exists ? .existing : .linked
    }
}
