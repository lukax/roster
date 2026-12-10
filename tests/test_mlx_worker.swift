// Run against a built mlx-worker with its Metal bundle; no model download or install.
import Darwin
import Foundation

private typealias Object = [String: Any]

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private func equal<T: Equatable>(_ actual: T, _ expected: T, line: Int = #line) throws {
    guard actual == expected else { throw Failure("line \(line): expected \(expected), got \(actual)") }
}

private func encode(_ value: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: value, options: .sortedKeys)
}

// A fixed seed makes the F32 weights independent of the system RNG.
private struct FixtureRandom {
    var state: UInt64 = 42
    mutating func unit() -> Double {
        state &+= 0x9e3779b97f4a7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return Double((z ^ (z >> 31)) >> 11) * 0x1p-53
    }
}

private func tinyLlama(at folder: URL) throws {
    func save(_ name: String, _ value: Object) throws {
        try encode(value).write(to: folder.appendingPathComponent(name))
    }
    let words = ["<unk>", "<eos>", "a", "b", "c"]
    let vocab = Dictionary(uniqueKeysWithValues: words.enumerated().map { ($0.element, $0.offset) })
    let dim = 64
    try save("config.json", ["model_type": "llama", "hidden_size": dim, "num_hidden_layers": 1,
                             "num_attention_heads": 1, "num_key_value_heads": 1, "intermediate_size": dim,
                             "vocab_size": vocab.count, "rms_norm_eps": 1e-5, "tie_word_embeddings": true])
    // Check the roles, ordering and argument types actually visible to the tokenizer.
    let template = """
    {% if messages[0].content in ['bare', 'preface'] %}
            {% set m = messages[1] %}{% set calls = m.tool_calls %}
            {% if messages|length != 5 or m.role != 'assistant' or calls|length != 2
                  or m.content != ('intro' if messages[0].content == 'preface' else '')
                  or calls[0].id != 'id1' or calls[0].function.name != 'lookup'
                  or calls[0].function.arguments.path != 'report.md'
                  or calls[0].function.arguments.opts[0] is not integer or calls[0].function.arguments.opts[0] != 1
                  or calls[0].function.arguments.opts[1] is not true or calls[0].function.arguments.opts[2] is not none
                  or calls[1].type != 'function' or calls[1].id != 'id2' or calls[1].function.name != 'list'
                  or messages[2].role != 'tool' or messages[2].tool_call_id != 'id2'
                  or messages[2].name != 'list' or messages[2].content != 'second'
                  or messages[3].role != 'tool' or messages[3].tool_call_id != 'id1'
                  or messages[3].name != 'lookup' or messages[3].content != 'first'
                  or messages[4].role != 'user' or messages[4].content != 'continue' %}
                {{ raise_exception('lost or reordered tool history') }}
            {% endif %}a b c
            {% else %}{% for m in messages %}{{ m.content }} {% endfor %}{% endif %}
    """
    try save("tokenizer_config.json", ["tokenizer_class": "GPT2Tokenizer", "unk_token": "<unk>",
                                       "eos_token": "<eos>", "chat_template": template])
    try save("tokenizer.json", ["model": ["type": "BPE", "vocab": vocab, "merges": []] as Object,
                                "added_tokens": [], "pre_tokenizer": ["type": "WhitespaceSplit"]])

    var header: Object = [:], weights: [UInt32] = [], rng = FixtureRandom()
    func tensor(_ name: String, _ shape: [Int], _ value: (Int) -> Float) {
        let start = weights.count * 4
        for i in 0..<shape.reduce(1, *) { weights.append(value(i).bitPattern.littleEndian) }
        header[name + ".weight"] = ["shape": shape, "dtype": "F32", "data_offsets": [start, weights.count * 4]] as Object
    }
    tensor("model.embed_tokens", [vocab.count, dim]) { $0 < 2 * dim ? 0 : Float(rng.unit()) }
    for norm in ["norm", "layers.0.input_layernorm", "layers.0.post_attention_layernorm"] {
        tensor("model." + norm, [dim]) { _ in 1 }
    }
    for name in ["self_attn.q_proj", "self_attn.k_proj", "self_attn.v_proj", "self_attn.o_proj",
                 "mlp.gate_proj", "mlp.up_proj", "mlp.down_proj"] {
        tensor("model.layers.0." + name, [dim, dim]) { _ in Float(-0.02 + 0.04 * rng.unit()) }
    }
    var encoded = try encode(header)
    encoded.append(Data(repeating: 0x20, count: (8 - encoded.count % 8) % 8))
    var size = UInt64(encoded.count).littleEndian
    var file = withUnsafeBytes(of: &size) { Data($0) }
    file.append(encoded)
    weights.withUnsafeBytes { file.append(contentsOf: $0) }
    try file.write(to: folder.appendingPathComponent("model.safetensors"))
}

