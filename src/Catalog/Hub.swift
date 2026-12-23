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

struct HubHit: Identifiable, Sendable {
    let id: String
    var downloads: Int?
    var likes: Int?
    var modified: Date?
    var gguf = false
    var mlx = false

    var isMLX: Bool {
        let lower = id.lowercased()
        return mlx || lower.hasPrefix("mlx-community/") || lower.contains("-mlx")
            || lower.contains("_mlx") || lower.contains("/mlx-")
    }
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
    static let models = home.appendingPathComponent("Models", isDirectory: true)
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

    private static func searchPage(_ fragment: String, ggufOnly: Bool, sort: String) async throws -> [HubHit] {
        struct Hit: Decodable {
            let id: String
            let downloads, likes: Int?
            let lastModified: String?
            let tags: [String]?
        }
        var parameters = [URLQueryItem(name: "sort", value: sort), .init(name: "direction", value: "-1"),
                          .init(name: "limit", value: "60")]
        for field in ["downloads", "likes", "lastModified", "tags"] {
            parameters.append(.init(name: "expand", value: field))
        }
        if !fragment.isEmpty { parameters.append(.init(name: "search", value: fragment)) }
        if ggufOnly { parameters.append(.init(name: "filter", value: "gguf")) }
        let hits = try await metadata(["api", "models"], parameters, as: [Hit].self)
        return hits.map { hit in
            let modified = hit.lastModified.flatMap {
                (try? Date($0, strategy: .iso8601.time(includingFractionalSeconds: true))) ?? (try? Date($0, strategy: .iso8601))
            }
            return HubHit(id: hit.id, downloads: hit.downloads, likes: hit.likes, modified: modified,
                          gguf: hit.tags?.contains("gguf") == true, mlx: hit.tags?.contains("mlx") == true)
        }
    }

