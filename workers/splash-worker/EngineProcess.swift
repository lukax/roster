import Darwin
import Foundation
import Security

enum SplashEngineError: LocalizedError {
    case invalid(String), transport(String), rejected, cancelled

    var errorDescription: String? {
        switch self {
        case let .invalid(message), let .transport(message): return message
        case .rejected: return "Splash could not admit this request."
        case .cancelled: return "Splash request cancelled."
        }
    }
    static var frame: Self { .transport("Invalid response from the bundled Splash engine.") }
}

/// Owns the only reader/writer of the full-duplex SPLH socket. Lifecycle methods
/// may run concurrently with generation. Never close/reuse the descriptor while
/// another thread can be in poll/read; shutdown wakes it, deinit closes it.
final class SplashChild: @unchecked Sendable {
    private let lock = NSLock()
    private let fd: Int32
    private var pid: pid_t
    private let home: URL

    init(root: URL, context: Int) throws {
        let executable = try Self.sealedEngine()
        let budget: String
        if let reservation = ProcessInfo.processInfo.environment["ROSTER_RESERVATION_MIB"] {
            guard let mib = UInt64(reservation), mib > 0, mib <= UInt64.max >> 20 else {
                throw SplashEngineError.invalid("Invalid Roster memory reservation.")
            }
            budget = String(mib << 20)
        } else { budget = "auto" }
        let fm = FileManager.default
        home = fm.temporaryDirectory.appendingPathComponent("roster-splash-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var socket: Int32 = -1, child: pid_t = -1
        let error = splash_spawn(executable.path, root.path, home.path, String(context), budget, &socket, &child)
        guard error == 0 else {
            try? fm.removeItem(at: home)
            throw SplashEngineError.transport("Could not start the sandboxed Splash engine (\(error)).")
        }
        fd = socket
        pid = child
    }

    private static func sealedEngine() throws -> URL {
        let invalid = SplashEngineError.invalid("Splash requires the sealed Roster app's bundled engine and Metal libraries.")
        guard let worker = Bundle.main.executableURL, worker.lastPathComponent == "splash-worker" else { throw invalid }
        let helpers = worker.deletingLastPathComponent(), contents = helpers.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent().resolvingSymlinksInPath()
        guard helpers.lastPathComponent == "Helpers", contents.lastPathComponent == "Contents", app.pathExtension == "app" else { throw invalid }
        let canonical = app.appendingPathComponent("Contents/Helpers")
        let engine = app.appendingPathComponent("Contents/Resources/splash-engine/splash")
        for file in [canonical.appendingPathComponent("splash-worker"), engine,
                     engine.deletingLastPathComponent().appendingPathComponent("splash.metallib"),
                     engine.deletingLastPathComponent().appendingPathComponent("host-step.metallib")] {
            guard file.resolvingSymlinksInPath().path == file.path,
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { throw invalid }
        }
        var code: SecStaticCode?, requirement: SecRequirement?
        guard SecRequirementCreateWithString("identifier \"local.roster.model-controls\"" as CFString, [], &requirement) == errSecSuccess,
              SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode), requirement) == errSecSuccess else { throw invalid }
        return engine
    }

    deinit { stop(); Darwin.close(fd) }

    // pid is never signalled after being reaped; a still-owned zombie reserves
    // its PID. No waitpid(-1), process-name matching or external kill command.
    private func runningLocked() -> Bool {
        guard pid > 0 else { return false }
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        if result == pid || (result < 0 && errno == ECHILD) { pid = -1; return false }
        return true
    }
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return runningLocked() }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        _ = shutdown(fd, SHUT_RDWR)
        if runningLocked() {
            // EOF is native's normal shutdown. Escalate if it cannot service it.
            for signal: Int32 in [0, SIGTERM] {
                if signal != 0 { _ = kill(pid, signal) }
                let end = Self.now + 0.75
                while runningLocked(), Self.now < end { usleep(10_000) }
                if pid < 0 { break }
            }
            if pid > 0 {
                _ = kill(pid, SIGKILL)
                while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
                pid = -1
            }
        }
        try? FileManager.default.removeItem(at: home)
    }

    static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) * 1e-9 }

    private func transfer(_ buffer: UnsafeMutableRawBufferPointer, writing: Bool, until: Double,
                          tick: () throws -> Void) throws {
        var transferred = 0
        while transferred < buffer.count {
            try tick()
            guard Self.now < until else { throw SplashEngineError.transport("Splash engine timed out.") }
            let next = buffer.baseAddress!.advanced(by: transferred), remaining = buffer.count - transferred
            let count = writing ? Darwin.write(fd, next, remaining) : Darwin.read(fd, next, remaining)
            if count > 0 { transferred += count; continue }
            if count < 0, errno == EINTR { continue }
            guard count < 0, errno == EAGAIN || errno == EWOULDBLOCK else {
                throw SplashEngineError.transport("Lost the bundled Splash engine connection.")
            }
            var event = pollfd(fd: fd, events: Int16(writing ? POLLOUT : POLLIN), revents: 0)
            if poll(&event, 1, 100) < 0, errno != EINTR { throw SplashEngineError.transport("Splash socket wait failed.") }
        }
    }

    func read(count: Int, until: Double, tick: () throws -> Void) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { try transfer($0, writing: false, until: until, tick: tick) }
        return data
    }
    func write(_ data: Data, until: Double, tick: () throws -> Void = {}) throws {
        try data.withUnsafeBytes { try transfer(UnsafeMutableRawBufferPointer(mutating: $0), writing: true, until: until, tick: tick) }
    }
}