// Strict accessors: absent keys, wrong types and empty event lists are test failures, not process traps.
private enum JSON: Decodable, Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSON]), object([String: JSON])
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSON].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSON].self)) }
    }
    var fields: [String: JSON] {
        get throws {
            guard case let .object(fields) = self else { throw Failure("expected object, got \(self)") }
            return fields
        }
    }
    subscript(_ key: String) -> JSON {
        get throws {
            guard let value = try fields[key] else { throw Failure("missing \(key) in \(self)") }
            return value
        }
    }
    subscript(_ i: Int) -> JSON {
        get throws {
            guard case let .array(values) = self, values.indices.contains(i) else { throw Failure("missing [\(i)] in \(self)") }
            return values[i]
        }
    }
    var text: String {
        get throws {
            guard case let .string(s) = self else { throw Failure("expected string, got \(self)") }
            return s
        }
    }
}

private func freePort() throws -> UInt16 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw Failure("socket: \(String(cString: strerror(errno)))") }
    defer { close(fd) }
    var addr = sockaddr_in()
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    addr.sin_len = UInt8(size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
    try withUnsafeMutablePointer(to: &addr) { ptr in
        try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            guard bind(fd, sa, size) == 0, getsockname(fd, sa, &size) == 0 else {
                throw Failure("binding loopback port: \(String(cString: strerror(errno)))")
            }
        }
    }
    return UInt16(bigEndian: addr.sin_port)
}

private let chat = "/v1/chat/completions", anthropic = "/v1/messages", responses = "/v1/responses"

private struct Client {
    let base: URL
    let session: URLSession

