import Foundation
import CryptoKit
import Darwin

struct HubFile: Sendable, Codable {
    let path: String
    let bytes: Int64
}

struct HubRevision: Sendable, Codable {
    let repo: String
    let sha: String
    let files: [HubFile]
}

private struct HubError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// Only the Hub itself may receive the user's token, never its CDN redirects.
private class HubRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, url.scheme == "https" else { completionHandler(nil); return }
        var next = request
        if url.host != "huggingface.co" || (url.port ?? 443) != 443 { next.setValue(nil, forHTTPHeaderField: "Authorization") }
        for header in ["Range", "Accept-Encoding"] {
            if let value = task.originalRequest?.value(forHTTPHeaderField: header) { next.setValue(value, forHTTPHeaderField: header) }
        }
        completionHandler(next)
    }
}

private func checkResponse(_ response: URLResponse?, for item: String) throws {
    guard let http = response as? HTTPURLResponse else { throw HubError("No HTTP response for \(item).") }
    switch http.statusCode {
    case 200: return
    case 401, 403: throw HubError("Access denied for \(item). For gated or private models, authorize your account on Hugging Face and sign in locally with hf auth login.")
    case 404: throw HubError("\(item) was not found on Hugging Face.")
    case 429: throw HubError("Hugging Face rate limit reached. Try again later.")
    default: throw HubError("Hugging Face returned HTTP \(http.statusCode) for \(item).")
    }
}

// Cancellation can arrive before the URLSession task is created. Always start/complete that
// task, and only release its writer after the delegate has received its terminal callback.
private final class HubCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func start(_ task: URLSessionTask) {
        lock.withLock {
            self.task = task
            task.resume()
            if cancelled { task.cancel() }
        }
    }
    func cancel() {
        lock.withLock { cancelled = true; task?.cancel() }
    }
}

// All receiver callbacks run on the session's serial delegate queue.
private final class HubReceiver: HubRedirects, URLSessionDataDelegate, @unchecked Sendable {
    let file: HubFile, handle: FileHandle
    let saved: Int64, start: Int64
    let cancellation: HubCancellation
    let done: CheckedContinuation<Void, Error>
    let update: @Sendable (Int64) -> Void
    var position: Int64 = 0
    var accepted = false
    var lastUpdate: TimeInterval = 0
    var failure: Error?

