import Darwin
import Foundation

private func fileError(_ path: String) -> PackagingError {
    PackagingError("\(path): \(String(cString: strerror(errno)))")
}

private func fileInfo(_ file: URL) throws -> stat {
    var info = stat()
    guard stat(file.path, &info) == 0 else { throw fileError(file.path) }
    return info
}

private func sameFile(_ a: stat, _ b: stat) -> Bool {
    a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

// Upstream versioned dylibs can be symlinks. Copy their contents, not their
// links, signatures' extended attributes, or ACLs. Never write through an old
// destination symlink or modify a hard-linked original when signing the copy.
private func copyContents(from source: URL, to destination: URL, mode: mode_t) throws {
    let input = open(source.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard input >= 0 else { throw fileError(source.path) }
    defer { close(input) }
    var info = stat(), existing = stat()
    guard fstat(input, &info) == 0 else { throw fileError(source.path) }
    guard info.st_mode & S_IFMT == S_IFREG else { throw PackagingError("Not a regular file: \(source.path)") }
    if stat(destination.path, &existing) == 0 && sameFile(info, existing) {
        throw PackagingError("Source and destination are the same file: \(source.path)")
    }
    let temp = destination.deletingLastPathComponent().appendingPathComponent(".stage-" + UUID().uuidString)
    let output = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard output >= 0 else { throw fileError(temp.path) }
    let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
    defer { unlink(temp.path) }
    guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0,
          fchmod(output, mode) == 0 else { throw fileError(destination.path) }
    try handle.close()
    guard rename(temp.path, destination.path) == 0 else { throw fileError(destination.path) }
}

private func isSSL(_ name: String) -> Bool {
    name.range(of: #"\Alib(?:ssl|crypto)\.[0-9]+\.dylib\z"#, options: .regularExpression) != nil
}

private func isHomebrewSSL(_ path: String) -> Bool {
    path.range(of: #"\A/opt/homebrew/(?:opt/openssl@[0-9]+|Cellar/openssl@[0-9]+/(?!\.{1,2}/)[^/]+)/lib/lib(?:ssl|crypto)\.[0-9]+\.dylib\z"#,
               options: .regularExpression) != nil
}

private func supportsMacOS14(_ version: Substring) -> Bool {
    let parts = version.split(separator: ".", omittingEmptySubsequences: false)
    guard (1...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
          let major = Int(parts[0]) else { return false }
    return major < 14 || (major == 14 && parts.dropFirst().allSatisfy { Int($0) == 0 })
}

private enum LoadCommand {
    case rpath(String), id(String), dependency(String)
}

private func loadCommands(_ image: URL, portable: Bool) throws -> [LoadCommand] {
    let text = try runTool("/usr/bin/otool", ["-arch", "arm64", "-l", image.path], captureOutput: true)
    let blocks = text.components(separatedBy: "\nLoad command ").dropFirst()
    guard !blocks.isEmpty else { throw PackagingError("No arm64 load commands in \(image.path)") }
    var result: [LoadCommand] = [], macOSDeployment = false
    for block in blocks {
        let lines = block.split(separator: "\n").map { $0.drop(while: { $0 == " " || $0 == "\t" }) }
        func field(_ prefix: String) -> Substring? {
            lines.first { $0.hasPrefix(prefix) }?.dropFirst(prefix.count)
        }
        guard let cmd = field("cmd ") else { throw PackagingError("Cannot read load command in \(image.path)") }
        if portable && (cmd == "LC_BUILD_VERSION" || cmd.hasPrefix("LC_VERSION_MIN_")) {
            let modern = cmd == "LC_BUILD_VERSION"
            let platform = field("platform ")?.lowercased()
            guard (modern ? platform == "macos" || platform == "1" : cmd == "LC_VERSION_MIN_MACOSX"),
                  let minimum = field(modern ? "minos " : "version "), supportsMacOS14(minimum)
            else { throw PackagingError("\(image.path) does not support macOS 14.0") }
            macOSDeployment = true
        }
        guard cmd == "LC_RPATH" || cmd.hasSuffix("DYLIB") else { continue }
        guard let line = field(cmd == "LC_RPATH" ? "path " : "name "),
              let offset = line.range(of: " (offset ", options: .backwards), line.last == ")",
              Int(line[offset.upperBound...].dropLast()) != nil, offset.lowerBound != line.startIndex
        else { throw PackagingError("Cannot read \(cmd) in \(image.path)") }
        let name = String(line[..<offset.lowerBound])
        switch cmd {
        case "LC_RPATH": result.append(.rpath(name))
        case "LC_ID_DYLIB": result.append(.id(name))
        default: result.append(.dependency(name))
        }
    }
    if portable && !macOSDeployment { throw PackagingError("Missing macOS deployment target in \(image.path)") }
    return result
}

private struct ImageClosure {
    let source: URL, licenses: URL
    private(set) var names: [String] = []
    private(set) var originals: [String: URL] = [:]

    mutating func add(_ name: String, from file: URL) {
        if originals[name] == nil {
            originals[name] = file
            names.append(name)
        }
    }

    mutating func edits(for commands: [LoadCommand], in name: String, repairLegacy: Bool) throws -> [String] {
        var edits: [String] = [], loaderPath = false
        for command in commands {
            switch command {
            case let .rpath(path):
                if path == "@loader_path" { loaderPath = true }
                else if repairLegacy { edits += ["-delete_rpath", path] }
                else { throw PackagingError("Nonportable runpath in \(name): \(path)") }
            case let .id(id):
                let expected = "@rpath/" + name
                if id != expected {
                    guard repairLegacy else { throw PackagingError("Nonportable install name in \(name): \(id)") }
                    edits += ["-id", expected]
                }
            case let .dependency(path):
                if (path.hasPrefix("/usr/lib/") || path.hasPrefix("/System/Library/")) &&
                    !path.split(separator: "/").contains("..") { continue }
                if path.hasPrefix("@rpath/") || path.hasPrefix("@loader_path/") {
                    let dep = String(path.drop(while: { $0 != "/" }).dropFirst())
                    if originals[dep] == nil {
                        guard repairLegacy && isSSL(dep) else { throw PackagingError("Missing bundled dependency of \(name): \(path)") }
                        add(dep, from: source.appendingPathComponent(dep))
                    }
                } else {
                    // Only legacy builds may vendor these specific Homebrew libraries.
                    guard repairLegacy && isHomebrewSSL(path) else { throw PackagingError("Unbundled dependency of \(name): \(path)") }
                    let linked = URL(fileURLWithPath: path), file = linked.resolvingSymlinksInPath()
                    let dep = linked.lastPathComponent
                    if let other = originals[dep], try !sameFile(fileInfo(file), fileInfo(other)) {
                        throw PackagingError("Conflicting libraries for \(dep)")
                    }
                    add(dep, from: file)
                    let license = file.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("LICENSE.txt")
                    try copyContents(from: license, to: licenses.appendingPathComponent("OpenSSL-LICENSE.txt"), mode: 0o644)
                    edits += ["-change", path, "@rpath/" + dep]
                }
            }
        }
        if !loaderPath {
            guard repairLegacy else { throw PackagingError("Missing @loader_path runpath in \(name)") }
            edits += ["-add_rpath", "@loader_path"]
        }
        return edits
    }
}

func stageImages(_ args: [String]) throws {
    guard args.count >= 4, ["portable", "host-only"].contains(args[3]) else {
        throw PackagingError("Usage: runtime-tool stage SOURCE HELPERS LICENSES portable|host-only [IMAGE ...]")
    }
    let source = URL(fileURLWithPath: args[0], isDirectory: true)
    let helpers = URL(fileURLWithPath: args[1], isDirectory: true)
    let licenses = URL(fileURLWithPath: args[2], isDirectory: true)
    let hostOnly = args[3] == "host-only"
    var closure = ImageClosure(source: source, licenses: licenses)
    for name in args.dropFirst(4) {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains(where: \.isNewline) else {
            throw PackagingError("Expected a flat image name: \(name)")
        }
        closure.add(name, from: source.appendingPathComponent(name))
    }
    let rpc = "libggml-rpc.1.dylib", rpcFile = source.appendingPathComponent(rpc)
    if FileManager.default.fileExists(atPath: rpcFile.path) { closure.add(rpc, from: rpcFile) }

    let env = ProcessInfo.processInfo.environment
    let identity = env["CODESIGN_IDENTITY"].flatMap { $0.isEmpty ? nil : $0 } ?? "-"
    var signing = ["--force"]
    if identity != "-" { signing += ["--options", "runtime"] }
    if env["timestamp"] == "--timestamp=none" { signing.append("--timestamp=none") }
    signing += ["--sign", identity]

    var index = 0
    while index < closure.names.count {
        let name = closure.names[index], image = helpers.appendingPathComponent(name)
        index += 1
        try copyContents(from: closure.originals[name]!, to: image, mode: 0o755)
        try runTool("/usr/bin/lipo", [image.path, "-verify_arch", "arm64"])
        let commands = try loadCommands(image, portable: !hostOnly)
        let edits = try closure.edits(for: commands, in: name, repairLegacy: hostOnly)
        if !edits.isEmpty {
            try runTool("/usr/bin/install_name_tool", edits + [image.path])
            // Re-read the actual rewritten image and apply the strict linkage
            // checks without permitting more repairs or discovering new files.
            _ = try closure.edits(for: loadCommands(image, portable: !hostOnly), in: name, repairLegacy: false)
        }
        try runTool("/usr/bin/codesign", signing + [image.path])
    }
    if closure.names.contains(where: isSSL) {
        let license = licenses.appendingPathComponent("OpenSSL-LICENSE.txt")
        guard let info = try? fileInfo(license), info.st_mode & S_IFMT == S_IFREG else {
            throw PackagingError("Missing OpenSSL license for bundled libraries")
        }
    }
}