    static func search(_ query: String) async throws -> [HubHit] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await search(term) { fragment, ggufOnly in
            // Include new releases outside the most-downloaded page. Keep fuzzy probes to one page.
            guard !term.isEmpty, fragment == term else {
                return try await searchPage(fragment, ggufOnly: ggufOnly, sort: "downloads")
            }
            async let popular = searchPage(term, ggufOnly: false, sort: "downloads")
            async let recent = searchPage(term, ggufOnly: false, sort: "lastModified")
            var hits: [HubHit]
            do { hits = try await popular }
            catch {
                try Task.checkCancellation()
                let fallback = try await recent
                guard !fallback.isEmpty else { throw error }
                return fallback
            }
            do { hits += try await recent }
            catch {
                try Task.checkCancellation()
                if hits.isEmpty { throw error }
            }
            return hits
        }
    }

    static func search(_ query: String, lookup: (String, Bool) async throws -> [HubHit]) async throws -> [HubHit] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        try Task.checkCancellation()
        let exact = try await lookup(term, false)
        try Task.checkCancellation()
        var seen = Set<String>()
        let valid = exact.filter { (try? repoParts($0.id, allowAlias: true)) != nil && seen.insert($0.id.lowercased()).inserted }
        guard valid.isEmpty else { return valid }
        guard term.count <= 133 else { return [] }
        let lower = term.lowercased()
        let base = ggufBase(lower)
        let gguf = base != nil
        let name = base ?? lower[...]
        guard let key = modelQueryKey(name) else { return [] }

        // The API searches literal substrings. Keep the specific end fragments,
        // but also try a word from each end so different separators can be found.
        let width = max(2, (name.count - 1) / 2)
        let left = name.prefix(width), right = name.suffix(width)
        let keyWidth = max(2, (key.count - 1) / 2)
        func word(_ part: Substring, or compact: ArraySlice<Character>) -> String {
            let longest = part.split(whereSeparator: isModelSeparator).max { $0.count < $1.count }
            if let longest, longest.count >= 2 { return String(longest) }
            return String(compact)
        }
        var probes = [String(left), String(right) + (gguf ? "-gguf" : ""),
                      word(left, or: key.prefix(keyWidth)), word(right, or: key.suffix(keyWidth))]
        // Broad fragments may fill a whole page with unrelated popular models.
        // Probe the likely full spelling too (spaces aren't legal in Hub IDs).
        if gguf || name.contains(where: { $0.isWhitespace || $0 == "_" }) {
            probes.append(name.split { $0.isWhitespace || $0 == "_" }.joined(separator: "-"))
        }
        if key.count == 4 {
            // A middle transposition in a four-letter name spoils both bigrams.
            probes.append(String([key[0], key[2], key[1], key[3]]))
        }
        var queried: Set<String> = [lower]
        var matches: [(hit: HubHit, edits: Int, gap: Int)] = []
        var failure: Error?
        for fragment in probes where !fragment.contains(where: \.isWhitespace) && queried.insert(fragment).inserted {
            try Task.checkCancellation()
            let hits: [HubHit]
            do { hits = try await lookup(fragment, gguf) }
            catch {
                try Task.checkCancellation()
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
                failure = error
                continue
            }
            try Task.checkCancellation()
            for hit in hits where seen.insert(hit.id.lowercased()).inserted {
                guard let parts = try? repoParts(hit.id, allowAlias: true), let basename = parts.last else { continue }
                let candidate = modelKey(gguf ? ggufBase(basename) ?? basename[...] : basename[...])
                if let edits = modelEdits(key, in: candidate) {
                    matches.append((hit, edits, abs(candidate.count - key.count)))
                }
            }
        }
        if matches.isEmpty, let failure { throw failure }
        return matches.sorted { ($0.edits, $0.gap) < ($1.edits, $1.gap) }.map(\.hit)
    }

    static func bestMatches(_ hits: [HubHit], query: String, mlxAvailable: Bool, now: Date = .now) -> [HubHit] {
        guard hits.count > 1 else { return hits }
        let key = modelKey(query)
        let ggufKey = key + "gguf"
        let boostMLX = mlxAvailable && !query.localizedCaseInsensitiveContains("gguf") && !query.contains("/")
        // Score once per hit. A tenfold increase in downloads earns one point;
        // a fresh release gets up to two, halving after a month.
        return hits.map { hit -> (hit: HubHit, relevance: Int, score: Double) in
            let start = hit.id.lastIndex(of: "/").map { hit.id.index(after: $0) } ?? hit.id.startIndex
            let candidate = modelKey(hit.id[start...])
            // An exact GGUF conversion competes with exact-name copies of the original.
            let exact = candidate == key || (hit.gguf && candidate == ggufKey)
            let relevance = exact ? 3 : candidate.starts(with: key) ? 2
                : modelEdits(key, in: candidate) == 0 ? 1 : 0
            var score = log10(1 + Double(max(0, hit.downloads ?? 0)))
            score += 0.5 * log10(1 + Double(max(0, hit.likes ?? 0)))
            if let updated = hit.modified {
                let days = max(0, now.timeIntervalSince(updated) / 86_400)
                score += 2 / (1 + days / 30)
            }
            if boostMLX && hit.isMLX { score += 2.5 }
            else if hit.gguf { score += 2 }
            return (hit, relevance, score)
        }.sorted { ($0.relevance, $0.score) > ($1.relevance, $1.score) }.map(\.hit)
    }

    private static func isModelSeparator(_ c: Character) -> Bool {
        c.isWhitespace || c == "-" || c == "_" || c == "."
    }

    private static func ggufBase(_ name: String) -> Substring? {
        guard name.suffix(4).lowercased() == "gguf", let separator = name.dropLast(4).last,
              isModelSeparator(separator) else { return nil }
        return name.dropLast(5)
    }

    private static func modelKey(_ name: some StringProtocol) -> [Character] {
        name.lowercased().compactMap { isModelSeparator($0) ? nil : $0 }
    }

    private static func modelQueryKey(_ term: some StringProtocol) -> [Character]? {
        guard (4...128).contains(term.count),
              term.allSatisfy({ $0.isLetter || $0.isNumber || isModelSeparator($0) }) else { return nil }
        let key = modelKey(term)
        return key.count >= 4 ? key : nil
    }

    static func closeModelName(_ query: String, in candidates: String?...) -> Bool {
        guard let key = modelQueryKey(query) else { return false }
        return candidates.contains { candidate in
            guard let candidate else { return false }
            return modelEdits(key, in: modelKey(candidate)) != nil
        }
    }

    // Zero or one edit to a substring; prefer an exact match anywhere in the name.
    private static func modelEdits(_ q: [Character], in c: [Character]) -> Int? {
        var best: Int?
        for start in c.indices where c.count - start >= q.count - 1 {
            var i = 0
            while i < q.count && start+i < c.count && q[i] == c[start+i] { i += 1 }
            if i == q.count { return 0 }
            if best != nil { continue }
            func tail(_ a: Int, _ b: Int) -> Bool {
                b <= c.count && c[b...].starts(with: q[a...])
            }
            let j = start+i
            if tail(i+1, j) || tail(i, j+1) || tail(i+1, j+1)
                || (i+1 < q.count && j+1 < c.count && q[i] == c[j+1] && q[i+1] == c[j] && tail(i+2, j+2)) { best = 1 }
        }
        return best
    }

    private static let nonRepositoryPaths: Set<String> = [
        "api", "blog", "chat", "collections", "datasets", "docs", "join", "learn", "login",
        "models", "new", "oauth", "organizations", "orgs", "papers", "posts", "pricing",
        "search", "settings", "spaces", "tasks", "users"
    ]

    private static func modelRepository(_ id: String, bare: Bool = false) -> String? {
        guard let parts = try? repoParts(id), !nonRepositoryPaths.contains(parts[0].lowercased()),
              !bare || !parts[0].contains("."), parts[1].utf8.count <= 96,
              !id.contains("--"), !id.contains(".."), !id.hasSuffix(".git"),
              parts.allSatisfy({ !$0.hasPrefix("-") && !$0.hasSuffix("-") && !$0.hasPrefix(".") && !$0.hasSuffix(".") })
        else { return nil }
        return id
    }

    // Open model pages and tree/blob/resolve links, never an unrelated Hub route.
    static func repositoryID(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, let host = url.host(percentEncoded: true)?.lowercased(),
              host == "huggingface.co" || host == "www.huggingface.co" || host == "hf.co",
              url.port == nil || url.port == 443 else { return nil }
        var path = url.path(percentEncoded: true)[...]
        guard path.first == "/" else { return nil }
        path.removeFirst()
        if path.last == "/" { path.removeLast() }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, let owner = parts[0].removingPercentEncoding,
              let name = parts[1].removingPercentEncoding else { return nil }
        if parts.count > 2 {
            guard (parts[2] == "tree" && parts.count >= 4) ||
                  ((parts[2] == "blob" || parts[2] == "resolve") && parts.count >= 5),
                  parts.dropFirst(3).allSatisfy({ part in
                      guard let decoded = part.removingPercentEncoding, !decoded.contains("\\"),
                            decoded.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
                      // A revision can contain encoded slashes, but none may hide a dot segment.
                      return decoded.split(separator: "/", omittingEmptySubsequences: false)
                          .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
                  }) else { return nil }
        }
        return modelRepository(owner + "/" + name)
    }

    static func repositoryID(from text: String, allowBareID: Bool = false) -> String? {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, !term.contains(where: \.isWhitespace) else { return nil }
        if allowBareID, let id = modelRepository(term, bare: true) { return id }
        let address = term.lowercased().hasPrefix("https://") ? term : "https://" + term
        return URL(string: address, encodingInvalidCharacters: false).flatMap(repositoryID(from:))
    }

    // Unsupported links must not become remote search queries (they can contain credentials).
    static func looksLikeLink(_ term: String) -> Bool {
        // Valid repository IDs and Hub URLs have already been handled locally.
        term.contains(where: { "/\\?@#:=&".contains($0) }) || term.hasPrefix("hf_")
    }

    static func files(_ repo: String) async throws -> HubRevision {
        struct Info: Decodable {
            struct Sibling: Decodable { let rfilename: String; let size: Int64? }
            let id: String; let sha: String; let siblings: [Sibling]
        }
        let info = try await metadata(["api", "models"] + repoParts(repo, allowAlias: true), [.init(name: "blobs", value: "true")], as: Info.self)
        _ = try repoParts(info.id)
        try checkSHA(info.sha)
        return HubRevision(repo: info.id, sha: info.sha, files: info.siblings.map { HubFile(path: $0.rfilename, bytes: $0.size ?? -1) })
    }

    private static func checkSHA(_ sha: String) throws {
        guard sha.utf8.count == 40, sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw HubError("Hugging Face did not return a pinned commit.") }
    }

    private struct Shard {
        let prefix: String, suffix: String, index: Int, total: Int, width: Int
        var family: String { prefix + suffix }
        func member(_ number: Int, width: Int) -> String {
            prefix + String(format: "%0*d", width, number) + suffix
        }
    }

    private static func shard(_ path: String) throws -> Shard? {
        let text = path as NSString
        guard let match = splitName.firstMatch(in: path, range: NSRange(location: 0, length: text.length)) else { return nil }
        guard let index = Int(text.substring(with: match.range(at: 2))), let total = Int(text.substring(with: match.range(at: 4))), (1...max(1, total)).contains(index), total > 0 else { throw HubError("Invalid GGUF shard name: \(path)") }
        return Shard(prefix: text.substring(with: match.range(at: 1)), suffix: text.substring(with: match.range(at: 3)),
                     index: index, total: total, width: match.range(at: 2).length)
    }

    // A registry record can outlive its files (for example after a manual uninstall).
    static func installedEntry(_ path: String, sizes: [Int64]? = nil, sourceRoot: String? = nil, backend: String? = nil) -> Bool {
        let entry = URL(fileURLWithPath: path, isDirectory: backend == "mlx")
        guard !SplashPackage.contains(entry) else { return false }
        let device: dev_t?
        if let sourceRoot {
            guard sizes?.isEmpty == false,
                  let admitted = ModelFolderGrant.device(for: path, sourceRoot: sourceRoot, in: ModelFolderIndex.app) else { return false }
            device = admitted
        } else {
            guard path.hasPrefix(models.appendingPathComponent("Hub").path + "/"), entry.standardizedFileURL.path == path else { return false }
            device = nil
        }
        if backend == "mlx" {
            return MLXMetadata.inspect(directory: entry, device: device, expectedSizes: sizes) != nil
        }
        guard entry.pathExtension.lowercased() == "gguf" else { return false }
        let piece: Shard?
        do { piece = try shard(entry.lastPathComponent) } catch { return false }
        guard let piece else {
            return (sizes == nil || sizes?.count == 1) && GGUFMagic.fileBytes(entry, expectedBytes: sizes?.first, parts: 1, sourceDevice: device) != nil
        }
        guard piece.index == 1, piece.width <= 8, (1...65535).contains(piece.total),
              sizes == nil || sizes?.count == piece.total else { return false }
        let folder = entry.deletingLastPathComponent()
        return (1...piece.total).allSatisfy { index in
            let member = piece.member(index, width: piece.width)
            return GGUFMagic.fileBytes(folder.appendingPathComponent(member, isDirectory: false), expectedBytes: sizes?[index - 1], parts: piece.total, sourceDevice: device) != nil
        }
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

    fileprivate static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    fileprivate static func openDirectory(_ url: URL) throws -> FileHandle {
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
                                 projector: Bool, request: URLRequest, configuration: URLSessionConfiguration,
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
        // Reject a mislabeled response before publishing it. A full-size bad
        // partial would otherwise be reused forever on Retry.
        if projector {
            try handle.seek(toOffset: 0)
            guard GGUFMagic.fileBytes(fd, expectedBytes: file.bytes, parts: 1, sourceDevice: opened.st_dev) != nil,
                  try GGUF.isLocalEntrypoint(handle, bytes: file.bytes, parts: 1, projector: true) else {
                try handle.truncate(atOffset: 0)
                throw HubError("Invalid multimodal projector: \(file.path)")
            }
        }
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
        var amount: String { "\(SizeText.bytes(received)) / \(SizeText.bytes(total))" }
    }
    static func installStarter(_ model: StarterModel, configuration: URLSessionConfiguration = .ephemeral,
                               progress: @escaping @Sendable (Transfer) -> Void) async throws -> URL {
        let repo = try repoParts(model.repo)
        try checkSHA(model.revision)
        guard try validate(model.folder).count == 1, !model.artifacts.isEmpty else { throw HubError("Invalid starter model layout.") }
        let root = models.appendingPathComponent(model.folder, isDirectory: true)
        try directory(models); try directory(root)
        let files = model.artifacts.map { HubFile(path: $0.file, bytes: $0.bytes) }
        try await fetch(files, repo: repo, sha: model.revision, root: root, configuration: configuration, progress: progress)
        guard model.installed(in: models) else { throw HubError("The starter files at \(root.path) do not contain the expected GGUF weights.") }
        // Starters are already in the app's catalog; only custom Hub entries need registration.
        return root
    }

    private struct Selection {
        let repo: [String], root: URL, files: [HubFile]
        let projectors: Set<String>
        let entries: [(file: HubFile, sizes: [Int64], projector: HubFile?, backend: String?)]
    }

    private struct RevisionIndex {
        var names = Set<String>()
        var unusable = Set<String>()
        var shards = [String: Shard]()
        var families = [String: [HubFile]]()
        var projectors = [String: [HubFile]]()

        func projector(for path: String) -> HubFile? {
            guard !projectors.isEmpty, names.contains(path), !unusable.contains(path), !Hub.isDraftSidecar(path),
                  let key = ModelProjector.family(path, projector: false),
                  let matches = projectors[key], matches.count == 1, matches[0].bytes > 0,
                  !unusable.contains(matches[0].path) else { return nil }
            return matches[0]
        }

        init(_ revision: HubRevision) {
            for file in revision.files {
                // An unknown size does not disambiguate two possible matches.
                if let key = ModelProjector.family(file.path, projector: true), (try? Hub.validate(file.path)) != nil {
                    projectors[key, default: []].append(file)
                }
                guard names.insert(file.path).inserted, file.bytes >= 0 else {
                    unusable.insert(file.path)
                    continue
                }
                do {
                    if let piece = try Hub.shard(file.path) {
                        shards[file.path] = piece
                        families[piece.family, default: []].append(file)
                    }
                } catch { unusable.insert(file.path) }
            }
        }

        func members(_ family: String) throws -> [HubFile] {
            let ordered = families[family, default: []].sorted { shards[$0.path]!.index < shards[$1.path]!.index }
            guard let first = ordered.first, let piece = shards[first.path], piece.width <= 8, piece.total <= 65535,
                  ordered.count == piece.total, ordered.enumerated().allSatisfy({ offset, file in
                      !unusable.contains(file.path) && file.bytes > 0 && file.path == piece.member(offset + 1, width: piece.width)
                  }) else {
                throw HubError("The revision does not contain a complete GGUF shard set: \(family)")
            }
            return ordered
        }
    }

    private static func isModelName(_ basename: String) -> Bool {
        let name = basename.lowercased()
        return name.hasSuffix(".gguf") && !name.contains("mmproj")
            && !name.hasSuffix("-lora.gguf") && name != "adapter_model.gguf" && name != "imatrix.gguf"
            && !name.hasPrefix("mtp-") && !name.hasPrefix("dflash-") && !name.hasPrefix("ggml-vocab-")
    }

    static func pairedProjector(for path: String, in revision: HubRevision) -> HubFile? {
        RevisionIndex(revision).projector(for: path)
    }

    private static let mlxAllowedFiles: Set<String> = [
        "config.json", "model.safetensors.index.json", "tokenizer.json",
        "tokenizer_config.json", "generation_config.json", "vocab.json",
        "merges.txt", "special_tokens_map.json", "preprocessor_config.json",
        "chat_template.jinja", "tiktoken.model"
    ]

    private static func mlxRepoFiles(_ revision: HubRevision) -> (files: [HubFile], safetensorsSizes: [Int64], totalBytes: Int64)? {
        let index = RevisionIndex(revision)
        var picked: [HubFile] = []
        var hasConfig = false
        var safetensors: [(name: String, bytes: Int64)] = []
        var total: Int64 = 0
        for file in revision.files {
            guard !index.unusable.contains(file.path), file.bytes > 0,
                  let components = try? validate(file.path), components.count == 1,
                  let name = components.last else { continue }
            let lower = name.lowercased()
            let isWeight = lower.hasSuffix(".safetensors")
            guard isWeight || mlxAllowedFiles.contains(lower) else { continue }
            if lower == "config.json" { hasConfig = true }
            if isWeight { safetensors.append((name, file.bytes)) }
            let (sum, overflow) = total.addingReportingOverflow(file.bytes)
            guard !overflow else { return nil }
            total = sum
            picked.append(file)
        }
        guard hasConfig, !safetensors.isEmpty else { return nil }
        let sortedSizes = safetensors.sorted { $0.name < $1.name }.map(\.bytes)
        return (picked, sortedSizes, total)
    }

    // Sizes cover required files only. Collect optional companions in the same
    // pass for the catalog, without re-indexing a large revision for each row.
    static func modelFiles(_ revision: HubRevision, onPair: ((String, HubFile) -> Void)? = nil) -> [HubFile] {
        let index = RevisionIndex(revision)
        var familySizes = [String: Int64]()
        for family in index.families.keys {
            guard let members = try? index.members(family), let first = members.first else { continue }
            var size: Int64 = 0
            for (offset, file) in members.enumerated() {
                let (sum, overflow) = size.addingReportingOverflow(file.bytes)
                guard !overflow else { break }
                size = sum
                if offset + 1 == members.count { familySizes[first.path] = size }
            }
        }
        var choices = [HubFile](), total: Int64 = 0
        for file in revision.files {
            guard !index.unusable.contains(file.path), file.bytes > 0,
                  let components = try? validate(file.path), let name = components.last, isModelName(name),
                  components[0].caseInsensitiveCompare(stageName) != .orderedSame else { continue }
            let weights: Int64
            if index.shards[file.path] != nil {
                guard let bytes = familySizes[file.path] else { continue }
                weights = bytes
            } else { weights = file.bytes }
            if let onPair, let projector = index.projector(for: file.path) { onPair(file.path, projector) }
            let choice = HubFile(path: file.path, bytes: weights)
            let (sum, overflow) = total.addingReportingOverflow(choice.bytes)
            guard !overflow else { return [] }
            total = sum
            choices.append(choice)
        }
        if choices.isEmpty, let mlx = mlxRepoFiles(revision) {
            return [HubFile(path: "config.json", bytes: mlx.totalBytes)]
        }
        return choices
    }

    private static func selection(_ revision: HubRevision, paths: [String]) throws -> Selection {
        let repo = try repoParts(revision.repo)
        try checkSHA(revision.sha)
        let root = (["Hub"] + repo + [revision.sha]).reduce(models) { $0.appendingPathComponent($1, isDirectory: true) }
        if paths == ["config.json"], let mlx = mlxRepoFiles(revision),
           !revision.files.contains(where: { $0.path.lowercased().hasSuffix(".gguf") }) {
            let entry = (HubFile(path: "config.json", bytes: mlx.totalBytes), mlx.safetensorsSizes, nil as HubFile?, "mlx" as String?)
            return Selection(repo: repo, root: root, files: mlx.files, projectors: [], entries: [entry])
        }
        let index = RevisionIndex(revision)
        // Queue paths are the reviewed selection, including each opted-in
        // projector once. A model-only checkpoint never implies consent.
        var wanted = Set(paths)
        guard wanted.isSubset(of: index.names), !wanted.isEmpty else { throw HubError("No matching files at the selected revision.") }
        guard wanted.isDisjoint(with: index.unusable) else { throw HubError("Invalid metadata for a selected file.") }
        var sizes = [String: [Int64]]()
        for family in Set(wanted.compactMap { index.shards[$0]?.family }) {
            let members = try index.members(family)
            sizes[members[0].path] = members.map(\.bytes)
            wanted.formUnion(members.map(\.path))
        }
        let files = revision.files.filter { wanted.contains($0.path) }
        var auxiliaries = Set<String>()
        var paired = Set<String>()
        var entries = [(file: HubFile, sizes: [Int64], projector: HubFile?, backend: String?)]()
        for file in files {
            let components = try validate(file.path)
            guard components[0].caseInsensitiveCompare(stageName) != .orderedSame else { throw HubError("Reserved installation path: \(file.path)") }
            guard let name = components.last, isModelName(name) else {
                auxiliaries.insert(file.path)
                continue
            }
            if let piece = index.shards[file.path], piece.index != 1 { continue }
            let projector = index.projector(for: file.path).flatMap { wanted.contains($0.path) ? $0 : nil }
            if let projector { paired.insert(projector.path) }
            entries.append((file, sizes[file.path] ?? [file.bytes], projector, nil))
        }
        guard auxiliaries == paired else { throw HubError("Choose model weights and only their matching vision projectors.") }
        return Selection(repo: repo, root: root, files: files, projectors: paired, entries: entries)
    }

    private static func registryKey(for url: URL) -> String {
        ModelFolderGrant.registryKey(for: url.path)
    }

    // Browsing, importing and indexing must not materialize cloud placeholders.
    fileprivate static func localAccess<T>(_ url: URL, _ body: () throws -> T) throws -> T {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              url.path.hasPrefix("/"), !url.path.utf8.contains(0),
              !url.pathComponents.contains("."), !url.pathComponents.contains("..") else { throw HubError("Choose a local file or folder.") }
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, scope = IOPOL_SCOPE_THREAD
        let old = getiopolicy_np(policy, scope)
        guard old >= 0, setiopolicy_np(policy, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else { throw posixError() }
        defer { _ = setiopolicy_np(policy, scope, old) }
        return try body()
    }

    private static func localFile(_ url: URL, bytes: Int64) throws -> (FileHandle, stat) {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | O_NOCTTY)
        guard fd >= 0 else { throw posixError() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var attrs = stat()
        guard fstat(fd, &attrs) == 0, attrs.st_mode & S_IFMT == S_IFREG, attrs.st_nlink == 1,
              attrs.st_flags & UInt32(SF_DATALESS) == 0, attrs.st_size == bytes else { throw HubError("Unsafe or changed file: \(url.path)") }
        return (file, attrs)
    }

    // Names and lengths in launch order. The first shard determines the padding
    // used by llama.cpp, even when the user picked e.g. shard 10 of an unpadded set.
    private static func localMembers(_ url: URL) throws -> [HubFile] {
        guard !SplashPackage.contains(url) else { throw HubError("Select the original GGUF outside the prepared Splash package.") }
        let folder = try openDirectory(url.deletingLastPathComponent())
        defer { try? folder.close() }
        var attrs = stat()
        guard fstat(folder.fileDescriptor, &attrs) == 0 else { throw posixError() }
        return try localMembers(url, in: folder.fileDescriptor, device: attrs.st_dev)
    }

    private static func localMembers(_ url: URL, in folder: Int32, device: dev_t) throws -> [HubFile] {
        let name = url.lastPathComponent
        let invalid = HubError("Not a complete, runnable GGUF model: \(url.path)")
        guard url.pathExtension.lowercased() == "gguf", !name.lowercased().contains("mmproj"),
              try validate(name).count == 1 else { throw invalid }
        let piece = try shard(name)
        var width = 0
        if let piece {
            guard piece.width <= 8, piece.total <= 65535 else { throw invalid }
            for w in 1...piece.width where piece.member(piece.index, width: w) == name {
                var first = stat()
                if fstatat(folder, piece.member(1, width: w), &first, AT_SYMLINK_NOFOLLOW) == 0 {
                    guard width == 0 else { throw HubError("Ambiguous first shard for \(name).") }
                    width = w
                }
            }
            guard width > 0 else { throw invalid }
        }
        let count = piece?.total ?? 1
        var files = [HubFile]()
        for i in 1...count {
            try Task.checkCancellation()
            let member = piece?.member(i, width: width) ?? name
            let fd = openat(folder, member, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY)
            guard fd >= 0 else { throw invalid }
            defer { close(fd) }
            guard let bytes = GGUFMagic.fileBytes(fd, expectedBytes: nil, parts: count, sourceDevice: device, validateEntrypoint: i == 1)
            else { throw invalid }
            files.append(HubFile(path: member, bytes: bytes))
        }
        return files
    }

    static func localModels(at url: URL) throws -> [URL] {
        try localAccess(url) {
            guard !SplashPackage.contains(url) else { throw HubError("Select the original GGUF outside the prepared Splash package.") }
            guard let attrs = try info(url), attrs.st_flags & UInt32(SF_DATALESS) == 0 else { throw HubError("Local item is unavailable: \(url.path)") }
            if attrs.st_mode & S_IFMT != S_IFDIR {
                let files = try localMembers(url)
                return [url.deletingLastPathComponent().appendingPathComponent(files[0].path, isDirectory: false)]
            }
            if MLXMetadata.inspect(directory: url) != nil {
                return [url]
            }
            var found = [URL]()
            try discover(in: url) { entry, _, _, _ in found.append(entry) }
            return found.sorted { $0.path < $1.path }
        }
    }

    // Anchor every child open to the directory actually enumerated. A rename during
    // discovery cannot turn a validated folder into a path through a link or mount.
    fileprivate static func discover(in url: URL, grant: ModelFolderGrant? = nil, excluding: Set<String> = [],
                                     visitEntry: (URL, [HubFile], HubFile?, String?) throws -> Void) throws {
        guard !SplashPackage.contains(url) else { return }
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else {
            if grant != nil, [ENOENT, ENOTDIR, ELOOP, ESTALE].contains(errno) { return }
            throw posixError()
        }
        defer { close(fd) }
        var root = stat()
        guard fstat(fd, &root) == 0 else { throw posixError() }
        if let grant, grant.device(ofDirectory: fd) == nil { return }
        var remaining = 10_000
        func visit(_ folder: URL, _ dir: Int32, depth: Int) throws {
            guard depth <= 16 else { throw HubError("Folder is too deep to scan. Choose a more specific model folder.") }
            var entries = [(URL, [HubFile])](), projectors = [String: [HubFile]]()
            try directoryNames(dir) { name in
                try Task.checkCancellation()
                remaining -= 1
                guard remaining >= 0 else { throw HubError("Folder exceeds 10,000 items. Choose a more specific model folder.") }
                guard let name, !name.hasPrefix("."), name.rangeOfCharacter(from: .controlCharacters) == nil else { return }
                var child = stat()
                guard fstatat(dir, name, &child, AT_SYMLINK_NOFOLLOW) == 0, child.st_dev == root.st_dev,
                      child.st_flags & UInt32(SF_DATALESS) == 0 else { return }
                let isDirectory = child.st_mode & S_IFMT == S_IFDIR
                let path = folder.appendingPathComponent(name, isDirectory: isDirectory)
                if isDirectory {
                    guard !SplashPackage.isPackageDirectory(name) else { return }
                    if grant != nil, ModelFolderIndex.managed(path) || excluding.contains(path.path) { return }
                    let next = openat(dir, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                    guard next >= 0 else {
                        if [ENOENT, ENOTDIR, ELOOP].contains(errno) { return }
                        throw posixError()
                    }
                    defer { close(next) }
                    var live = stat()
                    guard fstat(next, &live) == 0, live.st_dev == child.st_dev, live.st_ino == child.st_ino else { return }
                    if let mlx = MLXMetadata.inspect(directory: path, device: root.st_dev) {
                        let mlxFiles = mlx.shardSizes.enumerated().map { HubFile(path: "shard-\($0.offset)", bytes: $0.element) }
                        try visitEntry(path, mlxFiles, nil, "mlx")
                        return
                    }
                    try visit(path, next, depth: depth + 1)
                } else if grant != nil, ModelFolderGrant.matches(child, device: root.st_dev),
                          let family = ModelProjector.family(name, projector: true) {
                    projectors[family, default: []].append(HubFile(path: path.path, bytes: child.st_size))
                } else if ModelFolderGrant.matches(child, device: root.st_dev), path.pathExtension.lowercased() == "gguf",
                          ((try? shard(name))?.index ?? 1) == 1, let files = try? localMembers(path, in: dir, device: root.st_dev) {
                    if grant == nil { try visitEntry(path, files, nil, nil) }
                    else { entries.append((path, files)) }
                }
            }
            for (path, files) in entries {
                let matches = projectors.isEmpty ? nil : ModelProjector.family(path.lastPathComponent, projector: false).flatMap { projectors[$0] }
                let projector = matches?.count == 1 ? matches?.first : nil
                let verified = projector.flatMap { ModelProjector.valid(URL(fileURLWithPath: $0.path), expectedBytes: $0.bytes, device: root.st_dev) ? $0 : nil }
                try visitEntry(path, files, verified, nil)
            }
        }
        try visit(url, fd, depth: 0)
        try Task.checkCancellation()
    }

    fileprivate static func directoryNames(_ directory: Int32, _ body: (String?) throws -> Void) throws {
        let fd = fcntl(directory, F_DUPFD_CLOEXEC, 0)
        guard fd >= 0 else { throw posixError() }
        guard let stream = fdopendir(fd) else { let error = posixError(); close(fd); throw error }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let item = readdir(stream) else { if errno != 0 { throw posixError() }; return }
            let length = Int(item.pointee.d_namlen)
            let name = withUnsafeBytes(of: &item.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
            if name != "." && name != ".." { try body(name) }
        }
    }

    private static func copyLocal(_ file: HubFile, from folder: URL, into directory: FileHandle, compare: Bool) throws {
        let source = folder.appendingPathComponent(file.path, isDirectory: false)
        let (input, before) = try localFile(source, bytes: file.bytes)
        defer { try? input.close() }
        let dir = directory.fileDescriptor
        // Clone an opened inode, not a pathname that could now point somewhere else.
        let locked = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND)
        if compare || before.st_flags & locked != 0 || fclonefileat(input.fileDescriptor, dir, file.path, UInt32(CLONE_NOOWNERCOPY)) != 0 {
            let flags = compare ? O_RDONLY : (O_WRONLY | O_CREAT | O_EXCL)
            let fd = openat(dir, file.path, flags | O_NOFOLLOW | O_NOCTTY | O_NONBLOCK | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw posixError() }
            defer { Darwin.close(fd) }
            var attrs = stat()
            let conflict = HubError("Different or incomplete imported file: \(file.path). Nothing was overwritten.")
            guard fstat(fd, &attrs) == 0, attrs.st_mode & S_IFMT == S_IFREG, attrs.st_nlink == 1 else { throw conflict }
            if compare {
                guard attrs.st_size == file.bytes else { throw conflict }
                // Size alone is not identity: an external source can change between imports.
                let chunk = 1 << 20
                let buf = UnsafeMutableRawPointer.allocate(byteCount: 2 * chunk, alignment: 16)
                defer { buf.deallocate() }
                var offset: Int64 = 0
                while offset < file.bytes {
                    try Task.checkCancellation()
                    let n = Int(min(Int64(chunk), file.bytes - offset))
                    guard pread(input.fileDescriptor, buf, n, offset) == n, pread(fd, buf + chunk, n, offset) == n,
                          memcmp(buf, buf + chunk, n) == 0 else { throw conflict }
                    offset += Int64(n)
                }
            } else if fcopyfile(input.fileDescriptor, fd, nil, copyfile_flags_t(COPYFILE_DATA)) != 0 { throw posixError() }
        }
        var after = stat()
        guard fstat(input.fileDescriptor, &after) == 0, after.st_nlink == 1, after.st_size == before.st_size,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec, after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec
        else { throw HubError("File changed during import: \(source.path)") }
    }

    static func importLocal(_ entry: URL) throws {
        try localAccess(entry) {
            let files = try localMembers(entry), sizes = files.map(\.bytes), folder = entry.deletingLastPathComponent()
            let first = folder.appendingPathComponent(files[0].path, isDirectory: false)
            if installedEntry(first.path, sizes: sizes), let receipt = registryEntry(at: recordURL(for: first)),
               receipt.sourceRoot == nil, receipt.path == first.path, receipt.sizes == nil || receipt.sizes == sizes { return }
            let hub = models.appendingPathComponent("Hub", isDirectory: true)
            let imports = hub.appendingPathComponent("LocalImports", isDirectory: true)
            for path in [models, hub, imports] { try directory(path) }
            let parent = try openDirectory(imports)
            defer { try? parent.close() }
            var attrs = stat()
            guard fstat(parent.fileDescriptor, &attrs) == 0, attrs.st_uid == geteuid(), attrs.st_mode & 0o022 == 0
            else { throw HubError("Unsafe local import directory: \(imports.path)") }
            let key = registryKey(for: first), root = imports.appendingPathComponent(key, isDirectory: true)
            let destination = root.appendingPathComponent(files[0].path, isDirectory: false)
            func validateCopy(in directory: URL) throws {
                let path = directory.appendingPathComponent(files[0].path, isDirectory: false)
                let (handle, _) = try localFile(path, bytes: sizes[0])
                defer { try? handle.close() }
                guard installedEntry(path.path, sizes: sizes), try GGUF.isLocalEntrypoint(handle, bytes: sizes[0], parts: files.count)
                else { throw HubError("The imported model failed GGUF validation.") }
            }
            func checkExisting() throws {
                let dir = try openDirectory(root)
                defer { try? dir.close() }
                guard fstat(dir.fileDescriptor, &attrs) == 0, attrs.st_uid == geteuid(), attrs.st_mode & 0o077 == 0
                else { throw HubError("Unsafe local model directory: \(root.path)") }
                for file in files { try copyLocal(file, from: folder, into: dir, compare: true) }
                try validateCopy(in: root)
            }
            if try info(root) != nil { try checkExisting() }
            else {
                let temp = ".import-" + UUID().uuidString, stageURL = imports.appendingPathComponent(temp, isDirectory: true)
                guard mkdirat(parent.fileDescriptor, temp, 0o700) == 0 else { throw posixError() }
                var published = false
                defer { if !published { unlinkat(parent.fileDescriptor, temp, AT_REMOVEDIR) } }
                let stage = try openDirectory(stageURL)
                defer {
                    if !published { for file in files { unlinkat(stage.fileDescriptor, file.path, 0) } }
                    try? stage.close()
                }
                for file in files { try Task.checkCancellation(); try copyLocal(file, from: folder, into: stage, compare: false) }
                try validateCopy(in: stageURL)
                try Task.checkCancellation()
                if renameatx_np(parent.fileDescriptor, temp, parent.fileDescriptor, key, UInt32(RENAME_EXCL)) == 0 { published = true }
                else if errno == EEXIST { try checkExisting() }
                else { throw posixError() }
            }
            guard installedEntry(destination.path, sizes: sizes) else { throw HubError("Incomplete imported GGUF model.") }
            try register(destination, name: "Local · \(files[0].path)", sizes: sizes, exclusive: true)
        }
    }

    // The current Hub head may have different bytes under the same filenames.
    // Only a reviewed build's installation is redirected to its tested revision.
    static func splashRevision(_ variant: SplashPackage.Variant) -> HubRevision {
        HubRevision(repo: variant.repo, sha: variant.revision, files: [variant.first, variant.second].map {
            HubFile(path: variant.folder + $0, bytes: variant.assets["target/" + $0]!.bytes)
        })
    }
    static func splashTargetBytes(_ variant: SplashPackage.Variant) -> Int64 {
        splashRevision(variant).files.reduce(0) { $0 + $1.bytes }
    }
    static let splashExtraBytes = SplashPackage.companions.reduce(Int64(0)) { $0 + $1.bytes }
    static func splashTarget(_ variant: SplashPackage.Variant) -> URL {
        models.appendingPathComponent("Hub/\(variant.repo)/\(variant.revision)/\(variant.path)")
    }
    /// The reviewed build this listing offers, whatever revision is being browsed.
    static func splashVariant(_ revision: HubRevision) -> SplashPackage.Variant? {
        SplashPackage.variants.first { variant in
            guard revision.repo == variant.repo,
                  let selection = try? selection(revision, paths: [variant.path]),
                  selection.entries.count == 1, let entry = selection.entries.first else { return false }
            return pairedProjector(for: variant.path, in: revision) == nil && entry.sizes == splashRevision(variant).files.map(\.bytes)
        }
    }
    static func supportsSplashInstall(_ variant: SplashPackage.Variant) -> Bool {
        let id = "hub-" + registryKey(for: splashTarget(variant))
        return SplashPreference.read(id: id, controlRoot: models.appendingPathComponent("LocalModels")) != .llama
            && control("splash-install-supported").0
    }

    struct SplashStatus {
        let targetInstalled, currentDraft, hasVision: Bool

        init(_ variant: SplashPackage.Variant) {
            targetInstalled = Hub.alreadyInstalled(Hub.splashRevision(variant), paths: [variant.path])
            let package = try? SplashPackage(validating: Hub.splashTarget(variant))
            currentDraft = package?.currentDraft == true
            hasVision = package?.hasVision == true
        }

        func companionBytes(vision: Bool) -> Int64 {
            (currentDraft ? 0 : Hub.splashExtraBytes) + (vision && !hasVision ? SplashPackage.visionCompanion.bytes : 0)
        }
    }

    /// Register the ordinary GGUF before the optional companion transfer. An interrupted
    /// acceleration install leaves a usable model, and Resume never re-downloads the shards.
    static func installWithSplash(_ revision: HubRevision, paths: [String], vision: Bool = false, configuration: URLSessionConfiguration,
                                  progress: @escaping @Sendable (Transfer) -> Void) async throws -> URL {
        guard let variant = splashVariant(revision), paths.contains(variant.path),
              Set(paths).count == paths.count, !paths.contains(variant.folder + variant.second) else { throw HubError("Invalid Splash selection.") }
        let first = variant.path, pinned = splashRevision(variant), status = SplashStatus(variant)
        let targetBytes = status.targetInstalled ? 0 : splashTargetBytes(variant)
        let other = paths.filter { $0 != first }
        let others = other.isEmpty ? [] : try selection(revision, paths: other).files
        let extra = status.companionBytes(vision: vision)
        var total = targetBytes + extra
        for file in others {
            let (sum, overflow) = total.addingReportingOverflow(file.bytes)
            guard !overflow else { throw HubError("This selection is too large.") }
            total = sum
        }
        let combined = total
        let root: URL
        if status.targetInstalled {
            root = try selection(pinned, paths: [first]).root
        } else {
            root = try await install(pinned, paths: [first], configuration: configuration) {
                progress(Transfer(file: $0.file, received: $0.received, total: combined))
            }
        }
        if !other.isEmpty {
            _ = try await install(revision, paths: other, configuration: configuration) {
                progress(Transfer(file: $0.file, received: targetBytes + $0.received, total: combined))
            }
        }
        let model = root.appendingPathComponent(first)
        if extra == 0 { return root }
        guard supportsSplashInstall(variant) else {
            throw HubError("Model installed for llama.cpp. Splash is no longer available for this model on this Mac.")
        }
        // Keep resumable assets out of the model tree and external folder scans.
        let staging = root.appendingPathComponent(stageName)
        try directory(staging)
        let inputs = staging.appendingPathComponent("splash-inputs")
        try directory(inputs)
        let lock = try openDirectory(inputs)
        defer { try? lock.close() }
        guard flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { throw HubError("Another download is preparing Splash for this model.") }
        let package = try? SplashPackage(validating: model)
        let needsDraft = package?.currentDraft != true
        let needsVision = vision && package?.hasVision != true
        guard needsDraft || needsVision else { return root }
        let companions = SplashPackage.companions, projector = SplashPackage.visionCompanion
        let draft = inputs.appendingPathComponent(companions[0].revision)
        let visionRoot = inputs.appendingPathComponent(projector.revision)
        let projectorURL = needsVision ? visionRoot.appendingPathComponent(projector.path) : nil
        var disposable: [URL] = []
        do {
            if needsDraft {
                try directory(draft)
                let files = companions.map { HubFile(path: $0.path, bytes: $0.bytes) }
                try await fetch(files, repo: try repoParts(companions[0].repo), sha: companions[0].revision, root: draft,
                                configuration: configuration) {
                    progress(Transfer(file: "Splash draft · \($0.file)", received: combined - extra + $0.received, total: combined))
                }
                disposable += files.map { draft.appendingPathComponent($0.path) }
            }
            if let projectorURL {
                try directory(visionRoot)
                try await fetch([HubFile(path: projector.path, bytes: projector.bytes)], repo: try repoParts(projector.repo),
                                sha: projector.revision, root: visionRoot, configuration: configuration) {
                    progress(Transfer(file: "Splash vision · \($0.file)", received: combined - projector.bytes + $0.received, total: combined))
                }
                disposable.append(projectorURL)
            }
            try Task.checkCancellation()
            progress(Transfer(file: "Verifying and preparing Splash…", received: combined, total: combined))
            do {
                try SplashPackage.prepare(model: model, draft: needsDraft ? draft : package!.draft,
                                          tokenizer: inputs.appendingPathComponent("tokenizer"), projector: projectorURL)
            } catch let mismatch as SplashPackage.DigestMismatch {
                // Retry only the corrupt, disposable companion. Never remove a user's
                // base weights or re-download good inputs after cancellation/disk errors.
                if disposable.contains(where: { $0.path == mismatch.file.path }) {
                    try FileManager.default.removeItem(at: mismatch.file)
                }
                throw mismatch
            }
            // Never remove the lock directory while another process could acquire its inode.
            for file in disposable { try? FileManager.default.removeItem(at: file) }
        } catch {
            try Task.checkCancellation()
            throw HubError("Model installed for llama.cpp. Splash setup did not finish: \(error.localizedDescription)")
        }
        return root
    }

    static func selectedEntryIDs(_ revision: HubRevision, paths: [String]) -> Set<String> {
        guard let plan = try? selection(revision, paths: paths) else { return [] }
        return Set(plan.entries.map { entry in
            let url = entry.backend == "mlx" ? plan.root : plan.root.appendingPathComponent(entry.file.path)
            return "hub-" + registryKey(for: url)
        })
    }

    // A crash may leave a queue checkpoint after publication. Never discard an intent
    // whose bytes or registry commit are missing: Resume can finish registration offline.
    static func alreadyInstalled(_ revision: HubRevision, paths: [String]) -> Bool {
        guard let plan = try? selection(revision, paths: paths),
              plan.files.allSatisfy({ (try? existingSize(plan.root.appendingPathComponent($0.path))) == $0.bytes }) else { return false }
        for (file, sizes, projector, backend) in plan.entries {
            let url = backend == "mlx" ? plan.root : plan.root.appendingPathComponent(file.path)
            guard let record = registryEntry(at: recordURL(for: url)),
                  record.path == url.path, record.backend == backend, record.sizes == nil || record.sizes == sizes,
                  record.mmprojPath == projector.map({ plan.root.appendingPathComponent($0.path).path }), record.mmprojBytes == projector?.bytes,
                  projector.map({ ModelProjector.valid(plan.root.appendingPathComponent($0.path), expectedBytes: $0.bytes) }) ?? true,
                  installedEntry(record.path, sizes: sizes, backend: backend) else { return false }
        }
        return true
    }

    static func install(_ revision: HubRevision, paths: [String], configuration: URLSessionConfiguration = .ephemeral,
                        progress: @escaping @Sendable (Transfer) -> Void) async throws -> URL {
        let plan = try selection(revision, paths: paths)
        var root = models
        try directory(root)
        for component in ["Hub"] + plan.repo + [revision.sha] { root.appendPathComponent(component, isDirectory: true); try directory(root) }
        try await fetch(plan.files, repo: plan.repo, sha: revision.sha, root: root, namespace: revision.files,
                        projectors: plan.projectors, configuration: configuration, progress: progress)
        // Share the publication lock across quantizations. Trash takes it
        // exclusively before its final ownership check, never during transfer.
        let publication = plan.projectors.isEmpty ? nil : try openDirectory(models)
        defer { try? publication?.close() }
        if let publication, flock(publication.fileDescriptor, LOCK_SH | LOCK_NB) != 0 {
            throw HubError("Model removal is in progress. Retry the installation when it finishes.")
        }
        for (file, sizes, projector, backend) in plan.entries {
            if backend == "mlx" {
                guard installedEntry(root.path, sizes: sizes, backend: "mlx") else {
                    throw HubError("Invalid or incomplete MLX model directory: \(root.path)")
                }
                try register(root, name: "\(revision.repo) · MLX (\(revision.sha.prefix(8)))", sizes: sizes, backend: "mlx")
                continue
            }
            let url = root.appendingPathComponent(file.path)
            guard GGUF.isEntrypoint(url, parts: sizes.count) else {
                if FileManager.default.fileExists(atPath: recordURL(for: url).path) {
                    throw HubError("The registered model at \(url.path) is damaged. Restore it from backup or move it aside before retrying.")
                }
                throw HubError("\(file.path) is not a runnable GGUF model. Choose model weights rather than an adapter or other auxiliary file.")
            }
            guard installedEntry(url.path, sizes: sizes) else { throw HubError("Invalid or incomplete GGUF shard set: \(url.path)") }
            let proj = projector.map { root.appendingPathComponent($0.path) }
            if let proj, let projector, !ModelProjector.matches(proj, model: url) || !ModelProjector.valid(proj, expectedBytes: projector.bytes) {
                throw HubError("Invalid multimodal projector: \(projector.path)")
            }
            try register(url, name: "\(revision.repo) · \(file.path) (\(revision.sha.prefix(8)))", sizes: sizes,
                         mmprojPath: proj?.path, mmprojBytes: projector?.bytes)
        }
        return root
    }

    static func fetch(_ files: [HubFile], repo: [String], sha: String, root: URL,
                      namespace: [HubFile]? = nil, projectors: Set<String> = [], configuration: URLSessionConfiguration = .ephemeral,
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
                guard size == file.bytes else { throw HubError("Incomplete or different file at \(dest.path). Restore the pinned file from backup, or move it aside before retrying. Nothing was overwritten.") }
            } else {
                let name = partialName(repo: repo, sha: sha, file: file)
                let saved = try existingSize(staging.appendingPathComponent(name)) ?? 0
                guard saved <= file.bytes else { throw HubError("Oversized partial: \(staging.appendingPathComponent(name).path). Move it aside before retrying.") }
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
        if let free, required > free { throw HubError("Not enough disk space: need \(SizeText.bytes(required)), but only \(SizeText.bytes(free)) is available.") }
        let auth = pending.isEmpty ? nil : token(), selectionBytes = total
        var complete = total - required
        if pending.isEmpty { progress(Transfer(file: "Complete", received: complete, total: total)) }
        for entry in pending {
            try Task.checkCancellation()
            let file = entry.file, prefix = "\(entry.index + 1)/\(files.count) · \(file.path)", baseline = complete - entry.saved
            let req = try request(repo + ["resolve", sha] + file.path.components(separatedBy: "/"), token: auth)
            progress(Transfer(file: prefix, received: complete, total: total))
            try await download(file, entry.dest, stage: stage, name: entry.name, saved: entry.saved,
                               projector: projectors.contains(file.path), request: req, configuration: configuration) {
                progress(Transfer(file: prefix, received: baseline + $0, total: selectionBytes))
            }
            complete = baseline + file.bytes
            progress(Transfer(file: prefix, received: complete, total: total))
        }
        try Task.checkCancellation()
    }

    struct RegistryEntry: Codable, Equatable {
        let name: String, path: String
        let sizes: [Int64]?
        let sourceRoot: String?
        let mmprojPath: String?
        let mmprojBytes: Int64?
        let backend: String?

        init(name: String, path: String, sizes: [Int64]?, sourceRoot: String? = nil, mmprojPath: String? = nil, mmprojBytes: Int64? = nil, backend: String? = nil) {
            self.name = name; self.path = path; self.sizes = sizes; self.sourceRoot = sourceRoot; self.mmprojPath = mmprojPath
            self.mmprojBytes = mmprojBytes; self.backend = backend
        }
    }

    static func registryEntry(at url: URL) -> RegistryEntry? {
        guard let record = decodedEntry(at: url) else { return nil }
        if let root = record.sourceRoot {
            guard url.lastPathComponent == ModelFolderGrant.registryKey(for: record.path) + ".json", record.sizes?.isEmpty == false,
                  ModelFolderGrant.device(for: record.path, sourceRoot: root, in: ModelFolderIndex.app) != nil else { return nil }
        }
        return record
    }

    fileprivate static func decodedEntry(at url: URL) -> RegistryEntry? {
        // Even 65,535 decimal Int64 shard lengths fit comfortably in 2 MiB.
        guard let data = try? readLocalModelRecord(url, upTo: modelRegistryRecordLimit) else { return nil }
        return try? JSONDecoder().decode(RegistryEntry.self, from: data)
    }

    private static func recordURL(for entry: URL) -> URL {
        models.appendingPathComponent("LocalModels/installed/\(registryKey(for: entry)).json")
    }

    struct RemovalFile: Equatable, Sendable {
        let url: URL, group: String, name: String
        let device: dev_t, inode: ino_t, birth: Int, birthNanos: Int
        let bytes: Int64, modified: Int, modifiedNanos: Int

        fileprivate init(_ url: URL, group: String, name: String, attrs: stat) throws {
            guard attrs.st_mode & S_IFMT == S_IFREG, attrs.st_nlink == 1 else {
                throw HubError("Refusing to remove a linked or non-regular file: \(url.path)")
            }
            self.url = url; self.group = group; self.name = name
            device = attrs.st_dev; inode = attrs.st_ino
            birth = attrs.st_birthtimespec.tv_sec; birthNanos = attrs.st_birthtimespec.tv_nsec
            // A running worker can append a shutdown message to its reviewed log.
            let log = group == "Settings" && name == "server.log"
            bytes = log ? 0 : attrs.st_size
            modified = log ? 0 : attrs.st_mtimespec.tv_sec
            modifiedNanos = log ? 0 : attrs.st_mtimespec.tv_nsec
        }
    }

    struct ModelRemovalPlan: Equatable, Sendable {
        fileprivate let root: URL, id: String, weightsPath: String?
        fileprivate let items: [RemovalFile]
        fileprivate let packageRoot: URL?
        let packageFileCount: Int
        let weightCount: Int, totalBytes: Int64, location: String
    }

    private static func weightFamily(_ entry: URL) throws -> [URL] {
        guard entry.pathExtension.lowercased() == "gguf" else { throw HubError("Invalid model entry file.") }
        guard let piece = try shard(entry.lastPathComponent) else { return [entry] }
        guard piece.index == 1, piece.width <= 8, piece.total <= 65535 else { throw HubError("Invalid GGUF shard family.") }
        let folder = entry.deletingLastPathComponent()
        return (1...piece.total).map { folder.appendingPathComponent(piece.member($0, width: piece.width), isDirectory: false) }
    }

    // Stat only: do not read or hash multi-GiB weights for a speed measurement.
    // Include every shard so replacing a same-named local quant invalidates it.
    static func benchmarkIdentity(path: String, mlx: Bool, draft: String? = nil, projector: String? = nil,
                                  unchangedSince started: Double? = nil) -> String? {
        let entry = URL(fileURLWithPath: path, isDirectory: mlx)
        var files: [URL]
        if mlx {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: path), names.count <= 10_000 else { return nil }
            files = names.filter { $0.lowercased().hasSuffix(".safetensors") || $0.hasSuffix(".json") }.sorted().map { entry.appendingPathComponent($0) }
            guard files.contains(where: { $0.pathExtension.lowercased() == "safetensors" }) else { return nil }
        } else {
            guard let family = try? weightFamily(entry) else { return nil }
            files = family
        }
        if let draft {
            guard let family = try? weightFamily(URL(fileURLWithPath: draft)) else { return nil }
            files += family
        }
        if let projector { files.append(URL(fileURLWithPath: projector)) }
        return MeasuredStrategy.artifact(files, unchangedSince: started)
    }

    private static func managedWeights(_ id: String, path: String?, root: URL) throws -> (files: [URL], folder: URL, receipt: URL?) {
        let folder: URL, paths: [String]
        if let starter = StarterModel.defaults.first(where: { $0.id == id }) {
            folder = root.appendingPathComponent(starter.folder, isDirectory: true)
            paths = starter.artifacts.map(\.file)
        } else if id == CoderModel.id {
            folder = root.appendingPathComponent(CoderModel.directory, isDirectory: true)
            paths = CoderModel.shardPaths
        } else {
            let prefix = root.appendingPathComponent("Hub", isDirectory: true).path + "/"
            guard let path, ModelFolderGrant.clean(path), path.utf8.starts(with: prefix.utf8),
                  id == "hub-" + ModelFolderGrant.registryKey(for: path) else { throw HubError("Cannot verify the managed model path and installation record.") }
            let entry = URL(fileURLWithPath: path, isDirectory: false)
            guard !SplashPackage.contains(entry) else { throw HubError("Prepared Splash assets must be removed with their original model.") }
            let receipt = root.appendingPathComponent("LocalModels/installed/\(id.dropFirst(4)).json", isDirectory: false)
            guard let record = decodedEntry(at: receipt), record.sourceRoot == nil,
                  record.path.utf8.elementsEqual(path.utf8) else { throw HubError("The installation record changed or is unavailable.") }
            if record.backend == "mlx" {
                let dirURL = URL(fileURLWithPath: path, isDirectory: true)
                let handle = try openDirectory(dirURL)
                defer { try? handle.close() }
                var names: [String] = []
                try directoryNames(handle.fileDescriptor) { name in
                    guard let name, !name.hasPrefix("."), !name.lowercased().hasSuffix(".gguf") else { return }
                    names.append(name)
                }
                let files = names.sorted().map { dirURL.appendingPathComponent($0, isDirectory: false) }
                guard files.contains(where: { $0.pathExtension.lowercased() == "safetensors" }) else {
                    throw HubError("Invalid MLX model directory.")
                }
                return (files, dirURL, receipt)
            }
            guard !entry.lastPathComponent.lowercased().contains("mmproj") else { throw HubError("Invalid model entry file.") }
            let files = try weightFamily(entry)
            guard record.sizes == nil || record.sizes?.count == files.count else { throw HubError("Invalid model shard record.") }
            return (files, entry.deletingLastPathComponent(), receipt)
        }
        let files = paths.map { folder.appendingPathComponent($0, isDirectory: false) }
        guard path == nil || files.first?.path == path else { throw HubError("The model path changed.") }
        return (files, folder, nil)
    }

    private static func removalFile(_ url: URL, group: String, name: String) throws -> RemovalFile? {
        // info() opens all parent components with O_NOFOLLOW_ANY and stats only
        // the final directory entry, without following it (including dangling links).
        do {
            guard let attrs = try info(url) else { return nil }
            return try RemovalFile(url, group: group, name: name, attrs: attrs)
        } catch let error as POSIXError where error.code == .ENOENT { return nil }
    }

    // Quantizations may share a projector. Leave it in place if either its
    // identity or exclusive ownership is uncertain, including a damaged receipt.
    private static func unsharedProjector(for model: URL, receipt: URL) throws -> URL? {
        guard let record = decodedEntry(at: receipt), record.path == model.path, record.sourceRoot == nil,
              let path = record.mmprojPath, ModelFolderGrant.clean(path), let bytes = record.mmprojBytes else { return nil }
        let file = URL(fileURLWithPath: path, isDirectory: false)
        guard ModelProjector.matches(file, model: model), ModelProjector.valid(file, expectedBytes: bytes) else { return nil }
        let directory = receipt.deletingLastPathComponent()
        let handle = try openDirectory(directory)
        defer { try? handle.close() }
        var shared = false
        try directoryNames(handle.fileDescriptor) { name in
            guard !shared else { return }
            guard let name else { shared = true; return }
            guard name.hasSuffix(".json"), name != receipt.lastPathComponent else { return }
            guard let other = decodedEntry(at: directory.appendingPathComponent(name, isDirectory: false)) else {
                shared = true
                return
            }
            shared = other.mmprojPath?.caseInsensitiveCompare(path) == .orderedSame
        }
        return shared ? nil : file
    }

    private static let draftSidecarRegex = #/(?:^|[._-])(dflash2?|eagle3|dspark)(?:$|[._-])/#

    static func isDraftSidecar(_ path: String) -> Bool {
        let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        return name.firstMatch(of: draftSidecarRegex) != nil
    }

    static func removalPlan(for id: String, weightsPath: String?, sourceRoot: String?, root: URL = Hub.models) throws -> ModelRemovalPlan {
        guard sourceRoot == nil else { throw HubError("Folder-indexed models are not deleted from disk. Remove the scanned folder instead.") }
        let weights = try managedWeights(id, path: weightsPath, root: root)
        var items: [RemovalFile] = [], total: Int64 = 0
        var files = weights.files
        if let receipt = weights.receipt, let model = files.first, model.pathExtension.lowercased() == "gguf",
           let projector = try unsharedProjector(for: model, receipt: receipt) {
            files.append(projector)
        }
        for url in files {
            guard let file = try removalFile(url, group: "Weights", name: url.lastPathComponent) else { continue }
            let (sum, overflow) = total.addingReportingOverflow(file.bytes)
            guard !overflow else { throw HubError("Invalid model size.") }
            total = sum; items.append(file)
        }
        let weightCount = items.count, control = root.appendingPathComponent("LocalModels", isDirectory: true)
        func sidecar(_ url: URL, _ name: String) throws {
            if let file = try removalFile(url, group: "Settings", name: name) { items.append(file) }
        }
        var packageRoot: URL?, packageFileCount = 0
        if let entry = weights.files.first, let variant = SplashPackage.variant(for: entry),
           try info(entry.appendingPathExtension("splash")) != nil {
            // Never trash an unverified neighbor or arbitrary directory tree.
            // Pin individual reviewed files just as we do the original GGUF.
            guard let package = try? SplashPackage(validating: entry) else {
                throw HubError("The adjacent Splash package cannot be verified. Move it aside before removing this model.")
            }
            packageRoot = package.root
            for name in package.artifactPaths.sorted() {
                let url = package.root.appendingPathComponent(name)
                let parent = (name as NSString).deletingLastPathComponent
                let group = variant.directoryName + (parent.isEmpty ? "" : "/" + parent)
                guard let file = try removalFile(url, group: group, name: url.lastPathComponent) else {
                    throw HubError("The prepared Splash assets changed.")
                }
                let (sum, overflow) = total.addingReportingOverflow(file.bytes)
                guard !overflow else { throw HubError("Invalid Splash package size.") }
                total = sum; items.append(file); packageFileCount += 1
            }
            try sidecar(SplashPackage.receipt(entry), "splash-receipt.json")
        }
        if let receipt = weights.receipt {
            try sidecar(receipt, "receipt.json")
            try sidecar(receipt.deletingLastPathComponent().appendingPathComponent("local.roster.\(id).log"), "server.log")
        } else { try sidecar(weights.folder.appendingPathComponent("server.log"), "server.log") }
        for setting in ["ports", "caps", "ctx", "splash-ctx", "reasoning", "sampling", "parallel", "draft", "slotcache", "mmproj", "vision", "spec", "backend"] {
            try sidecar(control.appendingPathComponent("\(setting)/\(id)", isDirectory: false), setting)
        }
        try sidecar(control.appendingPathComponent("benchmarks/\(id).json", isDirectory: false), "benchmark.json")
        let slots = control.appendingPathComponent("slots/\(id)", isDirectory: true)
        let cache: FileHandle?
        do { cache = try openDirectory(slots) } catch let error as POSIXError where error.code == .ENOENT { cache = nil }
        if let cache {
            defer { try? cache.close() }
            var names: [String] = []
            try directoryNames(cache.fileDescriptor) { name in
                guard let name, names.count < 65_535 else { throw HubError("Cannot verify this model’s slot cache.") }
                names.append(name)
            }
            for name in names.sorted() {
                let url = slots.appendingPathComponent(name, isDirectory: false)
                guard let file = try removalFile(url, group: "Slot cache", name: name) else { throw HubError("The slot cache changed.") }
                items.append(file)
            }
        }
        guard !items.isEmpty else { throw HubError("No managed files were found to remove.") }
        return .init(root: root, id: id, weightsPath: weightsPath, items: items, packageRoot: packageRoot,
                     packageFileCount: packageFileCount, weightCount: weightCount, totalBytes: total, location: weights.folder.path)
    }

    static func trashManagedModel(_ plan: ModelRemovalPlan, drain: (FileHandle) throws -> Void,
                                  moveToTrash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws {
        let root = try openDirectory(plan.root)
        defer { try? root.close() }
        guard ModelFolderGrant.trustedRegistryDirectory(root.fileDescriptor) else { throw HubError("Unsafe model directory.") }
        let control = plan.root.appendingPathComponent("LocalModels", isDirectory: true)
        try directory(control)
        let dir = try openDirectory(control)
        defer { try? dir.close() }
        guard ModelFolderGrant.trustedRegistryDirectory(dir.fileDescriptor) else { throw HubError("Unsafe model control directory.") }
        let fd = openat(dir.fileDescriptor, "lifecycle.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? lock.close() }
        var attrs = stat()
        guard fstat(fd, &attrs) == 0, attrs.st_mode & S_IFMT == S_IFREG, attrs.st_nlink == 1, attrs.st_uid == geteuid(),
              flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw HubError("Another model operation is in progress, or the lifecycle lock is unsafe.") }
        func verify() throws {
            guard try removalPlan(for: plan.id, weightsPath: plan.weightsPath, sourceRoot: nil, root: plan.root) == plan else {
                throw HubError("The reviewed files changed. Review model removal again.")
            }
        }
        try verify()
        try drain(lock)
        guard flock(root.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw HubError("A vision projector is being registered. Review model removal again.")
        }
        try verify()
        try trashGroup(plan, moveToTrash: moveToTrash)
    }

    // Move only the reviewed inodes through pinned directory descriptors, then
    // trash ONE private directory. Failure on a later shard restores earlier
    // members without overwriting anything created at their original names.
    private static func trashGroup(_ plan: ModelRemovalPlan, moveToTrash: (URL) throws -> Void) throws {
        let root = try openDirectory(plan.root)
        defer { try? root.close() }
        guard ModelFolderGrant.trustedRegistryDirectory(root.fileDescriptor) else { throw HubError("Unsafe model directory.") }
        let name = "Roster removal \(plan.id) \(UUID().uuidString)"
        let url = plan.root.appendingPathComponent(name, isDirectory: true)
        guard mkdirat(root.fileDescriptor, name, 0o700) == 0 else { throw posixError() }
        let fd = openat(root.fileDescriptor, name, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        var groups = [String: FileHandle](), sources = [String: FileHandle]()
        defer { withExtendedLifetime((groups, sources)) {} }
        func stageDirectory(_ path: String) throws -> Int32 {
            if let known = groups[path] { return known.fileDescriptor }
            let parent = (path as NSString).deletingLastPathComponent
            let base = parent.isEmpty ? fd : try stageDirectory(parent)
            let name = (path as NSString).lastPathComponent
            guard mkdirat(base, name, 0o700) == 0 else { throw posixError() }
            let child = openat(base, name, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { throw posixError() }
            groups[path] = FileHandle(fileDescriptor: child, closeOnDealloc: true)
            return child
        }
        var moved = [(file: RemovalFile, source: Int32, stage: Int32)]()
        do {
            // The native Trash API takes a URL, not an fd. Pin the new directory's
            // file reference and check it against the opened inode before handing it over.
            guard let ref = CFURLCreateFileReferenceURL(nil, url as CFURL, nil)?.takeRetainedValue(),
                  CFURLIsFileReferenceURL(ref) else { throw HubError("Cannot identify the staging directory.") }
            for file in plan.items {
                let parent = file.url.deletingLastPathComponent()
                if sources[parent.path] == nil { sources[parent.path] = try openDirectory(parent) }
                let source = sources[parent.path]!.fileDescriptor, stage = try stageDirectory(file.group)
                func verify(_ dir: Int32, _ name: String) throws {
                    var attrs = stat()
                    guard fstatat(dir, name, &attrs, AT_SYMLINK_NOFOLLOW) == 0,
                          try RemovalFile(file.url, group: file.group, name: file.name, attrs: attrs) == file else {
                        throw HubError("The reviewed file was replaced: \(file.url.path)")
                    }
                }
                try verify(source, file.url.lastPathComponent)
                guard renameatx_np(source, file.url.lastPathComponent, stage, file.name, UInt32(RENAME_EXCL)) == 0 else { throw posixError() }
                moved.append((file, source, stage))
                try verify(stage, file.name)
            }
            var opened = stat(), referenced = stat()
            guard let resolved = CFURLCreateFilePathURL(nil, ref, nil)?.takeRetainedValue() as URL?,
                  fstat(fd, &opened) == 0, lstat(resolved.path, &referenced) == 0,
                  referenced.st_dev == opened.st_dev, referenced.st_ino == opened.st_ino else { throw HubError("The staging directory changed.") }
            try moveToTrash(ref as URL)
            if let package = plan.packageRoot {
                // Leave newly arrived data alone. Only remove original directories
                // that are now empty and still match our open handles.
                for url in ["target", "draft", "tokenizer", "vision"].map({ package.appendingPathComponent($0) }) + [package] {
                    guard let parent = sources[url.deletingLastPathComponent().path],
                          let dir = sources[url.path] else { continue }
                    var a = stat(), b = stat()
                    if fstat(dir.fileDescriptor, &a) == 0,
                       fstatat(parent.fileDescriptor, url.lastPathComponent, &b, AT_SYMLINK_NOFOLLOW) == 0,
                       a.st_dev == b.st_dev, a.st_ino == b.st_ino {
                        unlinkat(parent.fileDescriptor, url.lastPathComponent, AT_REMOVEDIR)
                    }
                }
            }
        } catch {
            var restored = true
            for (file, source, stage) in moved.reversed() {
                if renameatx_np(stage, file.name, source, file.url.lastPathComponent, UInt32(RENAME_EXCL)) != 0 { restored = false }
            }
            for group in groups.keys.sorted(by: { $0.count > $1.count }) { unlinkat(fd, group, AT_REMOVEDIR) }
            unlinkat(root.fileDescriptor, name, AT_REMOVEDIR)
            guard restored else { throw HubError("Removal was interrupted. Recover remaining files from \(url.path). No replacement was overwritten.") }
            throw error
        }
    }

    static func diskSizeBytes(for id: String, weightsPath: String?, sourceRoot: String?, root: URL = Hub.models) -> Int64? {
        let files: [URL], device: dev_t?
        if let sourceRoot {
            guard let path = weightsPath, id == "hub-" + ModelFolderGrant.registryKey(for: path),
                  let granted = ModelFolderGrant.device(for: path, sourceRoot: sourceRoot, in: root.appendingPathComponent("LocalModels")),
                  let family = try? weightFamily(URL(fileURLWithPath: path)) else { return nil }
            files = family; device = granted
        } else {
            guard let weights = try? managedWeights(id, path: weightsPath, root: root) else { return nil }
            files = weights.files; device = nil
        }
        var total: Int64 = 0
        for url in files {
            guard let attrs = try? info(url), attrs.st_mode & S_IFMT == S_IFREG, attrs.st_nlink == 1,
                  device == nil || attrs.st_dev == device else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(attrs.st_size)
            guard !overflow else { return nil }; total = sum
        }
        return total > 0 ? total : nil
    }

    private static func register(_ url: URL, name: String, sizes: [Int64], exclusive: Bool = false,
                                 mmprojPath: String? = nil, mmprojBytes: Int64? = nil, backend: String? = nil) throws {
        let app = models.appendingPathComponent("LocalModels"), entries = app.appendingPathComponent("installed")
        try directory(app); try directory(entries)
        let dest = recordURL(for: url)
        let data = try JSONEncoder().encode(RegistryEntry(name: name, path: url.path, sizes: sizes, mmprojPath: mmprojPath, mmprojBytes: mmprojBytes, backend: backend))
        if exclusive {
            let dir = try openDirectory(entries)
            defer { try? dir.close() }
            let tmp = ".receipt-" + UUID().uuidString
            let fd = openat(dir.fileDescriptor, tmp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw posixError() }
            defer { unlinkat(dir.fileDescriptor, tmp, 0) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data); try handle.close()
            if renameatx_np(dir.fileDescriptor, tmp, dir.fileDescriptor, dest.lastPathComponent, UInt32(RENAME_EXCL)) != 0 {
                guard errno == EEXIST else { throw posixError() }
                guard let saved = registryEntry(at: dest), saved.path == url.path, saved.sizes == sizes
                else { throw HubError("An incompatible import receipt already exists: \(dest.path)") }
            }
        } else {
            _ = try existingSize(dest)
            try data.write(to: dest, options: .atomic)
        }
    }
}

// Only these registry operations persist a model-folder grant. Chat and file import
// do not call them. Receipts are disposable; neither reconciliation nor removal ever
// modifies the selected folders.
enum ModelFolderIndex {
    fileprivate static let app = Hub.models.appendingPathComponent("LocalModels", isDirectory: true)
    private static let installed = app.appendingPathComponent("installed", isDirectory: true)
    private static let reserved = (["Hub", "LocalModels", CoderModel.name] + StarterModel.defaults.map(\.folder)).map {
        Hub.models.appendingPathComponent($0, isDirectory: true).path.lowercased()
    }

    fileprivate static func managed(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        return SplashPackage.contains(url) || reserved.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    static func folders() throws -> [URL] {
        try ModelFolderGrant.paths(in: app).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private static func ownedDirectory(_ url: URL, create: Bool) throws -> FileHandle? {
        let handle: FileHandle
        do { handle = try Hub.openDirectory(url) }
        catch let error as POSIXError where error.code == .ENOENT {
            guard create else { return nil }
            let parent = try Hub.openDirectory(url.deletingLastPathComponent())
            defer { try? parent.close() }
            guard ModelFolderGrant.trustedRegistryDirectory(parent.fileDescriptor) else { throw CocoaError(.fileWriteNoPermission) }
            if mkdirat(parent.fileDescriptor, url.lastPathComponent, 0o700) != 0 && errno != EEXIST { throw Hub.posixError() }
            handle = try Hub.openDirectory(url)
        }
        guard ModelFolderGrant.trustedRegistryDirectory(handle.fileDescriptor) else {
            throw HubError("Unsafe model registry directory: \(url.path)")
        }
        return handle
    }

    private static func locked(create: Bool, _ body: (Int32, [ModelFolderGrant]) throws -> Void) throws {
        guard let models = try ownedDirectory(Hub.models, create: create) else { return }
        defer { try? models.close() }
        guard let directory = try ownedDirectory(app, create: create) else { return }
        defer { try? directory.close() }
        guard flock(directory.fileDescriptor, LOCK_EX) == 0 else { throw Hub.posixError() }
        try body(directory.fileDescriptor, ModelFolderGrant.load(in: app))
    }

    // Atomic publication with explicit permissions (grants must not inherit a broad
    // umask). Never open a preexisting destination for writing.
    private static func publish(_ data: Data, as name: String, in dir: Int32, replace: Bool) throws {
        let temp = ".index-" + UUID().uuidString
        let fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Hub.posixError() }
        defer { unlinkat(dir, temp, 0) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: data); try file.close()
        let flags = replace ? UInt32(0) : UInt32(RENAME_EXCL)
        guard renameatx_np(dir, temp, dir, name, flags) == 0 else { throw Hub.posixError() }
    }

    private static func save(_ grants: [ModelFolderGrant], in dir: Int32) throws {
        let data = try JSONEncoder().encode(grants.sorted { $0.path < $1.path })
        guard grants.count <= 256, data.count <= ModelFolderGrant.byteLimit else { throw HubError("Too many saved model folders.") }
        try publish(data, as: ModelFolderGrant.filename, in: dir, replace: true)
    }

    static func add(_ url: URL) throws {
        guard !managed(url) else { throw HubError("This folder is already managed by Roster. Choose a different models folder.") }
        let grant = try Hub.localAccess(url) { try ModelFolderGrant.capture(url) }
        try locked(create: true) { dir, saved in
            if saved.contains(grant) { return }
            try save(saved.filter { $0.path != grant.path } + [grant], in: dir)
        }
    }

    private static func entry(_ path: String, root: String, sizes: [Int64], mmprojPath: String?, mmprojBytes: Int64?, backend: String? = nil) -> Hub.RegistryEntry {
        let relative = String(decoding: path.utf8.dropFirst(root.utf8.count + 1), as: UTF8.self)
        return .init(name: "Folder · \(relative)", path: path, sizes: sizes, sourceRoot: root, mmprojPath: mmprojPath, mmprojBytes: mmprojBytes, backend: backend)
    }

    // Ignore unknown receipts, even at a colliding name. Only a folder receipt
    // with its own path-derived key can be replaced or pruned by this index.
    private static func receipts(in dir: Int32, _ body: (String, Hub.RegistryEntry?) throws -> Void) throws {
        var names = [String]()
        try Hub.directoryNames(dir) { name in
            if let name, name.utf8.count == 69, name.hasSuffix(".json"),
               name.utf8.prefix(64).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) { names.append(name) }
        }
        for name in names {
            let url = installed.appendingPathComponent(name, isDirectory: false)
            if let record = Hub.decodedEntry(at: url), record.sourceRoot != nil,
               name == ModelFolderGrant.registryKey(for: record.path) + ".json" { try body(name, record) }
            else { try body(name, nil) }
        }
    }

    private static func erase(_ name: String, in dir: Int32) throws {
        if unlinkat(dir, name, 0) != 0 && errno != ENOENT { throw Hub.posixError() }
    }

    static func remove(_ url: URL) throws {
        try locked(create: false) { dir, saved in
            let remaining = saved.filter { !$0.path.utf8.elementsEqual(url.path.utf8) }
            if remaining.count != saved.count { try save(remaining, in: dir) }
            guard let directory = try ownedDirectory(installed, create: false) else { return }
            defer { try? directory.close() }
            let fd = directory.fileDescriptor
            let ordered = remaining.sorted { $0.path.utf8.count > $1.path.utf8.count }
            try receipts(in: fd) { name, old in
                guard let old, old.sourceRoot?.utf8.elementsEqual(url.path.utf8) == true else { return }
                // Revoking a nested source must not remove an entry still covered by a
                // live enclosing grant on the same volume.
                if let sizes = old.sizes, let other = ordered.first(where: { $0.contains(old.path) &&
                    Hub.installedEntry(old.path, sizes: sizes, sourceRoot: $0.path, backend: old.backend) }) {
                    let replacement = entry(old.path, root: other.path, sizes: sizes, mmprojPath: old.mmprojPath, mmprojBytes: old.mmprojBytes, backend: old.backend)
                    try publish(JSONEncoder().encode(replacement), as: name, in: fd, replace: true)
                } else { try erase(name, in: fd) }
            }
        }
    }

    @discardableResult
    static func scan() throws -> (models: Int, changed: Bool) {
        var count = 0, changed = false
        try locked(create: false) { _, saved in
            var desired = [String: Hub.RegistryEntry](), failed = Set<String>(), firstError: Error?
            let roots = Set(saved.map(\.path))
            for grant in saved {
                let folder = URL(fileURLWithPath: grant.path, isDirectory: true)
                guard !managed(folder) else { continue }
                do {
                    try Hub.localAccess(folder) {
                        try Hub.discover(in: folder, grant: grant, excluding: roots) { url, files, projector, backend in
                            let name = ModelFolderGrant.registryKey(for: url.path) + ".json"
                            desired[name] = entry(url.path, root: grant.path, sizes: files.map(\.bytes), mmprojPath: projector?.path, mmprojBytes: projector?.bytes, backend: backend)
                        }
                    }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    // A traversal limit or permission failure is not proof the old
                    // entries disappeared. Keep that source's last index and report it.
                    failed.insert(grant.path)
                    if firstError == nil { firstError = error }
                }
            }
            try Task.checkCancellation()
            if let directory = try ownedDirectory(installed, create: !desired.isEmpty) {
                defer { try? directory.close() }
                let fd = directory.fileDescriptor
                try receipts(in: fd) { name, old in
                    let replacement = desired.removeValue(forKey: name)
                    guard let old, let root = old.sourceRoot else { return }
                    if let replacement {
                        count += 1
                        if replacement != old && !failed.contains(replacement.sourceRoot ?? "") {
                            try publish(JSONEncoder().encode(replacement), as: name, in: fd, replace: true)
                            changed = true
                        }
                    } else if failed.contains(root) { count += 1 }
                    else { try erase(name, in: fd); changed = true }
                }
                for (name, record) in desired where !failed.contains(record.sourceRoot ?? "") {
                    try publish(JSONEncoder().encode(record), as: name, in: fd, replace: false)
                    count += 1; changed = true
                }
            }
            if let firstError { throw firstError }
        }
        return (count, changed)
    }
}
