import Darwin
import Foundation

/// The user reviews one provider, not a regenerated copy of their entire config.
enum OpenCodeSetup {
    private enum Problem: String, LocalizedError {
        case location = "Unsupported OpenCode configuration location. Use an absolute path to a JSON file, or configure OpenCode manually."
        case ambiguous = "OpenCode has multiple or unsupported configuration files. Merge the Roster provider manually."
        case invalid = "OpenCode setup requires a UTF-8 JSON object with unambiguous keys. Comments, trailing commas, and non-object provider entries require manual configuration."
        case unsafe = "OpenCode setup cannot edit links or non-regular files. Choose a regular JSON file in a directory without symlinks."
        case changed = "The OpenCode configuration changed. Review it again before applying changes."
        var errorDescription: String? { rawValue }
    }

    static func destination() throws -> URL {
        try destination(environment: ProcessInfo.processInfo.environment, home: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func destination(environment: [String: String], home: URL) throws -> URL {
        for key in ["OPENCODE_CONFIG_DIR", "OPENCODE_CONFIG_CONTENT"] where !(environment[key] ?? "").isEmpty {
            throw Problem.ambiguous
        }
        if let path = environment["OPENCODE_CONFIG"], !path.isEmpty {
            guard absolute(path), !path.hasSuffix("/") else { throw Problem.location }
            let url = URL(fileURLWithPath: path, isDirectory: false)
            try validate(url)
            return url
        }
        let root: URL
        if let path = environment["XDG_CONFIG_HOME"], !path.isEmpty {
            guard absolute(path) else { throw Problem.location }
            root = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            root = home.appendingPathComponent(".config", isDirectory: true)
        }
        let dir = root.appendingPathComponent("opencode", isDirectory: true)
        if let parent = try directory(dir, create: false) {
            defer { try? parent.close() }
            let fd = parent.fileDescriptor
            if try attributes(fd, "config.json") != nil {
                try checkSiblings(fd, "config.json")
                return dir.appendingPathComponent("config.json", isDirectory: false)
            }
            try checkSiblings(fd, "opencode.json")
        }
        return dir.appendingPathComponent("opencode.json", isDirectory: false)
    }

    private static func absolute(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.utf8.contains(0) && !path.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    private static func validate(_ url: URL) throws {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              absolute(url.path), !url.hasDirectoryPath, url.pathExtension == "json" else { throw Problem.location }
    }

    private static func posix() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    // Walk by descriptor so replacing a directory with a symlink never redirects writes.
    private static func directory(_ url: URL, create: Bool) throws -> FileHandle? {
        guard absolute(url.path) else { throw Problem.location }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open("/", flags)
        guard fd >= 0 else { throw posix() }
        defer { if fd >= 0 { close(fd) } }
        for part in url.path.split(separator: "/") {
            let name = String(part)
            var next = openat(fd, name, flags)
            if next < 0, errno == ENOENT {
                guard create else { return nil }
                guard mkdirat(fd, name, 0o700) == 0 || errno == EEXIST else { throw posix() }
                next = openat(fd, name, flags)
            }
            guard next >= 0 else {
                if errno == ELOOP || errno == ENOTDIR { throw Problem.unsafe }; throw posix()
            }
            close(fd); fd = next
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        fd = -1
        return handle
    }

    private static func attributes(_ dir: Int32, _ name: String) throws -> stat? {
        var info = stat()
        if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
        guard errno == ENOENT else { throw posix() }
        return nil
    }

    private static func checkSiblings(_ dir: Int32, _ name: String) throws {
        // These are the global files OpenCode loads together, including its legacy config.
        guard name == "opencode.json" || name == "config.json" else { return }
        for other in ["opencode.json", "opencode.jsonc", "config.json", "config"] where other != name {
            if try attributes(dir, other) != nil { throw Problem.ambiguous }
        }
    }

    fileprivate struct Revision: Equatable {
        let device: dev_t, inode: ino_t, size: off_t, mode: mode_t, links: nlink_t
        let modified: timespec, changed: timespec
        init(_ info: stat) {
            device = info.st_dev; inode = info.st_ino; size = info.st_size; mode = info.st_mode; links = info.st_nlink
            modified = info.st_mtimespec; changed = info.st_ctimespec
        }
        static func == (a: Self, b: Self) -> Bool {
            a.device == b.device && a.inode == b.inode && a.size == b.size && a.mode == b.mode && a.links == b.links &&
            a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec &&
            a.changed.tv_sec == b.changed.tv_sec && a.changed.tv_nsec == b.changed.tv_nsec
        }
    }

    private static func opened(_ dir: Int32, _ name: String) throws -> (FileHandle, Revision)? {
        try checkSiblings(dir, name)
        guard let info = try attributes(dir, name) else { return nil }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Problem.unsafe }
        let fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posix() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var actual = stat()
        guard fstat(fd, &actual) == 0, Revision(actual) == Revision(info) else { throw Problem.changed }
        return (handle, Revision(info))
    }

    private struct Document {
        var data = Data(), revision: Revision?, roster: [String: Any]?
        var rootStart = 0, providerRange: Range<Int>?, rosterRange: Range<Int>?
        var rootEmpty = true, providersEmpty = true
    }

    private static func document(at url: URL) throws -> Document {
        try validate(url)
        guard let parent = try directory(url.deletingLastPathComponent(), create: false) else { return Document() }
        defer { try? parent.close() }
        let dir = parent.fileDescriptor, name = url.lastPathComponent
        guard let (file, revision) = try opened(dir, name) else { return Document() }
        defer { try? file.close() }
        let bytes = try file.readToEnd() ?? Data()
        guard try attributes(dir, name).map(Revision.init) == revision else { throw Problem.changed }
        guard let root = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else { throw Problem.invalid }
        let providers = root["provider"] as? [String: Any], roster = providers?["roster"] as? [String: Any]
        guard (root["provider"] == nil || providers != nil), (providers?["roster"] == nil || roster != nil) else { throw Problem.invalid }
        var index = JSONIndex(data: bytes)
        index.space()
        let start = index.i
        try index.value(.root)
        index.space()
        guard index.i == bytes.endIndex else { throw Problem.invalid }
        return Document(data: bytes, revision: revision, roster: roster, rootStart: start,
                        providerRange: index.provider, rosterRange: index.roster, rootEmpty: root.isEmpty,
                        providersEmpty: providers?.isEmpty ?? true)
    }

    // Foundation validates JSON values, but accepts trailing commas and collapses duplicate keys.
    // Index the original UTF-8 as well so ambiguous objects are rejected and every byte outside
    // the requested edit survives (including order-sensitive settings and large number literals).
    private struct JSONIndex {
        enum Scope { case root, providers, other }
        let data: Data
        var i = 0, provider: Range<Int>?, roster: Range<Int>?
        var byte: UInt8? { i < data.endIndex ? data[i] : nil }
        mutating func space() { while byte == 32 || byte == 9 || byte == 10 || byte == 13 { i += 1 } }
        mutating func take(_ b: UInt8) -> Bool {
            guard byte == b else { return false }; i += 1; return true
        }
        mutating func string() throws {
            guard take(34) else { throw Problem.invalid }
            while let b = byte {
                i += 1
                if b == 34 { return }
                if b == 92 { i += 1 }
            }
            throw Problem.invalid
        }
        mutating func value(_ scope: Scope, depth: Int = 0) throws {
            guard depth < 512 else { throw Problem.invalid }
            if take(123) { // object
                space(); if take(125) { return }
                var keys = Set<String>()
                while true {
                    let k = i
                    try string()
                    guard let key = try? JSONDecoder().decode(String.self, from: data[k..<i]),
                          keys.insert(key).inserted else { throw Problem.invalid }
                    space(); guard take(58) else { throw Problem.invalid }; space()
                    let start = i, isProvider = scope == .root && key == "provider"
                    try value(isProvider ? .providers : .other, depth: depth + 1)
                    if isProvider { provider = start..<i }
                    if scope == .providers && key == "roster" { roster = start..<i }
                    space(); if take(125) { return }; guard take(44) else { throw Problem.invalid }; space()
                }
            } else if take(91) { // array
                space(); if take(93) { return }
                while true {
                    try value(.other, depth: depth + 1)
                    space(); if take(93) { return }; guard take(44) else { throw Problem.invalid }; space()
                }
            } else if byte == 34 { try string() }
            else {
                let start = i
                while let b = byte, (48...57).contains(b) || (97...122).contains(b) || [43, 45, 46, 69].contains(b) { i += 1 }
                guard i > start else { throw Problem.invalid }
            }
        }
    }

    static func existingProvider(at url: URL) throws -> [String: Any]? { try document(at: url).roster }

    private static func pretty(_ object: [String: Any]) throws -> String {
        guard JSONSerialization.isValidJSONObject(object) else { throw Problem.invalid }
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    struct Preview {
        let destination: URL, existing: String?, proposed: String, matches: Bool
        fileprivate let revision: Revision?, original: Data, range: Range<Int>, replacement: Data

        func apply() throws {
            guard let parent = try directory(destination.deletingLastPathComponent(), create: revision == nil) else { throw Problem.changed }
            defer { try? parent.close() }
            let dir = parent.fileDescriptor, name = destination.lastPathComponent
            guard flock(dir, LOCK_EX | LOCK_NB) == 0 else { throw posix() }
            let source = try opened(dir, name)
            defer { try? source?.0.close() }
            guard source?.1 == revision else { throw Problem.changed }
            if let file = source?.0 {
                guard try (file.readToEnd() ?? Data()) == original else { throw Problem.changed }
            }
            if matches { return }

            let temp = ".roster-" + UUID().uuidString
            let fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw posix() }
            let staged = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? staged.close(); unlinkat(dir, temp, 0) }
            if let file = source?.0 {
                guard fcopyfile(file.fileDescriptor, fd, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else { throw posix() }
            }
            try staged.write(contentsOf: original[..<range.lowerBound]); try staged.write(contentsOf: replacement)
            try staged.write(contentsOf: original[range.upperBound...]); try staged.synchronize()
            try checkSiblings(dir, name)
            guard try attributes(dir, name).map(Revision.init) == revision else { throw Problem.changed }
            let flags: UInt32 = revision == nil ? UInt32(RENAME_EXCL) : 0
            guard renameatx_np(dir, temp, dir, name, flags) == 0 else { throw posix() }
        }
    }

    static func preview(at url: URL, provider: [String: Any]) throws -> Preview {
        let doc = try document(at: url), proposed = try pretty(provider), existing = try doc.roster.map(pretty)
        let matches = existing == proposed
        var range = 0..<0, replacement = ""
        if !matches {
            if doc.revision == nil {
                replacement = try pretty(["provider": ["roster": provider]]) + "\n"
            } else {
                let inserting = doc.rosterRange == nil
                let offset = doc.rosterRange?.lowerBound ?? ((doc.providerRange?.lowerBound ?? doc.rootStart) + 1)
                let line = doc.data[..<offset].lastIndex(of: 10).map { $0 + 1 } ?? 0
                let indent = String(decoding: doc.data[line..<offset].prefix { $0 == 32 || $0 == 9 }, as: UTF8.self)
                range = doc.rosterRange ?? offset..<offset
                if inserting {
                    let nested = doc.providerRange != nil, empty = nested ? doc.providersEmpty : doc.rootEmpty
                    let field = nested ? "\"roster\": " : "\"provider\": "
                    let value = nested ? proposed : try pretty(["roster": provider])
                    replacement = "\n" + indent + "  " + field + value.replacingOccurrences(of: "\n", with: "\n" + indent + "  ")
                        + (empty ? "\n" + indent : ",")
                } else {
                    replacement = proposed.replacingOccurrences(of: "\n", with: "\n" + indent)
                }
            }
        }
        return Preview(destination: url, existing: existing, proposed: proposed, matches: matches,
                       revision: doc.revision, original: doc.data, range: range, replacement: Data(replacement.utf8))
    }
}
