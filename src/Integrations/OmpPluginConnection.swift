import Combine
import Foundation

@MainActor final class OmpPluginConnection: ObservableObject {
    static let shared = OmpPluginConnection()
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    var statusLabel: String {
        if busy { return "Checking…" }
        return UserDefaults.standard.bool(forKey: "didSetUpOmpRosterPlugin") ? "Linked" : "Not set up"
    }

    func setUp(manual: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            let result = await Task.detached(priority: .utility) { OmpPluginSetup.installIfNeeded(manual: manual) }.value
            switch result {
            case .skipped: message = ""
            case .notInstalledHere: message = manual ? "Open Roster from ~/Applications/Roster.app to set up the plugin." : ""
            case .missingCLI: message = "omp not found. Install omp, then try again here."
            case .existing: message = "The plugin is already installed. Its omp settings were left unchanged."
            case .linked: message = "Plugin linked. Open a new omp session and choose a Roster model in /model."
            case .failed: message = "Setup failed. Check that omp plugin list works in Terminal, then try again."
            }
            busy = false
            if result == .linked || result == .failed { ModelActivity.shared.record(message, error: result == .failed) }
        }
    }
}
