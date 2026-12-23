import Foundation

// Standalone: compile alongside SplashCapacity.swift, SplashChat.swift and SplashLifecycle.swift.
// Stand-ins for the engine and its package, so the worker's own admission runs without a model.
struct SplashPackage {
    var hasVision: Bool { root.lastPathComponent == "vision.gguf.splash" }
    static let visionCompanion = (destination: "vision/mmproj.gguf", bytes: 0)
    let root: URL
    init(validating model: URL) throws { root = model.appendingPathExtension("splash") }
}

final class SplashEngine: @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var engines = [SplashEngine](), loading = 0, mostLoading = 0, mostAlive = 0
    nonisolated(unsafe) static var loadMicroseconds: UInt32 = 100_000
    static var all: [SplashEngine] { lock.withLock { engines } }
    /// The most loads in flight at once and the most engines alive at once, so far.
    static var peaks: (loading: Int, alive: Int) { lock.withLock { (mostLoading, mostAlive) } }
    private var running = true
    let lanes: Int
    init(package: SplashPackage, contextSize: Int, lanes: Int, hasVision: Bool) throws {
        self.lanes = lanes
        Self.lock.withLock { Self.loading += 1; Self.mostLoading = max(Self.mostLoading, Self.loading) }
        usleep(Self.loadMicroseconds) // a load long enough for every racing request to arrive during it
        Self.lock.withLock {
            Self.loading -= 1; Self.engines.append(self)
            Self.mostAlive = max(Self.mostAlive, Self.engines.filter { $0.running }.count)
        }
    }
    var isRunning: Bool { Self.lock.withLock { running } }
    func stop() { Self.lock.withLock { running = false } }
}

@main struct SplashLanesTests {
    static func expect(_ ok: Bool, _ message: @autoclosure () -> String = "Check failed", line: UInt = #line) {
        precondition(ok, message(), line: line)
    }
    static func rejects(_ args: [String], line: UInt = #line) {
        do { _ = try SplashConfig(args); preconditionFailure("Accepted \(args.suffix(4))", line: line) } catch {}
    }

