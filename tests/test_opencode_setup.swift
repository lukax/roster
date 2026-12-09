import Darwin
import Foundation

@main enum OpenCodeSetupTests {
    static func main() throws {
        let fm = FileManager.default
        // /var and /tmp themselves are symlinks on macOS. Use the actual private fixture path.
        let temp = realpath(fm.temporaryDirectory.path, nil)!
        let root = URL(fileURLWithPath: String(cString: temp), isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        free(temp)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            let satisfied = try condition(); precondition(satisfied, message)
        }
        func refused(_ message: String, _ action: () throws -> Void) {
            do { try action() } catch { return }; preconditionFailure(message)
        }
        func resolve(_ env: [String: String] = [:]) throws -> URL { try OpenCodeSetup.destination(environment: env, home: root) }
        let provider: [String: Any] = ["name": "Roster", "options": ["baseURL": "http://127.0.0.1:11439/v1"],
                                       "models": ["local-id": ["name": "Friendly name", "limit": ["context": 16384]]]]
        func preview(_ url: URL) throws -> OpenCodeSetup.Preview { try OpenCodeSetup.preview(at: url, provider: provider) }
        func object(_ bytes: Data) throws -> NSDictionary { try JSONSerialization.jsonObject(with: bytes) as! NSDictionary }
        func file(_ url: URL) throws -> NSDictionary { try object(Data(contentsOf: url)) }
        func write(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
        func identity(_ url: URL) throws -> stat {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }; return info
        }

        let defaultURL = try resolve(), xdg = root.appendingPathComponent("my settings", isDirectory: true)
        try check(defaultURL.path == root.path + "/.config/opencode/opencode.json", "default config path")
        let env = ["XDG_CONFIG_HOME": xdg.path], target = try resolve(env)
        let dir = target.deletingLastPathComponent(), custom = root.appendingPathComponent("alternate.json")
        try check(target.path == xdg.path + "/opencode/opencode.json", "XDG root")
        try check(try resolve(["XDG_CONFIG_HOME": xdg.path, "OPENCODE_CONFIG": custom.path]) == custom, "explicit config wins")
        for invalid in [["OPENCODE_CONFIG": "a.json"], ["OPENCODE_CONFIG": "~/a.json"],
                        ["OPENCODE_CONFIG": root.path + "/a.jsonc"], ["OPENCODE_CONFIG": root.path + "/../a.json"],
                        ["XDG_CONFIG_HOME": "relative"], ["OPENCODE_CONFIG_DIR": root.path], ["OPENCODE_CONFIG_CONTENT": "{}"]] {
            refused("unsafe or ambiguous environment must not fall back to the default") { _ = try resolve(invalid) }
        }
        let add = try preview(target)
        try check(add.destination == target && !add.matches && add.existing == nil, "new connection preview")
        try check(try object(Data(add.proposed.utf8)).isEqual(provider), "preview only shows the provider being installed")
        try check(try OpenCodeSetup.existingProvider(at: target) == nil && !fm.fileExists(atPath: xdg.path), "read/preview created directories")
        try add.apply()
        try check(try file(target).isEqual(["provider": ["roster": provider]]), "new global config contents")
        try check(try identity(target).st_mode & 0o777 == 0o600, "new file contains private settings")
        let installed = try OpenCodeSetup.existingProvider(at: target)
        try check(installed.map { NSDictionary(dictionary: $0).isEqual(provider) } == true, "status reads installed provider")

        let unrelated = #"""
          "instructions": ["AGENTS.md"], "model": "remote/xyz",
          "permission": {"bash": {"*": "deny", "git *": "allow"}}, "number": 12345678901234567890,
          "escaped": "a\u0062c, } ]", "future": {"provider": {"roster": false}},
        """#
        let other = #""other": {"options": {"token": "not for the preview"}}"#
        let old = #"{"name":"Old","models":{"old":{}}}"#
        let contents = "{\n" + unrelated + "\n  \"provider\": {" + other + ", \"roster\": " + old + "}\n}\n"
        try write(contents, target)
        precondition(chmod(target.path, 0o640) == 0)
        let original = try file(target), before = try identity(target), replace = try preview(target)
        try check(!replace.matches && replace.existing != nil, "changed provider needs review")
        try check(try object(Data(replace.existing!.utf8)) == object(Data(old.utf8)), "other providers leaked into preview")
        try replace.apply()
        let actual = try file(target), merged = try String(contentsOf: target, encoding: .utf8)
        let expected = original.mutableCopy() as! NSMutableDictionary
        expected["provider"] = ["other": ["options": ["token": "not for the preview"]], "roster": provider] as [String: Any]
        try check(actual == expected && merged.contains(unrelated) && merged.contains(other), "only the roster value may change")
        let after = try identity(target)
        try check(before.st_ino != after.st_ino && after.st_mode & 0o777 == 0o640, "atomic replacement with original permissions")

        let equal = try preview(target)
        try check(equal.matches && equal.existing == equal.proposed, "already connected")
        try equal.apply()
        try check(try identity(target).st_ino == after.st_ino && String(contentsOf: target, encoding: .utf8) == merged, "no-op replaced or reformatted a file")
        for contents in ["{}", #"{"model":"other/m"}"#, #"{"provider":{}}"#, #"{"provider":{"other":{}}}"#] {
            try write(contents, custom)
            let expected = (try file(custom)).mutableCopy() as! NSMutableDictionary
            var entries = expected["provider"] as? [String: Any] ?? [:]; entries["roster"] = provider; expected["provider"] = entries
            try preview(custom).apply(); try check(try file(custom) == expected, "adding provider lost other settings")
        }

        for text in ["", "[]", "null", "{", "{}{}", "{/* unmanaged */}", #"{"x":[1,]}"#, #"{"x":1,}"#,
                     #"{"x":{"a":1,"\u0061":2}}"#, #"{"provider":{},"provider":{}}"#,
                     #"{"provider":null}"#, #"{"provider":[]}"#, #"{"provider":{"roster":false}}"#] {
            try write(text, custom)
            refused("malformed, ambiguous, or unsupported config must be refused") { _ = try preview(custom) }
            try check(try Data(contentsOf: custom) == Data(text.utf8), "invalid input was changed")
        }

        // Never create a .json that silently conflicts with a JSONC or legacy file.
        try fm.removeItem(at: target)
        let new = try preview(target)
        let jsonc = dir.appendingPathComponent("opencode.jsonc"), legacy = dir.appendingPathComponent("config.json")
        try write("{ /* user comments */ }", jsonc)
        refused("JSONC is an unsupported global target") { _ = try resolve(env) }
        refused("a newly appeared JSONC invalidates the pending create") { try new.apply() }
        try check(!fm.fileExists(atPath: target.path), "JSONC was shadowed")
        try fm.removeItem(at: jsonc); try write("{}", legacy)
        try check(try resolve(env) == legacy, "sole legacy JSON config must not be shadowed")
        try write("{}", target)
        refused("competing global configs must not be edited") { _ = try resolve(env) }
        try fm.removeItem(at: legacy)

        let stale = try preview(target); try write(#"{"concurrent":true}"#, target)
        refused("save over intervening edit") { try stale.apply() }
        try check(try file(target).isEqual(["concurrent": true]), "concurrent contents lost")
        let changedIdentity = try preview(target)
        try Data(#"{"concurrent":true}"#.utf8).write(to: target, options: .atomic)
        refused("save over replaced file with same bytes") { try changedIdentity.apply() }
        let removed = try preview(target); try fm.removeItem(at: target)
        refused("recreated intentionally removed config") { try removed.apply() }
        let nowOccupied = try preview(target); try write("{}", target)
        refused("concurrent create overwritten") { try nowOccupied.apply() }

        let outsider = root.appendingPathComponent("outside.json"); try write("{\"external\":true}", outsider)
        let linked = try preview(target); try fm.removeItem(at: target)
        try fm.createSymbolicLink(at: target, withDestinationURL: outsider)
        refused("new symlink invalidates preview") { try linked.apply() }
        refused("symlink as destination") { _ = try preview(target) }
        try check(try file(outsider).isEqual(["external": true]), "followed an unreviewed symlink")
        try fm.removeItem(at: outsider)
        refused("dangling symlink treated as missing") { _ = try preview(target) }
        try fm.removeItem(at: target)
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        refused("directory as config file") { _ = try preview(target) }; try fm.removeItem(at: target)
        precondition(mkfifo(target.path, 0o600) == 0)
        refused("FIFO as config file") { _ = try preview(target) }; try fm.removeItem(at: target)
        try write("{}", outsider); precondition(link(outsider.path, target.path) == 0)
        refused("hardlinked config") { _ = try preview(target) }; try fm.removeItem(at: target)
        let moved = root.appendingPathComponent("moved"), redirect = try preview(target)
        try fm.moveItem(at: dir, to: moved); try fm.createSymbolicLink(at: dir, withDestinationURL: moved)
        refused("symlinked parent directory after review") { try redirect.apply() }
        try check(!fm.fileExists(atPath: moved.appendingPathComponent("opencode.json").path), "write redirected by parent directory link")
        print("Verified OpenCode config resolution, provider-only edits, no-op, permissions, malformed input, stale previews, and unsafe files.")
    }
}
