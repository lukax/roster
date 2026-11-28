import Foundation
import CryptoKit

// Run with a fresh CFFIXED_USER_HOME that is NOT under /var: /var is a symlink and
// the app's O_NOFOLLOW_ANY paths reject it (ELOOP). E.g. CFFIXED_USER_HOME="$HOME/queue-test".
// Uses a 1.2 MB pinned public GGUF, never the user's models.
@main struct QueueCheck {
    struct Failure: LocalizedError { let message: String; var errorDescription: String? { message } }
    @MainActor static func waitFor(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(35)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Failure(message: "Timed out waiting for " + description) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    @MainActor static func main() async throws {
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"], FileManager.default.homeDirectoryForCurrentUser.path == home, !FileManager.default.fileExists(atPath: home + "/Models") else { throw Failure(message: "Requires a fresh isolated home") }
        let repo = "ggml-org/models-moved", path = "tinyllamas/stories260K.gguf"
        let rev = HubRevision(repo: repo, sha: "499bc8821c6b12b4e53c5bffcb21ec206f212d81", files: [HubFile(path: path, bytes: 1185376)])
        let store = URL(fileURLWithPath: home).appendingPathComponent("queue.json")
        let first = Downloads(file: store)
        let id = first.start(.catalog(rev, [path])) { _ in }
        try await waitFor("partial bytes") {
            guard let job = first.items.first, job.state != .failed else { return true }
            return job.progress.map { $0.received > 0 && $0.received < $0.total } ?? false
        }
        guard let job = first.items.first, job.state == .running else {
            throw Failure(message: first.items.first?.error ?? "Download finished before the pause")
        }
        first.pause(id)
        try await waitFor("paused worker") { first.items.first?.state == .paused }
        let saved = first.items[0].progress!.received
        guard saved > 0, !FileManager.default.fileExists(atPath: home + "/Models/Hub/" + repo + "/" + rev.sha + "/" + path) else { throw Failure(message: "Partial exposed as finished") }
        let restored = Downloads(file: store)
        guard restored.items.count == 1, restored.items[0].id == id, restored.items[0].state == .paused else { throw Failure(message: "Queue did not restore paused") }
        restored.resume(id)
        try await waitFor("resumed transfer") { restored.items.isEmpty || restored.items.first?.state == .failed }
        guard restored.items.isEmpty else { throw Failure(message: restored.items[0].error ?? "Transfer failed") }
        let file = URL(fileURLWithPath: home).appendingPathComponent("Models/Hub/" + repo + "/" + rev.sha + "/" + path)
        let digest = SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
        guard digest == "270cba1bd5109f42d03350f60406024560464db173c0e387d91f0426d3bd256d", Downloads(file: store).items.isEmpty else { throw Failure(message: "Wrong final file or stale queue entry") }
        print("Paused after \(saved) bytes; restored, resumed and verified 1,185,376 bytes by SHA-256.")
    }
}
