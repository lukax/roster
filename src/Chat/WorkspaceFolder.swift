import Darwin
import Foundation

// Tool preferences belong to the model. Creating a file is never a saved grant.
enum ModelToolAccess {
    case fetch, read, fileRequests

    static func fetchEnabled(_ modelID: String) -> Bool {
        UserDefaults.standard.object(forKey: "ModelFetchEnabled.\(modelID)") as? Bool ?? true
    }

    static func readEnabled(_ modelID: String) -> Bool {
        UserDefaults.standard.object(forKey: "ModelWorkspaceReadEnabled.\(modelID)") as? Bool ?? true
    }

    static func computerUseDisabled(_ modelID: String) -> Bool {
        UserDefaults.standard.bool(forKey: "ModelComputerUseDisabled.\(modelID)")
    }

    static func setComputerUseDisabled(_ disabled: Bool, for modelID: String) {
        UserDefaults.standard.set(disabled, forKey: "ModelComputerUseDisabled.\(modelID)")
    }

    static func screenshotsDisabled(_ modelID: String) -> Bool {
        UserDefaults.standard.bool(forKey: "ModelScreenshotsDisabled.\(modelID)")
    }

    static func setScreenshotsDisabled(_ disabled: Bool, for modelID: String) {
        UserDefaults.standard.set(disabled, forKey: "ModelScreenshotsDisabled.\(modelID)")
    }

    static func setFetchEnabled(_ enabled: Bool, for modelID: String) {
        UserDefaults.standard.set(enabled, forKey: "ModelFetchEnabled.\(modelID)")
    }

    static func setReadEnabled(_ enabled: Bool, for modelID: String) {
        UserDefaults.standard.set(enabled, forKey: "ModelWorkspaceReadEnabled.\(modelID)")
    }

    static func forget(_ modelID: String) {
        UserDefaults.standard.removeObject(forKey: "ModelFetchEnabled.\(modelID)")
        UserDefaults.standard.removeObject(forKey: "ModelWorkspaceReadEnabled.\(modelID)")
        UserDefaults.standard.removeObject(forKey: "ModelComputerUseDisabled.\(modelID)")
        UserDefaults.standard.removeObject(forKey: "ModelScreenshotsDisabled.\(modelID)")
    }
}

private struct WorkspaceAccessError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// The descriptor is the capability. A path check can veto a write, never authorize it.
// Each operation owns its own cursor, including concurrent listings of the root.
final class WorkspaceFolder: @unchecked Sendable {
    let path: String
    let name: String
    // A new approval, even at the same path, must not inherit an earlier grant’s chat.
    let grantID: UUID
    private let root: Int32
    private let device: dev_t
    private let inode: ino_t

    private static let accessKey = "WorkspaceFolderAccessEnabled"
    static var accessEnabled: Bool {
        get { UserDefaults.standard.object(forKey: accessKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: accessKey) }
    }

    // The old unsuffixed key had no owner. Never restore it for any model.
    private static func bookmarkKey(_ modelID: String) -> String { "WorkspaceFolderGrant.\(modelID)" }
    private static let disabled = "disabled"
    static let sharedURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Models", isDirectory: true).appendingPathComponent("shared", isDirectory: true)
    private static let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY | O_NOFOLLOW_ANY
    private static let maxFileBytes = 32 * 1024
    private static let maxNewFileBytes = 8 * 1024
    private static let denied = WorkspaceAccessError("Only visible local folders and ordinary, singly linked files in the approved folder are accessible. Links, special files, cloud placeholders and sensitive names are excluded.")
    private static let changed = WorkspaceAccessError("The workspace item changed during access. Try again.")
    private static let textOnly = WorkspaceAccessError("Only UTF-8 text without binary control characters, up to 32 KiB per file, can be read.")
    private static let creationNameError = WorkspaceAccessError("Use one visible, non-sensitive filename ending in .txt or .md, directly in the approved folder.")
    private static let creationTextError = WorkspaceAccessError("Use at most 8 KiB of UTF-8 text, without binary or hidden formatting controls.")
    private static let creationError = WorkspaceAccessError("Could not safely create a private file on this volume.")
    private static let bookmarkError = WorkspaceAccessError("The saved folder permission could not be verified. Choose the folder again.")
    private static let sensitiveNames: Set<String> = ["env", "shadow", "master.passwd", "passwd", "netrc", "auth.json", "authorized_keys", "known_hosts", "keychains", "kubeconfig", "application_default_credentials.json"]
    private static let sensitiveExtensions: Set<String> = ["env", "pem", "key", "p12", "pfx", "ppk", "jks", "keystore", "keychain", "keychain-db", "kdbx", "mobileprovision"]

