import Darwin
import Foundation

private struct WorkspaceAccessError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// The descriptor is the capability. The selected path and name are for display only.
// Each operation owns its own cursor, including concurrent listings of the root.
final class WorkspaceFolder: @unchecked Sendable {
    let path: String
    let name: String
    private let root: Int32
    private let device: dev_t
    private let inode: ino_t

    // The old unsuffixed key had no owner. Never restore it for any model.
    private static func bookmarkKey(_ modelID: String) -> String { "WorkspaceFolderGrant.\(modelID)" }
    private static let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY | O_NOFOLLOW_ANY
    private static let maxFileBytes = 32 * 1024
    private static let denied = WorkspaceAccessError("Only visible local folders and ordinary, singly linked files in the approved folder are accessible. Links, special files, cloud placeholders and sensitive names are excluded.")
    private static let changed = WorkspaceAccessError("The workspace item changed during access. Try again.")
    private static let textOnly = WorkspaceAccessError("Only UTF-8 text without binary control characters, up to 32 KiB per file, can be read.")
    private static let bookmarkError = WorkspaceAccessError("The saved folder permission could not be verified. Choose the folder again.")
    private static let sensitiveNames: Set<String> = ["env", "shadow", "master.passwd", "passwd", "netrc", "auth.json", "authorized_keys", "known_hosts", "keychains", "kubeconfig", "application_default_credentials.json"]
    private static let sensitiveExtensions: Set<String> = ["env", "pem", "key", "p12", "pfx", "ppk", "jks", "keystore", "keychain", "keychain-db", "kdbx", "mobileprovision"]

    init(url: URL) throws {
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
        UserDefaults.standard.set(["bookmark": data, "identity": folder.identity, "path": folder.path] as [String: Any],
                                  forKey: bookmarkKey(modelID))
        return folder
    }

    static func restore(modelID: String) throws -> WorkspaceFolder? {
        guard !modelID.isEmpty else { throw bookmarkError }
        guard let record = UserDefaults.standard.object(forKey: bookmarkKey(modelID)) else { return nil }
        guard let grant = record as? [String: Any], let data = grant["bookmark"] as? Data,
              let path = grant["path"] as? String, let identity = grant["identity"] as? String else { throw bookmarkError }
        var stale = false
        let url: URL
        do { url = try URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale) }
        catch { throw bookmarkError }
        guard !stale, url.path == path else { throw bookmarkError }
        let folder = try WorkspaceFolder(url: url)
        // A bookmark may resolve by path after deletion. Never silently grant its replacement.
        guard folder.identity == identity else { throw bookmarkError }
        return folder
    }

    static func forget(modelID: String) { UserDefaults.standard.removeObject(forKey: bookmarkKey(modelID)) }

    // Library rows can show the last approval without resolving or opening anything.
    static func savedPath(modelID: String) -> String? {
        guard !modelID.isEmpty,
              let path = UserDefaults.standard.dictionary(forKey: bookmarkKey(modelID))?["path"] as? String,
              allowedPath(path) else { return nil }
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
}
