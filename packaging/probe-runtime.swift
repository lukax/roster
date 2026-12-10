import CryptoKit
import Darwin
import Foundation
import libxml2.HTMLparser

private func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
    // All patterns are constants, not server input.
    try! NSRegularExpression(pattern: pattern, options: options)
}

private extension NSRegularExpression {
    func firstGroup(in text: String) -> String? {
        let s = text as NSString
        guard let m = firstMatch(in: text, range: NSRange(location: 0, length: s.length)) else { return nil }
        return s.substring(with: m.range(at: 1))
    }

    func groups(in text: String) -> [String] {
        let s = text as NSString
        return matches(in: text, range: NSRange(location: 0, length: s.length)).map { s.substring(with: $0.range(at: 1)) }
    }
}

// These are the literal import forms emitted by the pinned Rollup/SvelteKit dist.
private let staticImport = regex(#"(?:^|(?<=[;}]))\s*(?:import\s*(?:[\w$*{},\s]+?\bfrom\s*)?|export\s*(?:\*|\{[^}]*\})\s*from\s*)["']([^"']+)["']"#, .anchorsMatchLines)
private let dynamicImport = regex(#"\bimport\s*\(\s*["']([^"']+)["']\s*\)"#)
private let importCall = regex(#"\bimport\s*\("#)
private let externalScriptURL = regex(#"https?://|["'`]//"#, .caseInsensitive)
private let dependencyTable = regex(#"\b__vite__mapDeps\s*=[^;\n]*?\.f\s*=\s*(\[[^\]\n]*\])"#)
private let cssReference = regex(#"(?:\burl\(\s*["']?([^)\s'\"]+)|@import\s+["']([^"']+))"#, .caseInsensitive)

private struct Asset: Hashable {
    let path: String
    let kind: String

    init(_ path: String, _ kind: String) { self.path = path; self.kind = kind }
}

private func cssAssets(_ text: String) -> [Asset] {
    let s = text as NSString
    return cssReference.matches(in: text, range: NSRange(location: 0, length: s.length)).compactMap { match in
        let imported = match.range(at: 2).location != NSNotFound
        let ref = s.substring(with: match.range(at: imported ? 2 : 1))
        return ref.hasPrefix("data:") || ref.hasPrefix("#") ? nil : Asset(ref, imported ? "css" : "")
    }
}

// Resolve path and query only. The socket destination never comes from the HTML,
// even for an absolute URL that claims to have the right host.
private func localPath(_ parent: String, _ reference: String) throws -> String {
    let ref = reference.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !ref.isEmpty, !ref.hasPrefix("//"), !ref.contains("\\"),
          ref.rangeOfCharacter(from: .controlCharacters) == nil,
          let relative = URLComponents(string: ref), relative.scheme == nil, relative.host == nil,
          let base = URL(string: "http://127.0.0.1" + parent),
          let url = URL(string: ref, relativeTo: base),
          let resolved = URLComponents(url: url, resolvingAgainstBaseURL: true),
          resolved.scheme == "http", resolved.host == "127.0.0.1", resolved.port == nil,
          resolved.user == nil, resolved.password == nil, resolved.percentEncodedPath.hasPrefix("/") else {
        throw PackagingError("non-local or empty bootstrap reference in \(parent): \(reference.debugDescription)")
    }
    return resolved.percentEncodedPath + (resolved.percentEncodedQuery.map { "?" + $0 } ?? "")
}

private func whitespace(_ byte: UInt8) -> Bool { byte == 32 || (9...13).contains(byte) }

private final class BootstrapIndex {
    var base = "/"
    var assets: [Asset] = []
    private var hasEntry = false
    private var closed: Set<String> = []
    private var inlineTag: String?
    private var inlineBytes = Data()
    private var error: Error?
    private var parser: htmlParserCtxtPtr?

    private static func index(_ context: UnsafeMutableRawPointer?) -> BootstrapIndex {
        Unmanaged<BootstrapIndex>.fromOpaque(context!).takeUnretainedValue()
    }

    init(html: Data) throws {
        // SAX only: no DOM builder, DTD/entity loader, or network callbacks.
        var sax = htmlSAXHandler()
        sax.startElement = { context, name, attributes in
            let index = BootstrapIndex.index(context)
            guard index.error == nil, let name else { return }
            var attrs: [String: String] = [:]
            var a = attributes
            while let key = a?.pointee {
                attrs[String(cString: key)] = a?[1].map { String(cString: $0) } ?? ""
                a = a?.advanced(by: 2)
            }
            do { try index.start(String(cString: name), attrs) } catch { index.error = error }
        }
        sax.characters = { context, bytes, count in
            let index = BootstrapIndex.index(context)
            if index.inlineTag != nil, let bytes, count > 0 { index.inlineBytes.append(bytes, count: Int(count)) }
        }
        sax.cdataBlock = sax.characters
        sax.endElement = { context, name in
            let index = BootstrapIndex.index(context)
            guard index.error == nil, let name else { return }
            do { try index.end(String(cString: name)) } catch { index.error = error }
        }
        guard let size = Int32(exactly: html.count),
              let ctxt = htmlCreatePushParserCtxt(&sax, Unmanaged.passUnretained(self).toOpaque(), nil, 0, nil, XML_CHAR_ENCODING_UTF8) else {
            throw PackagingError("cannot initialize embedded HTML parser")
        }
        parser = ctxt
        defer { parser = nil; htmlFreeParserCtxt(ctxt) }
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NODEFDTD.rawValue | HTML_PARSE_IGNORE_ENC.rawValue
        _ = htmlCtxtUseOptions(ctxt, Int32(options))
        // HTML5 elements can be unknown to libxml's HTML4 grammar. Validate the
        // bootstrap document and its explicit closing tags, not HTML4 conformance.
        html.withUnsafeBytes { bytes in
            _ = htmlParseChunk(ctxt, bytes.bindMemory(to: CChar.self).baseAddress, size, 0)
        }
        let status = htmlParseChunk(ctxt, "\n", 1, 1)
        guard status == 0 || status == XML_HTML_UNKNOWN_TAG.rawValue else {
            throw PackagingError("invalid embedded HTML document (libxml error \(status))")
        }
        if let error { throw error }
        guard closed.contains("body"), closed.contains("html"), hasEntry else {
            throw PackagingError("root is not a Llama Chat HTML document with a JavaScript entry point")
        }
    }

    private func start(_ tag: String, _ attrs: [String: String]) throws {
        if tag == "base", let href = attrs["href"] {
            base = try localPath("/", href)
        } else if tag == "meta", attrs["http-equiv"]?.lowercased() == "refresh" {
            throw PackagingError("unexpected redirect in embedded index")
        } else if tag == "link", let href = attrs["href"] {
            let rel = Set((attrs["rel"] ?? "").lowercased().split(whereSeparator: { $0.isWhitespace }))
            var kind = attrs["as"] ?? ""
            if rel.contains("modulepreload") { kind = "js" }
            else if rel.contains("stylesheet") { kind = "css" }
            else if rel.contains("manifest") { kind = "manifest" }
            else if !rel.isDisjoint(with: ["icon", "apple-touch-icon", "apple-touch-startup-image"]) { kind = "image" }
            assets.append(Asset(href, kind))
        } else if let src = attrs["src"] {
            assets.append(Asset(src, tag == "script" ? "entry" : ""))
            if tag == "script" { hasEntry = true }
        }
        if tag == "script" || tag == "style" { inlineTag = tag }
    }

    private func end(_ tag: String) throws {
        if tag == "body" || tag == "html", explicitlyClosed(tag) { closed.insert(tag) }
        guard tag == inlineTag else { return }
        defer { inlineTag = nil; inlineBytes.removeAll(keepingCapacity: true) }
        let text = String(decoding: inlineBytes, as: UTF8.self)
        if tag == "style" { assets += cssAssets(text); return }
        let range = NSRange(text.startIndex..., in: text)
        guard externalScriptURL.firstMatch(in: text, range: range) == nil else {
            throw PackagingError("non-local URL in inline bootstrap script")
        }
        var imports = dynamicImport.groups(in: text)
        guard imports.count == importCall.numberOfMatches(in: text, range: range) else {
            throw PackagingError("unrecognized computed import in inline bootstrap script")
        }
        imports += staticImport.groups(in: text)
        assets += imports.map { Asset($0, "entry") }
        if !imports.isEmpty { hasEntry = true }
    }

    private func explicitlyClosed(_ tag: String) -> Bool {
        // libxml also emits endElement for implied closes (e.g. </html> closing
        // an unterminated body). Check the token just consumed at its SAX cursor.
        guard let input = parser?.pointee.input?.pointee, let cur = input.cur, let base = input.base,
              cur > base, cur[-1] == 62 else { return false }
        var p = cur - 1
        while p > base, whitespace(p[-1]) { p -= 1 }
        let token = "</" + tag
        guard base.distance(to: p) >= token.utf8.count else { return false }
        p -= token.utf8.count
        return token.utf8.enumerated().allSatisfy { i, b in p[i] == b || ((65...90).contains(p[i]) && p[i] + 32 == b) }
    }
}

private struct Response {
    let mime: String
    let body: Data

    func text(_ path: String) throws -> String {
        guard let value = String(data: body, encoding: .utf8) else { throw PackagingError("\(path): invalid UTF-8") }
        return value
    }
}

private struct HTTPProbe {
    let port: UInt16
    let home: URL

    // Bad content can mean “no usable version.json”; transport/IO errors still
    // abort the inventory even for that optional endpoint.
    func fetch(_ path: String) throws -> Result<Response, PackagingError> {
        let raw = home.appendingPathComponent("response.gz")
        // No curlrc, proxies, URL globbing, credentials, cookies or redirects.
        let info = try runTool("/usr/bin/curl", ["--disable", "--noproxy", "*", "--proxy", "", "--proto", "=http",
            "--globoff", "--path-as-is", "--silent", "--show-error", "--max-time", "5",
            "--header", "Accept-Encoding: gzip", "--output", raw.path, "--write-out",
            "%{response_code}\n%{content_type}\n%header{content-encoding}", "http://127.0.0.1:\(port)" + path], captureOutput: true)
        let fields = info.components(separatedBy: "\n")
        guard fields.first == "200" else { return .failure(PackagingError("\(path): HTTP \(fields.first ?? "unknown")")) }
        let encoding = fields.count > 2 ? fields[2].lowercased() : ""
        var output = raw
        if encoding == "gzip" {
            // gzip verifies the trailer as well as the deflate stream; curl's
            // streaming decoder alone need not notice a missing gzip trailer.
            let input = try FileHandle(forReadingFrom: raw)
            defer { try? input.close() }
            guard try input.read(upToCount: 2) == Data([0x1f, 0x8b]) else {
                return .failure(PackagingError("\(path): invalid gzip header"))
            }
            do { try runTool("/usr/bin/gzip", ["-dfn", raw.path]) }
            catch { return .failure(PackagingError("\(path): invalid gzip response: \(error)")) }
            output = raw.deletingPathExtension()
        } else if encoding != "" && encoding != "identity" {
            return .failure(PackagingError("\(path): unexpected encoding \(encoding)"))
        }
        let mime = fields.count > 1 ? fields[1].components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces).lowercased() : ""
        let body = try Data(contentsOf: output)
        guard body.contains(where: { !whitespace($0) }) else { return .failure(PackagingError("\(path): empty response")) }
        return .success(Response(mime: mime, body: body))
    }
}

private func identifiesChat(_ text: String) -> Bool {
    text.range(of: "llama chat", options: .caseInsensitive) != nil || text.range(of: "llama.cpp", options: .caseInsensitive) != nil
}

private struct WebManifest: Decodable {
    let name: String
    struct Icon: Decodable { let src: String }
    let icons: [Icon]?
}

private func inspectUI(_ http: HTTPProbe) throws -> String {
    let root = try http.fetch("/").get()
    guard root.mime == "text/html" else { throw PackagingError("root is not a Llama Chat HTML document") }
    var identified = identifiesChat(try root.text("/"))
    let index = try BootstrapIndex(html: root.body)
    var digests = ["/": SHA256.hash(data: root.body)]
    var queue = try index.assets.map { Asset(try localPath(index.base, $0.path), $0.kind) }
    var seen: Set<Asset> = []
    while let asset = queue.popLast() {
        guard seen.insert(asset).inserted else { continue }
        let path = asset.path, kind = asset.kind
        let res = try http.fetch(path).get()
        let prefix = res.body.drop(while: whitespace)
        guard res.mime != "text/html", !prefix.starts(with: "<!doctype html".utf8), !prefix.starts(with: "<html".utf8) else {
            throw PackagingError("\(path): got an HTML page instead of an asset")
        }
        digests[path] = SHA256.hash(data: res.body)
        let file = path.prefix(while: { $0 != "?" })
        var refs: [Asset] = []
        if ["entry", "js", "script"].contains(kind) || file.hasSuffix(".js") || file.hasSuffix(".mjs") {
            guard ["text/javascript", "application/javascript"].contains(res.mime) else { throw PackagingError("\(path): not JavaScript (\(res.mime))") }
            let source = try res.text(path)
            var imports = staticImport.groups(in: source)
            if kind == "entry" || path.contains("/immutable/entry/") {
                imports += dynamicImport.groups(in: source)
                if let table = dependencyTable.firstGroup(in: source) {
                    refs += try JSONDecoder().decode([String].self, from: Data(table.utf8)).map { Asset($0, "") }
                }
            }
            refs += imports.map { Asset($0, "js") }
        } else if ["css", "style"].contains(kind) || res.mime == "text/css" {
            guard res.mime == "text/css" else { throw PackagingError("\(path): not CSS (\(res.mime))") }
            refs = cssAssets(try res.text(path))
        } else if kind == "manifest" {
            let manifest = try JSONDecoder().decode(WebManifest.self, from: res.body)
            identified = identified || identifiesChat(manifest.name)
            refs = (manifest.icons ?? []).map { Asset($0.src, "image") }
        } else if kind == "image", !res.mime.hasPrefix("image/") {
            throw PackagingError("\(path): not an image (\(res.mime))")
        }
        for ref in refs { queue.append(Asset(try localPath(path, ref.path), ref.kind)) }
    }
    guard identified else { throw PackagingError("embedded frontend does not identify itself as Llama Chat") }

    for path in ["/_app/version.json", "/version.json"] {
        if case .success(let response) = try http.fetch(path), let version = buildVersion(response.body) { return "build " + version }
    }
    var hash = SHA256()
    for path in digests.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
        var key = Data(path.utf8)
        key.append(0)
        hash.update(data: key)
        digests[path]!.withUnsafeBytes { hash.update(bufferPointer: $0) }
    }
    return "bootstrap SHA-256 " + hash.finalize().map { String(format: "%02x", $0) }.joined()
}

private func buildVersion(_ body: Data) -> String? {
    guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
    let version: String
    if let string = object["version"] as? String { version = string }
    else if let n = object["version"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
            let text = String(data: body, encoding: .utf8) {
        // Preserve the JSON integer's exact digits, even beyond NSNumber's
        // precision. Floating-point tokens (including 1.0 and 1e0) are not IDs.
        let tokens = regex(#""(?:\\.|[^"\\])*"|(-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)"#)
        let quoted = NSMutableString(string: text)
        for m in tokens.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() where m.range(at: 1).location != NSNotFound {
            quoted.replaceCharacters(in: m.range, with: "\"" + quoted.substring(with: m.range) + "\"")
        }
        guard let data = quoted.data(using: String.Encoding.utf8.rawValue),
              let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let number = values["version"] as? String,
              number.range(of: #"\A-?[0-9]+\z"#, options: .regularExpression) != nil else { return nil }
        version = number == "-0" ? "0" : number
    } else { return nil }
    return version.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._+:-]{0,127}\z"#, options: .regularExpression) != nil ? version : nil
}

private func waitForExit(_ process: Process, seconds: Int) -> Bool {
    let deadline = DispatchTime.now() + .seconds(seconds)
    while process.isRunning, DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    return !process.isRunning
}

private func reap(_ process: Process) {
    if process.isRunning {
        process.terminate()
        if !waitForExit(process, seconds: 3) { kill(process.processIdentifier, SIGKILL) }
    }
    process.waitUntilExit()
}

private func launch(_ server: URL, _ args: [String], home: URL, log: URL) throws -> Process {
    guard FileManager.default.createFile(atPath: log.path, contents: nil) else { throw PackagingError("cannot create \(log.path)") }
    let out = try FileHandle(forWritingTo: log)
    defer { try? out.close() }
    let process = Process()
    process.executableURL = server
    process.arguments = args
    process.currentDirectoryURL = home
    // Inventory needs no GPU. Avoid first-run Metal initialization on virtualized Macs.
    process.environment = ["HOME": home.path, "TMPDIR": home.path, "PATH": "/usr/bin:/bin", "LC_ALL": "C", "GGML_METAL_DEVICES": "0"]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = out; process.standardError = out
    try process.run()
    return process
}

private func runtimeVersion(_ server: URL, home: URL, release: String) throws -> String {
    let log = home.appendingPathComponent("version.log")
    let process = try launch(server, ["--version"], home: home, log: log)
    defer { reap(process) }
    guard waitForExit(process, seconds: 15) else { throw PackagingError("staged llama-server --version timed out") }
    guard process.terminationStatus == 0 else { throw PackagingError("staged llama-server --version exited \(process.terminationStatus)") }
    let output = try String(contentsOf: log, encoding: .utf8)
    guard let version = regex(#"^version: ([0-9][^\r\n]{0,159})$"#, .anchorsMatchLines).firstGroup(in: output),
          version.unicodeScalars.allSatisfy({ scalar in
              switch scalar.properties.generalCategory {
              case .control, .format, .privateUse, .surrogate, .unassigned, .paragraphSeparator, .lineSeparator: return false
              case .spaceSeparator: return scalar == " "
              default: return true
              }
          }) else { throw PackagingError("staged llama-server did not report its version") }
    guard let build = regex(#"\(build ([0-9]+), commit "#).firstGroup(in: version) ?? regex(#"\A([0-9]+) \([^()]+\)\z"#).firstGroup(in: version) else {
        throw PackagingError("staged llama-server did not identify its build number")
    }
    guard "b" + build == release else { throw PackagingError("Expected \(release), but the staged runtime reports b\(build).") }
    return version
}

private func webVersion(_ server: URL, home: URL) throws -> String {
    let models = home.appendingPathComponent("models")
    try FileManager.default.createDirectory(at: models, withIntermediateDirectories: false)
    let log = home.appendingPathComponent("probe.log")
    let process = try launch(server, ["--offline", "--host", "127.0.0.1", "--port", "0", "--threads-http", "2",
        "--models-dir", models.path, "--no-models-autoload", "--ui", "--path", ""], home: home, log: log)
    defer { reap(process) }
    let reader = try FileHandle(forReadingFrom: log)
    defer { try? reader.close() }
    let address = regex(#"listening on http://127\.0\.0\.1:([0-9]+)(?=[/\s])"#)
    let deadline = DispatchTime.now() + .seconds(60)
    var tail = ""
    while process.isRunning, DispatchTime.now() < deadline {
        if let bytes = try reader.read(upToCount: 65536), !bytes.isEmpty {
            tail += String(decoding: bytes, as: UTF8.self)
            if let number = address.firstGroup(in: tail), let port = UInt16(number), port != 0, process.isRunning {
                return try inspectUI(HTTPProbe(port: port, home: home))
            }
            tail = String(tail.suffix(2048))
        } else { Thread.sleep(forTimeInterval: 0.05) }
    }
    if let last = try reader.readToEnd() { tail += String(decoding: last, as: UTF8.self) }
    throw PackagingError("staged server did not start on loopback:\n" + tail.suffix(2048))
}

func probeRuntime(_ args: [String]) throws {
    guard args.count == 4 else { throw PackagingError("Usage: runtime-tool probe SERVER DESTINATION WORK RELEASE") }
    do {
        let server = URL(fileURLWithPath: args[0]).standardizedFileURL.resolvingSymlinksInPath()
        let destination = URL(fileURLWithPath: args[1])
        let work = URL(fileURLWithPath: args[2], isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        let home = work.appendingPathComponent("probe-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let version = try runtimeVersion(server, home: home, release: args[3])
        let inventory = ["llamaVersion": version, "webVersion": try webVersion(server, home: home)]
        try PropertyListSerialization.data(fromPropertyList: inventory, format: .xml, options: 0).write(to: destination, options: .atomic)
    } catch {
        throw PackagingError("Cannot inventory the bundled llama.cpp and Llama Chat: \(error)")
    }
}
