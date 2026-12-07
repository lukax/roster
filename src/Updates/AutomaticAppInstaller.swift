import Combine
import Darwin
import Foundation

/// Download while Roster is running; replace only during an ordinary, idle quit.
@MainActor final class AutomaticAppInstaller: ObservableObject {
    static let shared = AutomaticAppInstaller(prepare: prepareBundle, install: installBundle,
        discard: { AppUpdateInstall.discard(staged: $0, installed: Bundle.main.bundleURL) })

    @Published private(set) var status: String?
    private(set) var pending: Task<Void, Never>?
    private var target: AppVersion?
    private var staged: URL?
    private var quitting = false
    private let prepare: (AppVersion) async throws -> URL
    private let install: (URL, AppVersion) async throws -> Void
    private let discard: (URL) -> Void

    init(prepare: @escaping (AppVersion) async throws -> URL,
         install: @escaping (URL, AppVersion) async throws -> Void, discard: @escaping (URL) -> Void) {
        self.prepare = prepare; self.install = install; self.discard = discard
    }

    func consider(_ version: AppVersion?) {
        guard !quitting, version != target || (version == nil && status != nil) else { return }
        target = version
        let previous = pending
        previous?.cancel()
        if let staged { discard(staged); self.staged = nil }
        status = version.map { "Preparing Roster \($0)…" }
        pending = Task {
            await previous?.value
            guard !Task.isCancelled, let version else { return }
            do {
                let bundle = try await prepare(version)
                guard !Task.isCancelled else { discard(bundle); return }
                staged = bundle
                status = "Roster \(version) is ready. Quit with all models stopped to install it."
            } catch {
                guard !Task.isCancelled else { return }
                target = nil // Retry on the next successful check, not in a tight loop.
                status = "Couldn’t prepare Roster \(version): \(error.localizedDescription)"
            }
            pending = nil
        }
    }

    func finish(enabled: Bool) async throws {
        quitting = true
        pending?.cancel()
        await pending?.value
        guard let staged, let target else { return }
        self.staged = nil
        guard enabled else { discard(staged); return }
        do { try await install(staged, target) }
        catch { discard(staged); throw error }
    }

    nonisolated private static func prepareBundle(_ version: AppVersion) async throws -> URL {
        let installed = Bundle.main.bundleURL
        try AppUpdateInstall.validateDestination(installed)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let dmg = folder.appendingPathComponent("Roster.dmg")
        try await AppUpdateDownload.fetch(version: version, to: dmg)
        try Task.checkCancellation()
        return try AppUpdateInstall.stage(dmg: dmg, version: version, installed: installed)
    }

    nonisolated private static func installBundle(_ staged: URL, _ version: AppVersion) async throws {
        // Hold the controller's BSD lock from the fresh launchd snapshot through the rename.
        // A stale dashboard or an unregistered worker still draining is not proof of idle.
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Models/LocalModels")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.appendingPathComponent("lifecycle.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK, 0o600)
        guard fd >= 0 else { throw InstallError.busy }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              control("update-idle").0 else { throw InstallError.busy }
        try AppUpdateInstall.apply(staged: staged, version: version, installed: Bundle.main.bundleURL)
    }

    private enum InstallError: LocalizedError {
        case busy
        var errorDescription: String? { "Could not verify that all managed models are stopped. Roster was not replaced." }
    }
}
