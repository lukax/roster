import Darwin
import Foundation
import Security

/// The sandboxed engine process and the link to it. Lifecycle methods may run concurrently with
/// generation; stopping ends the link first, which fails every transfer in flight.
final class SplashChild: @unchecked Sendable {
    private let lock = NSLock()
    let link: SplashLink
    private var pid: pid_t
    private let home: URL

    init(root: URL, context: Int, lanes: Int, hasVision: Bool) throws {
        let executable = try Self.sealedEngine()
        let budget: String
        let outside = UInt64(SplashContextPreference.outsideEngineMiB(vision: hasVision))
        let minimum = UInt64(SplashContextPreference.reservationMiB(for: context, lanes: lanes, vision: hasVision))
        if let reservation = ProcessInfo.processInfo.environment["ROSTER_RESERVATION_MIB"] {
            // The reservation covers this process too; the engine's cap is what remains.
            guard let mib = UInt64(reservation), mib > outside, mib <= UInt64.max >> 20,
                  (!hasVision && lanes != SplashContextPreference.rotationLanes) || mib >= minimum else {
                throw SplashEngineError.invalid("Invalid Roster memory reservation.")
            }
            budget = String((mib - outside) << 20)
        } else if lanes == SplashContextPreference.rotationLanes {
            throw SplashEngineError.invalid("Splash rotation requires an admitted memory reservation.")
        } else { budget = hasVision ? String((minimum - outside) << 20) : "auto" }
        let fm = FileManager.default
        home = fm.temporaryDirectory.appendingPathComponent("roster-splash-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let ends: (link: SplashLink, engineInput: Int32, engineOutput: Int32)
        do { ends = try SplashLink.open() } catch { try? fm.removeItem(at: home); throw error }
        var child: pid_t = -1
        let error = splash_spawn(executable.path, root.path, home.path, String(context), budget, String(lanes), hasVision,
                                 ends.engineInput, ends.engineOutput, &child)
        close(ends.engineInput); close(ends.engineOutput)
        guard error == 0 else {
            try? fm.removeItem(at: home)
            throw SplashEngineError.transport("Could not start the sandboxed Splash engine (\(error)).")
        }
        link = ends.link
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

    deinit { stop() }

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
        link.shutdown()
        if runningLocked() {
            // EOF is native's normal shutdown. Escalate if it cannot service it.
            for signal: Int32 in [0, SIGTERM] {
                if signal != 0 { _ = kill(pid, signal) }
                let end = SplashLink.now + 0.75
                while runningLocked(), SplashLink.now < end { usleep(10_000) }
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
}