    /// Requests that enter a lane and stay until released, one `release` each.
    final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var inside = 0, most = 0, failures = [String]()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
        var peak: Int { lock.withLock { most } }
        var errors: [String] { lock.withLock { failures } }
        func send(_ count: Int, to lanes: SplashLanes) {
            for _ in 0..<count {
                Thread.detachNewThread { [self] in
                    do {
                        try lanes.perform { _ in
                            lock.withLock { inside += 1; most = max(most, inside) }
                            entered.signal(); release.wait()
                            lock.withLock { inside -= 1 }
                        }
                    } catch { lock.withLock { failures.append(error.localizedDescription) } }
                    finished.signal()
                }
            }
        }
        func enter(_ count: Int) { for _ in 0..<count { precondition(entered.wait(timeout: .now() + 10) == .success, "A request did not get a lane") } }
        func finish(_ count: Int) {
            for _ in 0..<count { release.signal() }
            for _ in 0..<count { precondition(finished.wait(timeout: .now() + 10) == .success, "A request did not end") }
        }
        var noneEnters: Bool { entered.wait(timeout: .now() + 0.3) == .timedOut }
    }

    static func main() throws {
        let base = ["--model", "/models/a.gguf", "--package", "/models/a.gguf.splash", "--alias", "a", "--host", "127.0.0.1",
                    "--port", "18399", "--ctx-size", "4096", "--sleep-idle-seconds", "1"]
        let preset = ["--temp", "0.7", "--top-p", "0.9", "--min-p", "0.05", "--repeat-penalty", "1.1"]
        let vision = base.map { $0.replacingOccurrences(of: "a.gguf", with: "vision.gguf") }
        expect(try !SplashConfig(vision).hasVision)
        expect(try SplashConfig(vision + ["--mmproj", "/models/vision.gguf.splash/vision/mmproj.gguf"]).hasVision)
        rejects(vision + ["--mmproj", "/models/unrelated.gguf"])
        rejects(base + ["--mmproj", "/models/a.gguf.splash/vision/mmproj.gguf"])
        expect(try SplashConfig(base).lanes == 1 && SplashConfig(base + ["--parallel", "2"]).lanes == 2)
        expect(try SplashConfig(preset + ["--parallel", "8"] + base).sampling?.temperature == 0.7)
        for bad in ["0", "5", "7", "9", "32", "two", "-1", "2.0"] { rejects(base + ["--parallel", bad]) }
        rejects(base + ["--parallel", "2", "--parallel", "2"]); rejects(base + ["--parallel"]); rejects(base + Array(preset.prefix(6)))
        rejects(Array(base.dropFirst(2))); rejects(base + ["--slots", "2"])

        // Three requests reach a stopped engine at once: one starts it, two run, the third waits its turn.
        let lanes = SplashLanes(try SplashConfig(base + ["--parallel", "2"])), requests = Requests()
        expect(!lanes.status.healthy)
        requests.send(3, to: lanes); requests.enter(2)
        expect(requests.noneEnters && requests.peak == 2)
        expect(SplashEngine.all.count == 1 && SplashEngine.all[0].lanes == 2, "Each request started an engine of its own")
        requests.finish(1); requests.enter(1)
        expect(requests.peak == 2 && lanes.status.healthy && !lanes.status.sleeping)

        // An engine in use never sleeps, however long its request runs; an idle one does, once.
        usleep(1_200_000); lanes.checkIdle()
        expect(SplashEngine.all[0].isRunning && !lanes.shutdownIfSleeping())
        requests.finish(2)
        lanes.checkIdle(); expect(SplashEngine.all[0].isRunning, "Slept without waiting out the idle time")
        usleep(1_200_000); lanes.checkIdle()
        expect(!SplashEngine.all[0].isRunning && lanes.status.sleeping && lanes.status.healthy)

        // Waking takes one engine for both requests, and so does replacing one that died under a request.
        requests.send(2, to: lanes); requests.enter(2)
        expect(SplashEngine.all.count == 2 && !lanes.status.sleeping)
        SplashEngine.all[1].stop()
        requests.finish(1)
        requests.send(2, to: lanes); requests.enter(1)
        expect(requests.noneEnters, "A lane was double-booked while a request was still on the dead engine")
        requests.finish(1); requests.enter(1)
        expect(SplashEngine.all.count == 3 && SplashEngine.all[2].isRunning && requests.peak == 2)

        // Stopping ends the engine and refuses whoever still waits for a lane.
        requests.send(1, to: lanes)
        expect(requests.noneEnters)
        lanes.stop()
        expect(!SplashEngine.all[2].isRunning && !lanes.status.healthy)
        requests.finish(2)
        expect(requests.finished.wait(timeout: .now() + 10) == .success && requests.errors == ["Worker is stopping"], "\(requests.errors)")

        // An engine dies under two requests. The one that had started it ends while a third request is
        // loading the replacement: that load stays the only one, and a fourth request waits for its engine.
        let again = SplashLanes(try SplashConfig(base + ["--parallel", "2"])), starter = Requests(), beside = Requests(), later = Requests()
        let born = SplashEngine.all.count
        starter.send(1, to: again); starter.enter(1)
        beside.send(1, to: again); beside.enter(1)
        expect(SplashEngine.all.count == born + 1)
        SplashEngine.all[born].stop()
        SplashEngine.loadMicroseconds = 600_000
        beside.finish(1)
        later.send(1, to: again); usleep(150_000) // the replacement is loading
        starter.finish(1)
        later.send(1, to: again)
        later.enter(2)
        expect(SplashEngine.all.count == born + 2, "A request started a second replacement engine")
        expect(SplashEngine.peaks == (1, 1), "Loads in flight and engines alive at once: \(SplashEngine.peaks)")
        later.finish(2); again.stop()
        expect(!SplashEngine.all[born + 1].isRunning && later.errors.isEmpty)
        // The 33rd caller must wait, but the ninth must reach the native scheduler.
        let rotation = SplashLanes(try SplashConfig(base + ["--parallel", "8"])), burst = Requests()
        burst.send(33, to: rotation); burst.enter(32)
        expect(burst.noneEnters && burst.peak == 32 && SplashEngine.all.last?.lanes == 8)
        burst.finish(1); burst.enter(1); burst.finish(32); rotation.stop()
        expect(burst.errors.isEmpty && burst.peak == 32)
        print("Splash lanes: admission, queue, wake, idle sleep, engine replacement and stop passed")
    }
}
