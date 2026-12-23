import Foundation

struct SplashConfig {
    let model: URL, package: URL, alias: String, port: UInt16, context: Int, idleSeconds: Int
    // The command width is separate from how many histories can remain resident.
    let lanes: Int
    let initialPackage: SplashPackage
    let hasVision: Bool
    var residents: Int { SplashContextPreference.residents(lanes: lanes) }
    // Roster's sampling preset, if any. Otherwise the model's GGUF defaults apply.
    let sampling: (temperature: Float, topP: Float, minP: Float, repetitionPenalty: Float)?
    let idleToken = ProcessInfo.processInfo.environment["ROSTER_IDLE_SWITCH_TOKEN"]
    static let usage = "splash-worker --model FIRST_GGUF --package PREPARED_DIR [--mmproj PREPARED_DIR/vision/mmproj.gguf] --alias ID --host 127.0.0.1 --port N --ctx-size N --sleep-idle-seconds N [--parallel 1-4|8] [--temp T --top-p P --min-p M --repeat-penalty R]"

    init(_ args: [String]) throws {
        let expected = Set(["--model", "--package", "--alias", "--host", "--port", "--ctx-size", "--sleep-idle-seconds"])
        let samplers = Set(["--temp", "--top-p", "--min-p", "--repeat-penalty"])
        var options = [String: String]()
        guard args.count % 2 == 0 else { throw SplashHTTPError(400, Self.usage) }
        for i in stride(from: 0, to: args.count, by: 2) {
            guard expected.contains(args[i]) || samplers.contains(args[i]) || args[i] == "--parallel" || args[i] == "--mmproj",
                  options.updateValue(args[i+1], forKey: args[i]) == nil else { throw SplashHTTPError(400, Self.usage) }
        }
        // The sampling preset comes whole or not at all.
        guard expected.isSubset(of: options.keys), samplers.isSubset(of: options.keys) || samplers.isDisjoint(with: options.keys) else {
            throw SplashHTTPError(400, Self.usage)
        }
        guard let lanes = Int(options["--parallel"] ?? "1"),
              (1...4).contains(lanes) || lanes == SplashContextPreference.rotationLanes else { throw SplashHTTPError(400, Self.usage) }
        self.lanes = lanes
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
        initialPackage = try SplashPackage(validating: model)
        guard initialPackage.root.standardizedFileURL.path == package.standardizedFileURL.path else {
            throw SplashHTTPError(400, "Prepared package path does not match the registered shard")
        }
        if let projector = options["--mmproj"] {
            guard initialPackage.hasVision, projector == initialPackage.root.appendingPathComponent(SplashPackage.visionCompanion.destination).path else {
                throw SplashHTTPError(400, "Splash only accepts the validated package's own vision projector")
            }
        }
        hasVision = options["--mmproj"] != nil
    }
}

// At most `residents` requests hold the engine at once, each from its wake and tokenization to its
// last token. Metadata reads do not reset idle time; sleeping is published only AFTER stop has
// reaped the resident Metal process.
final class SplashLanes: @unchecked Sendable {
    private let condition = NSCondition()
    private var engine: SplashEngine?, active = 0, opening = false, unloading = false, sleeping = false, stopping = false
    private var activity = ContinuousClock.now
    private let config: SplashConfig
    private var firstLoad = true
    init(_ config: SplashConfig) { self.config = config }

    var status: (healthy: Bool, sleeping: Bool) {
        condition.lock(); defer { condition.unlock() }
        return (!stopping && (sleeping || unloading || opening || engine?.isRunning == true), sleeping)
    }

    func perform<T>(_ work: (SplashEngine) throws -> T) throws -> T {
        condition.lock()
        // Like llama.cpp with every slot taken, wait for a lane instead of refusing: agents send
        // side requests (titles, compaction) while a turn is generating and must not fail on them.
        // One request starts a stopped engine; the others wait for that engine, not start their own.
        while (active >= config.residents || unloading || opening) && !stopping { condition.wait() }
        if stopping { condition.unlock(); throw SplashHTTPError(503, "Worker is stopping") }
        active += 1
        defer { condition.lock(); active -= 1; activity = .now; condition.broadcast(); condition.unlock() }
        let previous = engine
        if let previous, previous.isRunning { condition.unlock(); return try work(previous) }
        // This request is the one load in flight. `opening` is that load's alone: it ends when the
        // load publishes its engine or fails, never when some request that once loaded finishes.
        engine = nil; sleeping = false; opening = true
        condition.unlock()
        let loaded: SplashEngine
        do {
            // Requests still on an engine that died end with it; stopping it again is harmless.
            previous?.stop()
            // On wake validate again: the user may have changed a package while its weights were unloaded.
            let package = try firstLoad ? config.initialPackage : SplashPackage(validating: config.model)
            firstLoad = false
            guard package.root.standardizedFileURL.path == config.package.standardizedFileURL.path, package.hasVision == config.initialPackage.hasVision else {
                throw SplashHTTPError(400, "Splash package path or vision support changed; restart the worker")
            }
            loaded = try SplashEngine(package: package, contextSize: config.context, lanes: config.lanes, hasVision: config.hasVision)
        } catch {
            condition.lock(); opening = false; condition.broadcast(); condition.unlock()
            throw error
        }
        condition.lock()
        opening = false; condition.broadcast()
        if stopping {
            condition.unlock(); loaded.stop(); throw SplashHTTPError(503, "Worker is shutting down")
        }
        engine = loaded; condition.unlock()
        return try work(loaded)
    }

    func checkIdle() {
        condition.lock()
        let idle = config.idleSeconds
        guard idle > 0, active == 0, !stopping, !unloading, !sleeping, let resident = engine, resident.isRunning,
              ContinuousClock.now - activity >= .seconds(idle) else { condition.unlock(); return }
        unloading = true; engine = nil; condition.unlock()
        resident.stop()
        condition.lock(); sleeping = true; unloading = false; condition.broadcast(); condition.unlock()
    }

    func shutdownIfSleeping() -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard sleeping, active == 0, !unloading, !stopping, engine == nil else { return false }
        stopping = true; return true
    }

    func stop() {
        condition.lock(); stopping = true; condition.broadcast() // refuse whoever waits for a lane
        while opening || unloading { condition.wait() }
        let resident = engine; engine = nil; condition.unlock()
        resident?.stop()
    }
}