    init(_ file: HubFile, handle: FileHandle, saved: Int64, start: Int64, cancellation: HubCancellation,
         done: CheckedContinuation<Void, Error>, update: @escaping @Sendable (Int64) -> Void) {
        self.file = file; self.handle = handle; self.saved = saved; self.start = start
        self.cancellation = cancellation; self.done = done; self.update = update
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse else { throw HubError("No HTTP response for \(file.path).") }
            let range = http.value(forHTTPHeaderField: "Content-Range")
            if http.statusCode == 206 {
                guard saved > 0, range?.lowercased() == "bytes \(start)-\(file.bytes - 1)/\(file.bytes)" else {
                    throw HubError("Invalid Content-Range for \(file.path).")
                }
                position = start
            } else {
                try checkResponse(http, for: file.path)
                guard range == nil else { throw HubError("Unexpected Content-Range on a full response for \(file.path).") }
                position = 0
            }
            if let encoding = http.value(forHTTPHeaderField: "Content-Encoding"), encoding.lowercased() != "identity" {
                throw HubError("Unexpected content encoding for \(file.path).")
            }
            if let length = http.value(forHTTPHeaderField: "Content-Length") {
                guard length.utf8.allSatisfy({ (48...57).contains($0) }), Int64(length) == file.bytes - position else {
                    throw HubError("Unexpected Content-Length for \(file.path).")
                }
            }
            try handle.seek(toOffset: UInt64(position))
            accepted = true
            completionHandler(.allow)
        } catch { failure = error; completionHandler(.cancel) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard accepted, failure == nil, !cancellation.isCancelled else { return }
        do {
            guard Int64(data.count) <= file.bytes - position else { throw HubError("\(file.path) exceeds its advertised size.") }
            // A server can ignore Range and return 200. Compare its prefix in place rather
            // than truncating verified progress, double-allocating the file, or appending twice.
            let overlap = Int(min(Int64(data.count), max(0, saved - position)))
            if overlap > 0 {
                guard let prior = try handle.read(upToCount: overlap), prior == data.prefix(overlap) else {
                    throw HubError("The response differs from the saved partial for \(file.path).")
                }
            }
            if overlap < data.count { try handle.write(contentsOf: data.dropFirst(overlap)) }
            position += Int64(data.count)
            let now = ProcessInfo.processInfo.systemUptime
            if position > saved, now - lastUpdate >= 0.3 { lastUpdate = now; update(position) }
        } catch let writeError {
            // A response that violates its byte limit must not become a resumable prefix.
            do { try handle.truncate(atOffset: UInt64(saved)); failure = writeError }
            catch { failure = error }
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if cancellation.isCancelled { done.resume(throwing: CancellationError()) }
        else if let cause = failure ?? error { done.resume(throwing: cause) }
        else if !accepted || position != file.bytes { done.resume(throwing: HubError("Incomplete download of \(file.path).")) }
        else { done.resume() }
    }
}

enum Hub {
    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static let models = home.appendingPathComponent("Models", isDirectory: true)
    private static let componentChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    private static let repoChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._")
    private static let splitName = try! NSRegularExpression(pattern: #"^(.+-)([0-9]+)(-of-([0-9]+)\.gguf)$"#, options: [.caseInsensitive])

    private static func validate(_ path: String) throws -> [String] {
        let parts = path.components(separatedBy: "/")
        for part in parts {
            guard !part.isEmpty, part != ".", part != "..", part.utf8.count <= 255,
                  part.rangeOfCharacter(from: .controlCharacters) == nil, !part.contains("\\"), !part.contains(":") else {
                throw HubError("Unsafe file or repository path: \(path)")
            }
        }
        return parts
    }

    private static func repoParts(_ repo: String, allowAlias: Bool = false) throws -> [String] {
        let parts = try validate(repo)
        guard (parts.count == 2 || (allowAlias && parts.count == 1)),
              parts.allSatisfy({ $0.rangeOfCharacter(from: repoChars.inverted) == nil }) else { throw HubError("Expected a Hugging Face owner/repository ID.") }
        return parts
    }

    private static func token() -> String? {
        let env = ProcessInfo.processInfo.environment
        let hfHome = env["HF_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".cache/huggingface")
        let location = env["HF_TOKEN_PATH"].map { URL(fileURLWithPath: $0) } ?? hfHome.appendingPathComponent("token")
        let token = (env["HF_TOKEN"] ?? (try? String(contentsOf: location, encoding: .utf8)))?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let token, !token.isEmpty, token.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return token
    }

    private static func request(_ parts: [String], _ query: [URLQueryItem] = [], token: String?) throws -> URLRequest {
        var url = URLComponents()
        url.scheme = "https"; url.host = "huggingface.co"
        url.percentEncodedPath = "/" + (try parts.map { part in
            guard let encoded = part.addingPercentEncoding(withAllowedCharacters: componentChars) else { throw HubError("Invalid Hub URL component.") }
            return encoded
        }).joined(separator: "/")
        if !query.isEmpty { url.queryItems = query }
        guard let address = url.url else { throw HubError("Invalid Hub URL.") }
        var req = URLRequest(url: address)
        if let token { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        return req
    }

    private static func session(delegate: HubRedirects, configuration config: URLSessionConfiguration = .ephemeral) -> URLSession {
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 120
        // The request timeout is for idle connections; a single shard can take hours.
        config.timeoutIntervalForResource = 7 * 24 * 60 * 60
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    private static func metadata<T: Decodable>(_ parts: [String], _ query: [URLQueryItem], as type: T.Type) async throws -> T {
        let session = session(delegate: HubRedirects()); defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request(parts, query, token: token()))
        try checkResponse(response, for: parts.count == 2 ? "model search" : parts.dropFirst(2).joined(separator: "/"))
        return try JSONDecoder().decode(type, from: data)
    }

    static func search(_ query: String) async throws -> [String] {
        struct Hit: Decodable { let id: String }
        var parameters = [URLQueryItem(name: "sort", value: "downloads"), URLQueryItem(name: "direction", value: "-1"), URLQueryItem(name: "limit", value: "60")]
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !term.isEmpty { parameters.append(URLQueryItem(name: "search", value: term)) }
        return try await metadata(["api", "models"], parameters, as: [Hit].self).map(\.id)
    }

    static func files(_ repo: String) async throws -> HubRevision {
        struct Info: Decodable {
            struct Sibling: Decodable { let rfilename: String; let size: Int64 }
            let id: String; let sha: String; let siblings: [Sibling]
        }
        let info = try await metadata(["api", "models"] + repoParts(repo, allowAlias: true), [.init(name: "blobs", value: "true")], as: Info.self)
        _ = try repoParts(info.id)
        try checkSHA(info.sha)
        return HubRevision(repo: info.id, sha: info.sha, files: info.siblings.map { HubFile(path: $0.rfilename, bytes: $0.size) })
    }

    private static func checkSHA(_ sha: String) throws {
        guard sha.utf8.count == 40, sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw HubError("Hugging Face did not return a pinned commit.") }
    }

    private struct Shard {
        let family: String, index: Int, total: Int
    }

    private static func shard(_ path: String) throws -> Shard? {
        let text = path as NSString
        guard let match = splitName.firstMatch(in: path, range: NSRange(location: 0, length: text.length)) else { return nil }
        guard let index = Int(text.substring(with: match.range(at: 2))), let total = Int(text.substring(with: match.range(at: 4))), (1...max(1, total)).contains(index), total > 0 else { throw HubError("Invalid GGUF shard name: \(path)") }
        return Shard(family: text.substring(with: match.range(at: 1)) + text.substring(with: match.range(at: 3)), index: index, total: total)
    }

    // Do not traverse symlinks, including dangling ones, in any installation or registry path.
    private static func info(_ url: URL) throws -> stat? {
        let parent = try openDirectory(url.deletingLastPathComponent())
        defer { try? parent.close() }
        var result = stat()
        if fstatat(parent.fileDescriptor, url.lastPathComponent, &result, AT_SYMLINK_NOFOLLOW) == 0 { return result }
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private static func openDirectory(_ url: URL) throws -> FileHandle {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw posixError() }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func directory(_ url: URL) throws {
        let parent = try openDirectory(url.deletingLastPathComponent())
        defer { try? parent.close() }
        if mkdirat(parent.fileDescriptor, url.lastPathComponent, 0o700) != 0 && errno != EEXIST { throw posixError() }
        try openDirectory(url).close()
    }

    private static func existingSize(_ url: URL) throws -> Int64? {
        guard let attrs = try info(url) else { return nil }
        guard (attrs.st_mode & S_IFMT) == S_IFREG, attrs.st_nlink == 1 else { throw HubError("Refusing to use linked or non-regular file: \(url.path)") }
        return attrs.st_size
    }

    private static let stageName = ".localmodels-partials"

    private static func partialName(repo: [String], sha: String, file: HubFile) -> String {
        // None of these validated fields can contain NUL. Include the exact UTF-8 spelling.
        let identity = (repo + [sha, file.path, String(file.bytes)]).joined(separator: "\0")
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined() + ".part"
    }

    private static func download(_ file: HubFile, _ dest: URL, stage: FileHandle, name: String, saved: Int64,
                                 request: URLRequest, configuration: URLSessionConfiguration,
                                 update: @escaping @Sendable (Int64) -> Void) async throws {
        let stageFD = stage.fileDescriptor
        let fd = openat(stageFD, name, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var opened = stat()
        guard fstat(fd, &opened) == 0 else { throw posixError() }
        guard (opened.st_mode & S_IFMT) == S_IFREG, opened.st_nlink == 1, opened.st_uid == geteuid(),
              opened.st_mode & 0o022 == 0, opened.st_size == saved else { throw HubError("Unsafe or changed partial for \(file.path).") }

        // Even a full-sized partial might have been interrupted before transport completion.
        // Request and compare its last byte before publication; never send bytes=<length>-.
        let start = min(saved, max(0, file.bytes - 1))
        var req = request
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if saved > 0 { req.setValue("bytes=\(start)-", forHTTPHeaderField: "Range") }
        let cancellation = HubCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                let receiver = HubReceiver(file, handle: handle, saved: saved, start: start, cancellation: cancellation, done: done, update: update)
                let session = session(delegate: receiver, configuration: configuration)
                cancellation.start(session.dataTask(with: req))
                session.finishTasksAndInvalidate()
            }
        } onCancel: { cancellation.cancel() }

        try Task.checkCancellation()
        try handle.synchronize()
        var current = stat()
        guard fstatat(stageFD, name, &current, AT_SYMLINK_NOFOLLOW) == 0, current.st_ino == opened.st_ino,
              current.st_dev == opened.st_dev, current.st_nlink == 1, current.st_size == file.bytes else {
            throw HubError("Partial changed during download: \(file.path)")
        }
        let parent = try openDirectory(dest.deletingLastPathComponent())
        defer { try? parent.close() }
        try Task.checkCancellation()
        guard renameatx_np(stageFD, name, parent.fileDescriptor, dest.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else { throw posixError() }
    }

    struct Transfer: Sendable, Codable {
        let file: String
        let received: Int64, total: Int64
        var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }
        var amount: String { "\(Hub.size(received)) / \(Hub.size(total))" }
    }
    static func installStarter(_ model: StarterModel, progress: @escaping @Sendable (Transfer) -> Void) async throws -> URL {
        let repo = try repoParts(model.repo)
        try checkSHA(model.revision)
        guard try validate(model.folder).count == 1, !model.artifacts.isEmpty else { throw HubError("Invalid starter model layout.") }
        let root = models.appendingPathComponent(model.folder, isDirectory: true)
        try directory(models); try directory(root)
        let files = model.artifacts.map { HubFile(path: $0.file, bytes: $0.bytes) }
        try await fetch(files, repo: repo, sha: model.revision, root: root, progress: progress)
        // Starters are already in the app's catalog; only custom Hub entries need registration.
        return root
    }

    static func install(_ revision: HubRevision, paths: [String], progress: @escaping @Sendable (Transfer) -> Void) async throws -> URL {
        let repo = try repoParts(revision.repo)
        try checkSHA(revision.sha)
        var wanted = Set(paths), families = [String: [HubFile]](), shards = [String: Shard]()
        var names = Set<String>()
        for file in revision.files {
            guard names.insert(file.path).inserted, file.bytes >= 0 else { throw HubError("Invalid file metadata: \(file.path)") }
            if let piece = try shard(file.path) { shards[file.path] = piece; families[piece.family, default: []].append(file) }
        }
        if wanted.isEmpty { wanted = names }
        guard wanted.isSubset(of: names), !wanted.isEmpty else { throw HubError("No matching files at the selected revision.") }
        for family in Set(wanted.compactMap { shards[$0]?.family }) {
            wanted.formUnion(families[family, default: []].map(\.path))
        }

        var root = models
        try directory(root)
        for component in ["Hub"] + repo + [revision.sha] { root.appendPathComponent(component, isDirectory: true); try directory(root) }
        let files = revision.files.filter { wanted.contains($0.path) }
        try await fetch(files, repo: repo, sha: revision.sha, root: root, namespace: revision.files, progress: progress)
        for file in files where file.path.lowercased().hasSuffix(".gguf") {
            let url = root.appendingPathComponent(file.path)
            guard !url.lastPathComponent.lowercased().contains("mmproj") else { continue }
            let piece = shards[file.path]
            if let piece {
                guard piece.index == 1, let members = families[piece.family], members.count == piece.total,
                      Set(members.compactMap { shards[$0.path]?.index }).count == piece.total else { continue }
            }
            guard GGUF.isEntrypoint(url, parts: piece?.total ?? 1) else { continue }
            try register(url, name: "\(revision.repo) · \(file.path) (\(revision.sha.prefix(8)))")
        }
        return root
    }

    static func fetch(_ files: [HubFile], repo: [String], sha: String, root: URL,
                      namespace: [HubFile]? = nil, configuration: URLSessionConfiguration = .ephemeral,
                      progress: @escaping @Sendable (Transfer) -> Void) async throws {
        let staging = root.appendingPathComponent(stageName, isDirectory: true)
        try directory(staging)
        let stage = try openDirectory(staging)
        defer { try? stage.close() }
        var attrs = stat()
        guard fstat(stage.fileDescriptor, &attrs) == 0, attrs.st_uid == geteuid(), attrs.st_mode & 0o077 == 0 else {
            throw HubError("Unsafe partial directory: \(staging.path)")
        }
        let lockFD = openat(stage.fileDescriptor, ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw posixError() }
        defer { Darwin.close(lockFD) }
        guard fstat(lockFD, &attrs) == 0, (attrs.st_mode & S_IFMT) == S_IFREG, attrs.st_nlink == 1,
              attrs.st_uid == geteuid() else { throw HubError("Unsafe download lock in \(staging.path).") }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw HubError("Another download is using \(root.path).") }
        var pending = [(file: HubFile, dest: URL, name: String, saved: Int64, index: Int)]()
        var total: Int64 = 0, required: Int64 = 0
        var seen = [String: (spelling: String, isDirectory: Bool)]()
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            guard file.bytes >= 0 else { throw HubError("Invalid file size: \(file.path)") }
            let components = try validate(file.path)
            guard components[0].caseInsensitiveCompare(stageName) != .orderedSame else { throw HubError("Reserved installation path: \(file.path)") }
            var dest = root
            for (i, component) in components.enumerated() {
                let isDirectory = i + 1 < components.count
                dest.appendPathComponent(component, isDirectory: isDirectory)
                let spelling = dest.path, key = spelling.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                if let other = seen[key] {
                    guard other.spelling.utf8.elementsEqual(spelling.utf8), other.isDirectory, isDirectory else {
                        throw HubError("Paths collide on macOS: \(other.spelling) and \(spelling)")
                    }
                } else {
                    seen[key] = (spelling, isDirectory)
                    if isDirectory { try directory(dest) }
                }
            }
            let (sum, overflow) = total.addingReportingOverflow(file.bytes)
            guard !overflow else { throw HubError("This selection is too large.") }
            total = sum
            if let size = try existingSize(dest) {
                guard size == file.bytes else { throw HubError("Refusing to overwrite an existing file of a different size: \(dest.path)") }
            } else {
                let name = partialName(repo: repo, sha: sha, file: file)
                let saved = try existingSize(staging.appendingPathComponent(name)) ?? 0
                guard saved <= file.bytes else { throw HubError("Oversized partial for \(file.path).") }
                required += file.bytes - saved
                pending.append((file, dest, name, saved, index))
            }
        }
        // Look for unselected aliases too. Two separate selections must not silently reuse
        // different same-sized objects named Weights.bin and weights.bin on a default APFS volume.
        if let namespace, namespace.count > files.count {
            let selected = Set(files.map(\.path))
            for other in namespace where !selected.contains(other.path) {
                let components = other.path.components(separatedBy: "/")
                var path = root.path
                for (i, component) in components.enumerated() {
                    path += "/" + component
                    let key = path.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                    guard let match = seen[key] else { break }
                    if !match.isDirectory || i + 1 == components.count || !match.spelling.utf8.elementsEqual(path.utf8) {
                        throw HubError("Paths collide on macOS: \(match.spelling) and \(path)")
                    }
                }
            }
        }
        let capacity = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let free = capacity.volumeAvailableCapacityForImportantUsage ?? capacity.volumeAvailableCapacity.map { Int64($0) }
        if let free, required > free { throw HubError("Not enough disk space: need \(size(required)), but only \(size(free)) is available.") }
        let auth = token(), selectionBytes = total
        var complete = total - required
        if pending.isEmpty { progress(Transfer(file: "Complete", received: complete, total: total)) }
        for entry in pending {
            try Task.checkCancellation()
            let file = entry.file, prefix = "\(entry.index + 1)/\(files.count) · \(file.path)", baseline = complete - entry.saved
            let req = try request(repo + ["resolve", sha] + file.path.components(separatedBy: "/"), token: auth)
            progress(Transfer(file: prefix, received: complete, total: total))
            try await download(file, entry.dest, stage: stage, name: entry.name, saved: entry.saved, request: req, configuration: configuration) {
                progress(Transfer(file: prefix, received: baseline + $0, total: selectionBytes))
            }
            complete = baseline + file.bytes
            progress(Transfer(file: prefix, received: complete, total: total))
        }
        try Task.checkCancellation()
    }

