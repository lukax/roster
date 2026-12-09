import Darwin
import Foundation

enum RosterCLISetup {
    enum Status: Equatable {
        case linked(URL)
        case notInstalled
        case conflict(URL)
        case unavailable
    }

    struct DetectedAgent: Identifiable, Equatable {
        let id: String
        let name: String
        let command: String
        let path: String?
    }

    enum Failure: LocalizedError {
        case missingBundledScript
        case conflict(String)
        case unsafeDestination

        var errorDescription: String? {
            switch self {
            case .missingBundledScript:
                return "Bundled roster CLI script is missing from Roster.app."
            case .conflict(let path):
                return "Another file already exists at \(path). Roster will not overwrite it."
            case .unsafeDestination:
                return "Cannot safely modify the CLI destination."
            }
        }
    }

    static func bundledScriptURL(bundle: Bundle = .main) -> URL? {
        guard let resources = bundle.resourceURL else { return nil }
        let script = resources.appendingPathComponent("scripts/roster", isDirectory: false)
        return FileManager.default.isExecutableFile(atPath: script.path) ? script : nil
    }

    static func defaultLinkURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(".local/bin/roster", isDirectory: false)
    }

    static func isRosterTarget(_ destination: String) -> Bool {
        destination.hasSuffix("/Contents/Resources/scripts/roster") || destination.hasSuffix("/scripts/roster")
    }

    static func inspect(linkURL: URL = defaultLinkURL(), targetURL: URL? = bundledScriptURL()) -> Status {
        var info = stat()
        let exists = lstat(linkURL.path, &info) == 0
        if exists {
            if (info.st_mode & S_IFMT) == S_IFLNK,
               let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: linkURL.path),
               isRosterTarget(dest) {
                if let targetURL, dest == targetURL.path {
                    return .linked(linkURL)
                }
                return targetURL == nil ? .linked(linkURL) : .notInstalled
            }
            return .conflict(linkURL)
        }
        return targetURL == nil ? .unavailable : .notInstalled
    }

    static func installLink(linkURL: URL = defaultLinkURL(), targetURL: URL) throws {
        guard FileManager.default.isExecutableFile(atPath: targetURL.path) else {
            throw Failure.missingBundledScript
        }
        let parent = linkURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var info = stat()
        if lstat(linkURL.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFLNK,
                  let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: linkURL.path),
                  isRosterTarget(dest) else {
                throw Failure.conflict(linkURL.path)
            }
            try FileManager.default.removeItem(at: linkURL)
        }
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: targetURL.path)
    }

    static func removeLink(linkURL: URL = defaultLinkURL()) throws {
        var info = stat()
        guard lstat(linkURL.path, &info) == 0 else { return }
        guard (info.st_mode & S_IFMT) == S_IFLNK,
              let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: linkURL.path),
              isRosterTarget(dest) else {
            throw Failure.conflict(linkURL.path)
        }
        try FileManager.default.removeItem(at: linkURL)
    }

    static func detectAgents(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                             envPath: String? = ProcessInfo.processInfo.environment["PATH"]) -> [DetectedAgent] {
        let extra = (envPath ?? "").split(separator: ":").map(String.init)
        let dirs = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            home.appendingPathComponent(".local/bin").path,
            home.appendingPathComponent(".bun/bin").path,
            home.appendingPathComponent(".npm-global/bin").path
        ] + extra
        let specs: [(String, String, String)] = [
            ("claude", "Claude Code", "claude"),
            ("codex", "Codex", "codex"),
            ("opencode", "OpenCode", "opencode"),
            ("omp", "omp", "omp")
        ]
        return specs.map { id, name, command in
            let found = dirs.lazy.filter { $0.hasPrefix("/") }
                .map { URL(fileURLWithPath: $0).appendingPathComponent(command).path }
                .first { FileManager.default.isExecutableFile(atPath: $0) }
            return DetectedAgent(id: id, name: name, command: command, path: found)
        }
    }

    static func localBinInPath(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                               envPath: String? = ProcessInfo.processInfo.environment["PATH"]) -> Bool {
        let target = home.appendingPathComponent(".local/bin").path
        return (envPath ?? "").split(separator: ":").map(String.init).contains(target)
    }
}
