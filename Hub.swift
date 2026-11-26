import Foundation
import CryptoKit
import Darwin

struct HubFile: Sendable {
    let path: String
    let bytes: Int64
}

struct HubRevision: Sendable {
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

// One receiver per task. Foundation delivers its callbacks on the session's serial delegate queue.
private final class HubReceiver: HubRedirects, URLSessionDataDelegate, @unchecked Sendable {
    let file: HubFile
    let handle: FileHandle
    let done: AsyncThrowingStream<Void, Error>.Continuation
    let update: @Sendable (Int64) -> Void
    var received: Int64 = 0
    var lastUpdate: TimeInterval = 0
    var failure: Error?

    init(_ file: HubFile, _ handle: FileHandle, _ done: AsyncThrowingStream<Void, Error>.Continuation,
         _ update: @escaping @Sendable (Int64) -> Void) {
        self.file = file; self.handle = handle; self.done = done; self.update = update
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do { try checkResponse(response, for: file.path); completionHandler(.allow) }
        catch { failure = error; completionHandler(.cancel) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard Int64(data.count) <= file.bytes - received else { throw HubError("\(file.path) exceeds its advertised size.") }
            try handle.write(contentsOf: data)
            received += Int64(data.count)
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastUpdate >= 0.3 { lastUpdate = now; update(received) }
        } catch { failure = error; dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do {
            try handle.close()
            if let cause = failure ?? error { throw cause }
            guard received == file.bytes else { throw HubError("Incomplete download of \(file.path): received \(received) of \(file.bytes) bytes.") }
            done.finish()
        } catch { done.finish(throwing: error) }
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

    private static func session(delegate: HubRedirects) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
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
        var result = stat()
        if lstat(url.path, &result) == 0 { return result }
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func directory(_ url: URL) throws {
        if let attrs = try info(url) {
            guard (attrs.st_mode & S_IFMT) == S_IFDIR else { throw HubError("Refusing to use non-directory or symlink: \(url.path)") }
        } else if mkdir(url.path, 0o700) != 0 {
            if errno == EEXIST, let attrs = try info(url), (attrs.st_mode & S_IFMT) == S_IFDIR { return }
            throw HubError("Cannot create directory: \(url.path)")
        }
    }

    private static func existingSize(_ url: URL) throws -> Int64? {
        guard let attrs = try info(url) else { return nil }
        guard (attrs.st_mode & S_IFMT) == S_IFREG else { throw HubError("Refusing to overwrite non-file or symlink: \(url.path)") }
        return attrs.st_size
    }

    private static func download(_ file: HubFile, _ dest: URL, request: URLRequest,
                                 update: @escaping @Sendable (Int64) -> Void) async throws {
        let temp = dest.deletingLastPathComponent().appendingPathComponent(".download-" + UUID().uuidString)
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = unlink(temp.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let stream = AsyncThrowingStream<Void, Error> { done in
            // Use a session data delegate, not a completion handler that accumulates the response.
            let session = session(delegate: HubReceiver(file, handle, done, update))
            let task = session.dataTask(with: request)
            done.onTermination = { @Sendable reason in
                if case .cancelled = reason { task.cancel() }
            }
            task.resume()
            session.finishTasksAndInvalidate()
        }
        for try await _ in stream {}
        try Task.checkCancellation()
        guard rename(temp.path, dest.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    static func installStarter(_ model: StarterModel, progress: @escaping @Sendable (String) -> Void) async throws -> URL {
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

    static func install(_ revision: HubRevision, paths: [String], progress: @escaping @Sendable (String) -> Void) async throws -> URL {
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
        try await fetch(files, repo: repo, sha: revision.sha, root: root, progress: progress)
        progress("Checking installed GGUF models…")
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

    private static func fetch(_ files: [HubFile], repo: [String], sha: String, root: URL,
                              progress: @escaping @Sendable (String) -> Void) async throws {
        var missing = [(HubFile, URL)](), required: Int64 = 0
        var seen = [String: (spelling: String, isDirectory: Bool)]()
        for file in files {
            guard file.bytes >= 0 else { throw HubError("Invalid file size: \(file.path)") }
            let components = try validate(file.path)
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
            if try existingSize(dest) != file.bytes {
                let (sum, overflow) = required.addingReportingOverflow(file.bytes)
                guard !overflow else { throw HubError("This selection is too large.") }
                required = sum; missing.append((file, dest))
            }
        }
        let capacity = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let free = capacity.volumeAvailableCapacityForImportantUsage ?? capacity.volumeAvailableCapacity.map { Int64($0) }
        if let free, required > free { throw HubError("Not enough disk space: need \(size(required)), but only \(size(free)) is available.") }
        let auth = token(), total = size(required)
        var complete: Int64 = 0
        for (index, entry) in missing.enumerated() {
            try Task.checkCancellation()
            let (file, dest) = entry, prefix = "\(index + 1)/\(missing.count) · \(file.path)", baseline = complete
            let req = try request(repo + ["resolve", sha] + file.path.components(separatedBy: "/"), token: auth)
            progress("\(prefix) · \(size(baseline)) of \(total)")
            try await download(file, dest, request: req) { received in progress("\(prefix) · \(size(baseline + received)) of \(total)") }
            complete += file.bytes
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
