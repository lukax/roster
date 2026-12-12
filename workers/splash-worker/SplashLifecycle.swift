import Foundation

struct SplashConfig {
    let model: URL, package: URL, alias: String, port: UInt16, context: Int, idleSeconds: Int
    // Roster's sampling preset, if any. Otherwise the model's GGUF defaults apply.
    let sampling: (temperature: Float, topP: Float, minP: Float, repetitionPenalty: Float)?
    let idleToken = ProcessInfo.processInfo.environment["ROSTER_IDLE_SWITCH_TOKEN"]
    static let usage = "splash-worker --model FIRST_GGUF --package PREPARED_DIR --alias ID --host 127.0.0.1 --port N --ctx-size N --sleep-idle-seconds N [--temp T --top-p P --min-p M --repeat-penalty R]"

    init(_ args: [String]) throws {
        let expected = Set(["--model", "--package", "--alias", "--host", "--port", "--ctx-size", "--sleep-idle-seconds"])
        let samplers = Set(["--temp", "--top-p", "--min-p", "--repeat-penalty"])
        var options = [String: String]()
        guard args.count == 2 * expected.count || args.count == 2 * (expected.count + samplers.count) else { throw SplashHTTPError(400, Self.usage) }
        for i in stride(from: 0, to: args.count, by: 2) {
            guard expected.contains(args[i]) || samplers.contains(args[i]),
                  options.updateValue(args[i+1], forKey: args[i]) == nil else { throw SplashHTTPError(400, Self.usage) }
        }
        guard expected.isSubset(of: options.keys) else { throw SplashHTTPError(400, Self.usage) }
        func value(_ key: String, _ range: ClosedRange<Float>) throws -> Float {
            guard let text = options[key], let v = Float(text), v.isFinite, range.contains(v) else { throw SplashHTTPError(400, Self.usage) }
            return v
        }
        if options["--temp"] == nil { sampling = nil } else {
            let temperature = try value("--temp", 0...2)
            guard temperature == 0 || temperature >= Float.leastNormalMagnitude else { throw SplashHTTPError(400, Self.usage) }
            // top-p 0 keeps only the most likely token, as llama.cpp does.
            sampling = (temperature, max(Float.leastNonzeroMagnitude, try value("--top-p", 0...1)),
                        try value("--min-p", 0...1), try value("--repeat-penalty", 0.5...2))
        }
        guard let path = options["--model"], path.hasPrefix("/"), let dir = options["--package"], dir.hasPrefix("/"),
              let alias = options["--alias"], !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              alias.rangeOfCharacter(from: .controlCharacters) == nil, options["--host"] == "127.0.0.1",
              let port = UInt16(options["--port"]!), port >= 1024,
              let ctx = Int(options["--ctx-size"]!), (2...1_048_576).contains(ctx),
              let idle = Int32(options["--sleep-idle-seconds"]!), idle == -1 || idle > 0 else { throw SplashHTTPError(400, Self.usage) }
        model = URL(fileURLWithPath: path); package = URL(fileURLWithPath: dir, isDirectory: true)
        self.alias = alias; self.port = port; context = ctx; idleSeconds = Int(idle)
    }
}

// Exactly one reservation for a request (including wake and tokenization). Metadata reads do not
// reset idle time; sleeping is published only AFTER stop has reaped the resident Metal process.
final class SplashSlot: @unchecked Sendable {
    private let condition = NSCondition()
    private var engine: SplashEngine?, busy = false, opening = false, unloading = false, sleeping = false, stopping = false
    private var activity = ContinuousClock.now
    private let config: SplashConfig
    init(_ config: SplashConfig) { self.config = config }

    var status: (healthy: Bool, sleeping: Bool) {
        condition.lock(); defer { condition.unlock() }
        return (!stopping && (sleeping || unloading || opening || engine?.isRunning == true), sleeping)
    }

    func perform<T>(_ work: (SplashEngine) throws -> T) throws -> T {
        condition.lock()
        // Like llama.cpp with every slot taken, wait for the slot instead of refusing: agents send
        // side requests (titles, compaction) while a turn is generating and must not fail on them.
        while (busy || unloading) && !stopping { condition.wait() }
        if stopping { condition.unlock(); throw SplashHTTPError(503, "Worker is stopping") }
        busy = true
        let previous = engine
        let ready = previous?.isRunning == true
        if !ready { engine = nil; sleeping = false; opening = true }
        condition.unlock()
        defer {
            condition.lock(); opening = false; busy = false; activity = .now; condition.broadcast(); condition.unlock()
        }
        if ready, let previous { return try work(previous) }
        previous?.stop()
        // On wake validate again: the user may have changed a package while its weights were unloaded.
        let package = try SplashPackage(validating: config.model)
        guard package.root.standardizedFileURL.path == config.package.standardizedFileURL.path else {
            throw SplashHTTPError(400, "Prepared package path does not match the registered shard")
        }
        let loaded = try SplashEngine(package: package, contextSize: config.context)
        condition.lock()
        if stopping {
            condition.unlock(); loaded.stop(); throw SplashHTTPError(503, "Worker is shutting down")
        }
        engine = loaded; opening = false; condition.broadcast(); condition.unlock()
        return try work(loaded)
    }

    func checkIdle() {
        condition.lock()
        let idle = config.idleSeconds
        guard idle > 0, !busy, !stopping, !unloading, !sleeping, let active = engine, active.isRunning,
              ContinuousClock.now - activity >= .seconds(idle) else { condition.unlock(); return }
        unloading = true; engine = nil; condition.unlock()
        active.stop()
        condition.lock(); sleeping = true; unloading = false; condition.broadcast(); condition.unlock()
    }

    func shutdownIfSleeping() -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard sleeping, !busy, !unloading, !stopping, engine == nil else { return false }
        stopping = true; return true
    }

    func stop() {
        condition.lock(); stopping = true
        while opening || unloading { condition.wait() }
        let active = engine; engine = nil; condition.unlock()
        active?.stop()
    }
}