    private static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private static func register(_ url: URL, name: String) throws {
        let app = models.appendingPathComponent("LocalModels"), entries = app.appendingPathComponent("installed")
        try directory(app); try directory(entries)
        let id = SHA256.hash(data: Data(url.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let dest = entries.appendingPathComponent(id + ".json")
        _ = try existingSize(dest)
        try JSONEncoder().encode(["name": name, "path": url.path]).write(to: dest, options: .atomic)
    }
}

// Inspect the GGUF header/metadata without loading weights or executing model code. Old model
// files often omit general.type. Adapters, projection files and vocabulary-only files are not servers.
private enum GGUF {
    static func isEntrypoint(_ url: URL, parts: Int) -> Bool {
        guard let mapped = try? Data(contentsOf: url, options: .alwaysMapped) else { return false }
        return mapped.withUnsafeBytes { (data: UnsafeRawBufferPointer) -> Bool in
            var offset = 0, big = false
            func take(_ length: Int) -> Int? {
                guard length >= 0, length <= data.count - offset else { return nil }
                defer { offset += length }; return offset
            }
            func read<T: FixedWidthInteger>(_ type: T.Type) -> T? {
                guard let at = take(MemoryLayout<T>.size) else { return nil }
                let n = data.loadUnaligned(fromByteOffset: at, as: T.self)
                return big ? T(bigEndian: n) : T(littleEndian: n)
            }
            func count() -> Int? { read(UInt64.self).flatMap(Int.init(exactly:)) }
            func string() -> String? {
                guard let n = count(), n <= 4096, let at = take(n) else { return nil }
                return String(bytes: data[at..<at+n], encoding: .utf8)
            }
            func skip(_ type: UInt32, _ n: Int) -> Bool {
                let width: Int
                switch type {
                case 0, 1, 7: width = 1
                case 2, 3: width = 2
                case 4, 5, 6: width = 4
                case 10, 11, 12: width = 8
                case 8:
                    guard n <= (data.count - offset) / 8 else { return false }
                    for _ in 0..<n { guard let length = count(), take(length) != nil else { return false } }
                    return true
                default: return false
                }
                return n <= (data.count - offset) / width && take(n * width) != nil
            }
            guard read(UInt32.self) == 0x46554747, var version = read(UInt32.self) else { return false }
            if version > 3 { big = true; version = version.byteSwapped }
            guard version == 2 || version == 3, let tensors = count(), tensors > 0 || parts > 1, let keys = count() else { return false }
            var architecture: String?
            for _ in 0..<keys {
                guard let key = string(), let type = read(UInt32.self) else { return false }
                switch (key, type) {
                case ("general.type", 8): guard string() == "model" else { return false }
                case ("general.architecture", 8): architecture = string()
                case ("split.no", 2): guard read(UInt16.self) == 0 else { return false }
                case ("split.count", 2): guard let n = read(UInt16.self), Int(n) == parts else { return false }
                case (_, 9): guard let element = read(UInt32.self), let n = count(), skip(element, n) else { return false }
                default: guard skip(type, 1) else { return false }
                }
            }
            guard let architecture, !architecture.isEmpty, architecture != "clip", architecture != "llava" else { return false }
            return offset < data.count
        }
    }
}
