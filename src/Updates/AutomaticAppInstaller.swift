import Combine
import Foundation

/// Stage while running; install on an idle restart or an ordinary quit.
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
                status = "Roster \(version) is ready. Roster will restart when idle; models stay online."
            } catch let installed as AppUpdateInstall.AlreadyInstalled {
                guard !Task.isCancelled else { return }
                status = installed.localizedDescription
            } catch {
                guard !Task.isCancelled else { return }
                target = nil // Retry on the next successful check, not in a tight loop.
                status = "Couldn’t prepare Roster \(version): \(error.localizedDescription)"
            }
            pending = nil
        }
    }

    func shouldRestart(enabled: Bool, idle: @autoclosure () -> Bool) -> Bool {
        enabled && !quitting && staged != nil && idle()
    }

    /// True only after a verified replacement. A deliberate quit never requests a relaunch.
    func finish(enabled: Bool) async throws -> Bool {
        quitting = true
        pending?.cancel()
        await pending?.value
        guard let staged, let target else { quitting = false; return false }
        self.staged = nil
        guard enabled else { discard(staged); quitting = false; return false }
        do {
            try await install(staged, target)
            return true
        } catch {
            discard(staged)
            quitting = false
            if let installed = error as? AppUpdateInstall.AlreadyInstalled {
                status = installed.localizedDescription
                return false
            }
            self.target = nil
            status = "Couldn’t install Roster \(target): \(error.localizedDescription)"
            throw error
        }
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
        try AppUpdateInstall.apply(staged: staged, version: version, installed: Bundle.main.bundleURL)
    }
}