    init(url: URL, grantID: UUID = UUID()) throws {
        self.grantID = grantID
        let path = url.path
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              Self.allowedPath(path) else { throw Self.denied }
        let (fd, info) = try Self.localAccess { () throws -> (Int32, stat) in
            let fd = url.withUnsafeFileSystemRepresentation { ptr in
                ptr.map { Darwin.open($0, Self.flags | O_DIRECTORY) } ?? -1
            }
            guard fd >= 0 else { throw Self.denied }
            var info = stat(), volume = statfs()
            guard fstat(fd, &info) == 0, Self.visible(info), fstatfs(fd, &volume) == 0,
                  volume.f_flags & UInt32(MNT_LOCAL) != 0 else { close(fd); throw Self.denied }
            return (fd, info)
        }
        root = fd
        device = info.st_dev
        inode = info.st_ino
        self.path = path
        name = url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent
    }

    deinit { close(root) }

    static func grant(_ url: URL, modelID: String) throws -> WorkspaceFolder {
        guard !modelID.isEmpty else { throw bookmarkError }
        let folder = try WorkspaceFolder(url: url)
        let data: Data
        do { data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) }
        catch { throw bookmarkError }
        UserDefaults.standard.set(["bookmark": data, "identity": folder.identity, "path": folder.path, "grantID": folder.grantID.uuidString] as [String: Any],
                                  forKey: bookmarkKey(modelID))
        return folder
    }

    // Only a first Workspace session provisions the default. Create through
    // verified parent descriptors: a linked ~/Models must never redirect mkdir.
    static func grantDefault(modelID: String) throws -> WorkspaceFolder {
        for url in [sharedURL.deletingLastPathComponent(), sharedURL] {
            let parent = try WorkspaceFolder(url: url.deletingLastPathComponent())
            guard mkdirat(parent.root, url.lastPathComponent, 0o700) == 0 || errno == EEXIST else {
                throw WorkspaceAccessError("Couldn’t create \(url.path). Choose another Workspace folder.")
            }
        }
        return try grant(sharedURL, modelID: modelID)
    }

    static func restore(modelID: String) throws -> WorkspaceFolder? {
        guard accessEnabled else { return nil }
        guard !modelID.isEmpty else { throw bookmarkError }
        guard let record = UserDefaults.standard.object(forKey: bookmarkKey(modelID)) else {
            return try grantDefault(modelID: modelID)
        }
        if record as? String == disabled { return nil }
        guard let grant = record as? [String: Any], let data = grant["bookmark"] as? Data,
              let path = grant["path"] as? String, let identity = grant["identity"] as? String else { throw bookmarkError }
        var stale = false
        let url: URL
        do { url = try URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale) }
        catch { throw bookmarkError }
        guard !stale, url.path == path else { throw bookmarkError }
        let grantID = (grant["grantID"] as? String).flatMap(UUID.init(uuidString:))
        let folder = try WorkspaceFolder(url: url, grantID: grantID ?? UUID())
        // A bookmark may resolve by path after deletion. Never silently grant its replacement.
        guard folder.identity == identity else { throw bookmarkError }
        if grantID == nil {
            var upgraded = grant
            upgraded["grantID"] = folder.grantID.uuidString
            UserDefaults.standard.set(upgraded, forKey: bookmarkKey(modelID))
        }
        return folder
    }

    static func forget(modelID: String) {
        guard !modelID.isEmpty else { return }
        UserDefaults.standard.set(disabled, forKey: bookmarkKey(modelID))
    }

    // Reporting the configured path never creates a directory or opens a grant.
    static func configuredPath(modelID: String) -> String? {
        guard !modelID.isEmpty, accessEnabled else { return nil }
        guard let record = UserDefaults.standard.object(forKey: bookmarkKey(modelID)) else { return sharedURL.path }
        guard let path = (record as? [String: Any])?["path"] as? String, allowedPath(path) else { return nil }
        return path
    }

    private var identity: String { "\(device):\(inode)" }

    private static func allowedPath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.utf8.contains(0) && path.split(separator: "/").allSatisfy { allowedName(String($0)) }
    }

    private static func visible(_ info: stat) -> Bool {
        info.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0
    }

    private static func allowedName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 255, !name.hasPrefix("."),
              !name.contains("\\"), !name.contains(":"),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) else { return false }
        let lower = name.lowercased()
        guard !sensitiveNames.contains(lower), !lower.hasPrefix("id_rsa"), !lower.hasPrefix("id_dsa"),
              !lower.hasPrefix("id_ed25519"), !lower.hasPrefix("id_ecdsa"), !lower.contains("credential"),
              !lower.contains("secret"), !lower.contains("password"), !lower.contains("private_key"),
              !lower.contains("access_token") else { return false }
        return !lower.split(separator: ".").contains { sensitiveExtensions.contains(String($0)) }
    }

    // Do not let reading an evicted file implicitly download it, even if its state
    // changes between the metadata check and read. This scope never suspends.
    private static func localAccess<T>(_ body: () throws -> T) throws -> T {
        guard accessEnabled else { throw WorkspaceAccessError("Workspace folder access is turned off in Settings.") }
        let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, scope = IOPOL_SCOPE_THREAD
        let old = getiopolicy_np(kind, scope)
        guard old >= 0, setiopolicy_np(kind, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else { throw denied }
        defer { _ = setiopolicy_np(kind, scope, old) }
        return try body()
    }

    private static func checkTime(_ start: UInt64) throws {
        guard DispatchTime.now().uptimeNanoseconds - start < 1_000_000_000 else {
            throw WorkspaceAccessError("Workspace access exceeded the one-second I/O budget.")
        }
    }

    private func accessible(_ info: stat, directory: Bool) -> Bool {
        guard info.st_dev == device, Self.visible(info) else { return false }
        let type = info.st_mode & S_IFMT
        return directory ? type == S_IFDIR : (type == S_IFREG && info.st_nlink == 1)
    }

    private func openItem(_ path: String, directory: Bool, start: UInt64) throws -> (Int32, stat) {
        guard !path.isEmpty, path.utf8.prefix(1025).count <= 1024 else { throw Self.denied }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard (directory && path == ".") || (parts.count <= 16 && parts.allSatisfy({ Self.allowedName(String($0)) })) else {
            throw WorkspaceAccessError("Use '.' for the root or a relative path of at most 16 visible, non-sensitive components (1,024 bytes total). Absolute paths, '.', '..' and empty components are not allowed inside paths.")
        }
        var parent = root
        defer { if parent != root { close(parent) } }
        for part in parts.dropLast() {
            try Self.checkTime(start)
            let next = openat(parent, String(part), Self.flags | O_DIRECTORY)
            guard next >= 0 else { throw Self.denied }
            if parent != root { close(parent) }
            parent = next
            var info = stat()
            guard fstat(next, &info) == 0, accessible(info, directory: true) else { throw Self.denied }
        }
        var before = stat()
        guard let leaf = parts.last, fstatat(parent, String(leaf), &before, AT_SYMLINK_NOFOLLOW) == 0,
              accessible(before, directory: directory) else { throw Self.denied }
        // Re-anchor the final lookup at the approved descriptor rather than trusting a
        // parent that might have been moved. NOFOLLOW_ANY covers the complete walk.
        let fd = openat(root, path, Self.flags | (directory ? O_DIRECTORY : 0))
        guard fd >= 0 else { throw Self.denied }
        var info = stat()
        guard fstat(fd, &info) == 0, accessible(info, directory: directory), info.st_ino == before.st_ino else {
            close(fd); throw Self.changed
        }
        return (fd, info)
    }

    func list(_ path: String) throws -> String {
        try Self.localAccess {
            let start = DispatchTime.now().uptimeNanoseconds
            let (fd, _) = try openItem(path, directory: true, start: start)
            guard let stream = fdopendir(fd) else { close(fd); throw Self.denied }
            defer { closedir(stream) } // owns fd
            var names = [String](), scanned = 0, bytes = 0
            while scanned < 256 && names.count < 80 {
                try Self.checkTime(start)
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else { throw Self.denied }
                    try Self.checkTime(start)
                    return names.isEmpty ? "(No accessible entries.)" : names.sorted().joined(separator: "\n")
                }
                scanned += 1
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
                guard let name, Self.allowedName(name) else { continue }
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                let isDirectory = info.st_mode & S_IFMT == S_IFDIR
                guard accessible(info, directory: isDirectory) else { continue }
                bytes += length + (isDirectory ? 2 : 1)
                guard bytes <= 8000 else { break }
                names.append(isDirectory ? name + "/" : name)
            }
            try Self.checkTime(start)
            return (names.sorted() + ["(Listing limited to 80 results, 8,000 bytes of names, or 256 inspected entries.)"]).joined(separator: "\n")
        }
    }

    func read(_ path: String) throws -> String {
        try Self.localAccess {
            let start = DispatchTime.now().uptimeNanoseconds
            let (fd, info) = try openItem(path, directory: false, start: start)
            defer { close(fd) }
            guard info.st_size >= 0, info.st_size <= Self.maxFileBytes else { throw Self.textOnly }
            let size = Int(info.st_size)
            return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: size) { buffer in
                var offset = 0
                while offset < size {
                    try Self.checkTime(start)
                    let count = Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), min(8192, size - offset))
                    guard count > 0 else { throw Self.changed }
                    offset += count
                }
                var after = stat()
                guard fstat(fd, &after) == 0, accessible(after, directory: false), after.st_size == info.st_size,
                      after.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec, after.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else { throw Self.changed }
                try Self.checkTime(start)
                guard let text = String(bytes: buffer, encoding: .utf8), !text.unicodeScalars.contains(where: {
                    $0.value != 9 && $0.value != 10 && $0.value != 13 && ($0.value < 32 || (127...159).contains($0.value))
                }) else { throw Self.textOnly }
                return text
            }
        }
    }

    static func validateNewTextFile(name: String, content: String) throws {
        let scalars = name.unicodeScalars
        guard name.utf8.prefix(256).count <= 255, let first = scalars.first, first != ".",
              !CharacterSet.whitespacesAndNewlines.contains(first),
              !scalars.contains(where: {
                  $0 == "/" || $0 == "\\" || $0 == ":" || $0.properties.isDefaultIgnorableCodePoint
              }), allowedName(name), let dot = name.lastIndex(of: ".") else { throw creationNameError }
        let ext = name[name.index(after: dot)...].lowercased()
        guard (ext == "txt" || ext == "md"), allowedName(String(name[..<dot])) else { throw creationNameError }

        guard content.utf8.prefix(maxNewFileBytes + 1).count <= maxNewFileBytes else { throw creationTextError }
        // Allow ordinary line endings and tabs, but not a bare CR that could
        // redraw a line, bidi overrides, or other invisible formatting controls.
        var previousCR = false
        for scalar in content.unicodeScalars {
            if previousCR && scalar != "\n" { throw creationTextError }
            previousCR = scalar == "\r"
            if previousCR || scalar == "\n" || scalar == "\t" { continue }
            if CharacterSet.controlCharacters.contains(scalar) || scalar.properties.isNoncharacterCodePoint {
                throw creationTextError
            }
        }
        if previousCR { throw creationTextError }
    }

    private func verifyCreationRoot() throws {
        let current = Darwin.open(path, Self.flags | O_DIRECTORY)
        guard current >= 0 else { throw Self.changed }
        defer { close(current) }
        var info = stat()
        guard fstat(current, &info) == 0, accessible(info, directory: true), info.st_ino == inode else {
            throw Self.changed
        }
    }

    func createNewTextFile(name: String, content: String) throws {
        try Self.validateNewTextFile(name: name, content: content)
        try Self.localAccess {
            let start = DispatchTime.now().uptimeNanoseconds
            try verifyCreationRoot()
            // Stage privately on the destination volume. Never use a source name
            // in the shared directory: another writer could substitute that name.
            let stage = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                    appropriateFor: URL(fileURLWithPath: path, isDirectory: true), create: true)
            defer { _ = rmdir(stage.path) } // Never recursively remove a staging directory.
            let staging = Darwin.open(stage.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)
            guard staging >= 0 else { throw Self.creationError }
            defer { close(staging) }
            var dir = stat()
            guard fstat(staging, &dir) == 0, dir.st_dev == device, dir.st_uid == geteuid(),
                  dir.st_mode & 0o022 == 0 else { throw Self.creationError }

            try Self.checkTime(start)
            let temporary = "contents"
            let fd = openat(staging, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
            guard fd >= 0 else { throw Self.creationError }
            var published = false
            defer { if !published { _ = unlinkat(staging, temporary, 0) } }
            var closed = false
            defer { if !closed { close(fd) } }
            var info = stat()
            guard fstat(fd, &info) == 0, accessible(info, directory: false), info.st_mode & 0o7777 == 0o600 else {
                throw Self.creationError
            }

            var text = content
            try text.withUTF8 { bytes in
                var offset = 0
                while offset < bytes.count {
                    try Self.checkTime(start)
                    let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    guard count > 0 else { throw Self.creationError }
                    offset += count
                }
            }
            closed = true
            guard close(fd) == 0 else { throw Self.creationError }
            try verifyCreationRoot()
            try Self.checkTime(start)
            guard renameatx_np(staging, temporary, root, name, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)) == 0 else {
                if errno == EEXIST { throw WorkspaceAccessError("A workspace item already uses that filename. Nothing was replaced.") }
                throw Self.creationError
            }
            published = true
        }
    }
}