    func request(_ path: String, _ payload: Object? = nil, headers: [String: String] = [:], timeout: TimeInterval = 20) throws -> URLRequest {
        var req = URLRequest(url: base.appendingPathComponent(String(path.dropFirst())), timeoutInterval: timeout)
        req.allHTTPHeaderFields = headers
        if let payload {
            req.httpMethod = "POST"
            req.httpBody = try encode(payload)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func fetch(_ req: URLRequest, status: Int, type: String) async throws -> Data {
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw Failure("expected HTTP response") }
        let path = req.url?.path ?? "?"
        guard http.statusCode == status else {
            throw Failure("\(path): expected HTTP \(status), got \(http.statusCode): \(String(decoding: data, as: UTF8.self))")
        }
        guard http.mimeType == type else { throw Failure("\(path): expected \(type), got \(http.mimeType ?? "no content type")") }
        return data
    }

    func json(_ req: URLRequest, status: Int = 200) async throws -> JSON {
        try await JSONDecoder().decode(JSON.self, from: fetch(req, status: status, type: "application/json"))
    }

    func json(_ path: String, _ payload: Object? = nil, status: Int = 200, headers: [String: String] = [:]) async throws -> JSON {
        try await json(request(path, payload, headers: headers), status: status)
    }

    func events(_ path: String, _ payload: Object) async throws -> [JSON] {
        let req = try request(path, payload.merging(["stream": true]) { _, new in new })
        let data = try await fetch(req, status: 200, type: "text/event-stream")
        guard let text = String(data: data, encoding: .utf8) else { throw Failure("\(path): invalid UTF-8 stream") }
        let decoder = JSONDecoder()
        return try text.split(whereSeparator: \.isNewline).compactMap { line in
            guard line.hasPrefix("data: "), line != "data: [DONE]" else { return nil }
            return try decoder.decode(JSON.self, from: Data(line.dropFirst(6).utf8))
        }
    }

    func until(_ path: String, _ key: String, is value: JSON, timeout: TimeInterval, worker: Process) async throws {
        let clock = ProcessInfo.processInfo
        let deadline = clock.systemUptime + timeout
        while clock.systemUptime < deadline {
            guard worker.isRunning else { throw Failure("worker exited with status \(worker.terminationStatus) waiting for \(path)") }
            let req = try request(path, timeout: max(0.001, min(20, deadline - clock.systemUptime)))
            do {
                if try await json(req)[key] == value { return }
            } catch let error as URLError where error.code == .cannotConnectToHost {
                // The worker may still be binding its socket.
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw Failure("timed out waiting for \(path) \(key) == \(value)")
    }
}

private func checkHistory(_ client: Client) async throws {
    let specs: [(id: String, name: String, args: Object)] = [
        ("id1", "lookup", ["path": "report.md", "opts": [1, true, NSNull()] as [Any]]), ("id2", "list", [:])
    ]
    let outputs = [("id2", "second"), ("id1", "first")]
    let first = { (preface: Bool) in ["role": "user", "content": preface ? "preface" : "bare"] }
    let last = ["role": "user", "content": "continue"]
    let calls: [Object] = try specs.map { ["id": $0.id, "type": "function", "function": [
        "name": $0.name, "arguments": String(decoding: try encode($0.args), as: UTF8.self)]] }
    let results: [Object] = outputs.map { ["role": "tool", "tool_call_id": $0.0, "content": $0.1] }
    for content: Object in [[:], ["content": NSNull()], ["content": "intro"]] {
        var assistant = content
        assistant["role"] = "assistant"
        assistant["tool_calls"] = calls
        let history: [Object] = [first(content["content"] is String), assistant] + results + [last]
        try await equal(client.json(chat, ["messages": history, "max_tokens": 1])["timings"]["prompt_n"], .number(3))
    }

    let uses: [Object] = specs.map { ["type": "tool_use", "id": $0.id, "name": $0.name, "input": $0.args] }
    let blocks: [Object] = outputs.map { ["type": "tool_result", "tool_use_id": $0.0, "content": [["type": "text", "text": $0.1]]] }
    let functions: [Object] = try specs.map { ["type": "function_call", "call_id": $0.id, "name": $0.name,
                                             "arguments": String(decoding: try encode($0.args), as: UTF8.self)] }
    let returned: [Object] = outputs.map { ["type": "function_call_output", "call_id": $0.0, "output": $0.1] }
    for withText in [false, true] {
        let intro: [Object] = withText ? [["type": "text", "text": "intro"]] : []
        let history: [Object] = [first(withText), ["role": "assistant", "content": intro + uses],
                                 ["role": "user", "content": blocks + [["type": "text", "text": "continue"]]]]
        let data: Object = ["messages": history, "stream": true, "max_tokens": 1]
        try await equal(client.json(anthropic + "/count_tokens", data)["input_tokens"], .number(3))
        try await equal(client.events(anthropic, data).first?["message"]["usage"]["input_tokens"], .number(3))
        let prefix: [Object] = withText ? [first(withText), ["role": "assistant", "content": intro]] : [first(withText)]
        let input: Object = ["input": prefix + functions + returned + [last], "max_output_tokens": 1]
        try await equal(client.json(responses + "/input_tokens", input)["input_tokens"], .number(3))
        try await equal(client.json(responses, input)["usage"]["input_tokens"], .number(3))
    }
    let bad: Object = ["id": "id1", "type": "function", "function": ["name": "lookup", "arguments": "not JSON"]]
    let invalid: Object = ["messages": [["role": "assistant", "tool_calls": [bad]] as Object], "stream": true]
    let message = try await client.json(chat, invalid, status: 400)["error"]["message"].text
    guard message.contains("arguments") else { throw Failure("missing arguments error: \(message)") }
}

private func messages(_ count: Int) -> [Object] {
    let words = ["a", "b", "c"]
    return [["role": "user", "content": (0..<count).map { words[$0 % words.count] }.joined(separator: " ")]]
}

private func checkEndpoints(_ client: Client, worker: Process, token: String) async throws {
    try await client.until("/health", "status", is: .string("ok"), timeout: 60, worker: worker)
    try await equal(client.json("/props")["prefix_cache_slots"], .number(1))
    let history = messages(60)
    let prompt: Object = ["messages": history, "max_tokens": 100]
    let countRequest = try client.request(anthropic + "/count_tokens", prompt)
    let count = try await client.json(countRequest)["input_tokens"]
    try equal(count, .number(60))
    let cold = try await client.json(chat, prompt)
    let warm = try await client.json(chat, prompt)
    var noCache = prompt
    noCache["cache_prompt"] = false
    let uncached = try await client.json(chat, noCache)
    try equal(warm["choices"], cold["choices"])
    try equal(uncached["choices"], cold["choices"])
    try equal(cold["timings"]["cache_n"], .number(0))
    try equal(uncached["timings"]["cache_n"], .number(0))
    try equal(warm["timings"]["cache_n"], .number(60 - 20))
    try equal(warm["timings"]["predicted_n"], .number(64 - 60))
    try equal(warm["choices"][0]["finish_reason"], .string("length"))

    let content = try cold["choices"][0]["message"]["content"].text
    let streamed = try await client.events(chat, prompt)
    let chunks = try streamed.map { try $0["choices"][0]["delta"].fields["content"]?.text ?? "" }
    try equal(chunks.joined(), content)
    try equal(streamed.last?["choices"][0]["finish_reason"], .string("length"))
    let blocks = try await client.events(anthropic, prompt)
    try equal(blocks.first?["message"]["usage"]["input_tokens"], count)
    try equal(blocks.dropLast().last?["delta"]["stop_reason"], .string("max_tokens"))
    try await equal(client.json(anthropic, prompt)["stop_reason"], .string("max_tokens"))
    let input: Object = ["input": history, "max_output_tokens": 100]
    let reply = try await client.json(responses, input)
    let terminal = try await client.events(responses, input).last
    try equal(terminal?["type"], .string("response.incomplete"))
    try equal(terminal?["response"]["output_text"], .string(content))
    try equal(reply["output_text"], .string(content))
    try equal(reply["incomplete_details"], .object(["reason": .string("max_output_tokens")]))
    try await equal(client.json("/v1/completions", ["prompt": "a", "max_tokens": 1])["choices"][0]["finish_reason"], .string("length"))
    for length in [64, 65] {
        let invalid: Object = ["messages": messages(length), "stream": true]
        let message = try await client.json(chat, invalid, status: 400)["error"]["message"].text
        guard message.contains(String(length)) else { throw Failure("missing length \(length) in error: \(message)") }
    }
    try await checkHistory(client)

    let shutdown = "/roster/shutdown-if-sleeping", headers = ["x-roster-idle-token": token]
    _ = try await client.json(shutdown, [:], status: 409, headers: headers)
    try await client.until("/props", "is_sleeping", is: .bool(true), timeout: 10, worker: worker)
    try await withThrowingTaskGroup(of: JSON.self) { group in
        for _ in 0..<4 { group.addTask { try await client.json(countRequest)["input_tokens"] } }
        for try await result in group { try equal(result, count) }
    }
    try await equal(client.json("/props")["is_sleeping"], .bool(false))
    try await equal(client.json(chat, prompt)["timings"]["cache_n"], .number(0))
    try await client.until("/props", "is_sleeping", is: .bool(true), timeout: 10, worker: worker)
    try await equal(client.json(shutdown, [:], headers: headers)["status"], .string("shutting_down"))
}

private func exercise(binary: URL, folder: URL) async throws {
    let port = try freePort(), token = "fixture-only"
    var components = URLComponents()
    components.scheme = "http"
    components.host = "127.0.0.1"
    components.port = Int(port)
    guard let base = components.url else { throw Failure("invalid loopback URL") }
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.connectionProxyDictionary = [:]
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = 20
    let client = Client(base: base, session: URLSession(configuration: config))
    defer { client.session.invalidateAndCancel() }
    let worker = Process(), exited = DispatchGroup()
    worker.executableURL = binary
    worker.arguments = ["--model", folder.path, "--port", String(port), "--ctx-size", "64", "--temp", "0",
                        "--sleep-idle-seconds", "1", "--repeat-penalty", "1.1"]
    var env = ProcessInfo.processInfo.environment
    env["ROSTER_IDLE_SWITCH_TOKEN"] = token
    worker.environment = env
    exited.enter()
    worker.terminationHandler = { _ in exited.leave() }
    func didExit(within seconds: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: exited.wait(timeout: .now() + .seconds(seconds)) == .success)
            }
        }
    }
    do { try worker.run() } catch {
        exited.leave()
        throw error
    }
    do {
        try await checkEndpoints(client, worker: worker, token: token)
        guard await didExit(within: 3) else { throw Failure("worker did not shut down in 3 seconds") }
        try equal(worker.terminationStatus, 0)
    } catch {
        if worker.isRunning {
            worker.terminate()
            if !(await didExit(within: 10)) && worker.isRunning {
                kill(worker.processIdentifier, SIGKILL)
                guard await didExit(within: 3) else { throw Failure("\(error); worker did not exit after SIGKILL") }
            }
        }
        throw error
    }
}

@main
private struct MLXWorkerTest {
    static func main() async {
        do {
            guard CommandLine.arguments.count == 2 else { throw Failure("usage: test_mlx_worker <mlx-worker>") }
            let binary = URL(fileURLWithPath: CommandLine.arguments[1])
            let fm = FileManager.default
            let folder = fm.temporaryDirectory.appendingPathComponent("test-mlx-worker-" + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do {
                try tinyLlama(at: folder)
                try await exercise(binary: binary, folder: folder)
            } catch {
                do { try fm.removeItem(at: folder) } catch let cleanup { throw Failure("\(error); removing fixture: \(cleanup)") }
                throw error
            }
            try fm.removeItem(at: folder)
            print("test_mlx_worker: OK")
        } catch {
            FileHandle.standardError.write(Data("test_mlx_worker: \(error)\n".utf8))
            exit(1)
        }
    }
}
