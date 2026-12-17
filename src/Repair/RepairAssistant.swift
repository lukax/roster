import AppKit
import AuthenticationServices
import SwiftUI

@MainActor final class RepairSession: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = RepairSession()
    var ready: Bool { !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    @Published var provider: RepairProvider = .openRouter
    @Published var issue = "Model won’t start"
    @Published var preview: String?
    @Published var key = ""
    @Published var code = ""
    @Published var advice = ""
    @Published var error = ""
    @Published var signIn: RepairSignIn?
    @Published private(set) var working = false
    private var task: Task<Void, Never>?
    private var codeDeadline: ContinuousClock.Instant?
    private var authentication: ASWebAuthenticationSession?
    private var anchor: NSWindow?
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor ?? ASPresentationAnchor()
    }
    var awaitingBrowserCode: Bool {
        guard signIn != nil, !working, let codeDeadline else { return false }
        return ContinuousClock.now < codeDeadline
    }

    func disconnect() {
        task?.cancel(); task = nil; working = false
        authentication?.cancel(); authentication = nil; anchor = nil
        key = ""; code = ""; signIn = nil; preview = nil; advice = ""; error = ""
        codeDeadline = nil
    }

    func openSignIn() {
        guard !working else { return }
        do {
            let challenge = try RepairSignIn()
            authentication?.cancel()
            anchor = NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible)
            let auth = ASWebAuthenticationSession(url: challenge.url, callbackURLScheme: nil) { _, _ in }
            auth.presentationContextProvider = self
            authentication = auth
            signIn = challenge; code = ""; error = ""
            codeDeadline = ContinuousClock.now.advanced(by: .seconds(600))
            if !auth.start() { disconnect(); error = "macOS could not open OpenRouter sign-in. Try again." }
        } catch { self.error = error.localizedDescription }
    }

    func connect() {
        guard let signIn, !code.isEmpty, !working else { return }
        guard awaitingBrowserCode else { self.signIn = nil; error = "Sign-in expired. Start a new sign-in."; return }
        let code = self.code.trimmingCharacters(in: .whitespacesAndNewlines)
        self.code = ""
        authentication?.cancel(); authentication = nil; anchor = nil
        run {
            let key = try await signIn.exchange(code: code)
            try Task.checkCancellation()
            self.key = key; self.signIn = nil
        }
    }

    func send() {
        guard let preview, ready, !working else { return }
        let provider = self.provider, key = self.key
        advice = ""
        run {
            let reply = try await RepairCloud.advise(provider: provider, key: key, preview: preview)
            try Task.checkCancellation()
            self.advice = reply
            self.preview = nil
            ModelActivity.shared.record("Received hosted troubleshooting advice.")
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        working = true; error = ""
        task = Task {
            do { try await operation() }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            guard !Task.isCancelled else { return }
            working = false; task = nil
        }
    }
}

struct RepairAssistant: View {
    let models: [PanelModel], settings: SettingsStatus, busy: Bool
    let restart: (String) -> Void, review: (PanelNotice) -> Void
    @ObservedObject private var inventory = ToolInventory.shared
    @ObservedObject private var session = RepairSession.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    IconTile(symbol: "stethoscope", color: .accentColor, size: 32, corner: 8)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Preview before anything is sent").font(.callout.weight(.semibold))
                        Text("Optional and online. The provider gets only the diagnostic you approve. It cannot run commands, read files, or change your Mac.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Picker("Provider", selection: Binding(get: { session.provider }, set: { session.disconnect(); session.provider = $0 })) {
                    ForEach(RepairProvider.allCases) { provider in Text(provider.title).tag(provider) }
                }.disabled(session.working)
                connection
                Divider()
                if session.preview == nil {
                    Text("What is going wrong?").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    TextField("Describe the issue (no secrets or personal paths)", text: $session.issue)
                        .textFieldStyle(.roundedBorder).accessibilityLabel("Issue to include in the diagnostic")
                    if session.issue.utf8.count > 512 {
                        Text("Shorten the issue to 512 bytes before previewing.").font(.caption).foregroundStyle(.secondary)
                    }
                    if session.provider == .openRouter {
                        Text("OpenRouter routes this request to Anthropic and may charge your OpenRouter credits.").font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Preview diagnostic") { session.preview = diagnostic; session.advice = ""; session.error = "" }
                        .disabled(inventory.checking || session.working || session.issue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || session.issue.utf8.count > 512)
                } else if let preview = session.preview {
                    Text("Exactly what will be sent").font(.headline)
                    Text(verbatim: preview).font(.caption.monospaced()).textSelection(.enabled)
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading).codeWellSurface()
                    HStack {
                        Button("Edit diagnostic") { session.preview = nil; session.error = "" }.disabled(session.working)
                        Button("Send to \(session.provider.title)") { session.send() }
                            .buttonStyle(.borderedProminent).disabled(session.working || !session.ready)
                    }
                }
                if session.working { ProgressView().controlSize(.small) }
                if !session.error.isEmpty { Label(session.error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled) }
                if !session.advice.isEmpty {
                    Divider()
                    Text("Provider advice").font(.headline)
                    Text(verbatim: session.advice).textSelection(.enabled)
                    Text("Local actions · you choose").font(.headline)
                    Button("Check and repair dependencies…") {
                        review(PanelNotice(title: "Run the local checklist?", detail: "Verify the installed app and repair missing offline recovery files from the verified bundle. No model will be stopped or started.", button: "Run checklist", action: inventory.check))
                    }.disabled(inventory.checking)
                    FilteredModelRows(items: models.filter { PanelModel.registered($0.state) && !$0.needsSetup }, id: \.id, matches: { $0.matchesFilter($1) }) { model in
                        Button("Restart \(model.name)…") { restart(model.id) }.disabled(busy)
                    }
                }
                if session.ready { Button("Disconnect", action: session.disconnect) }
        }.padding(12).cardSurface()
    }

    @ViewBuilder private var connection: some View {
        if session.provider == .openRouter {
            if session.key.isEmpty {
                Button(session.signIn == nil ? "Sign in with OpenRouter" : "Reopen OpenRouter sign-in", action: session.openSignIn)
                    .disabled(session.working)
                if session.signIn != nil {
                    Text("Authorize in the sign-in window, copy the one-time code, then return here to connect.").font(.caption)
                    SecureField("One-time authorization code", text: $session.code)
                        .textFieldStyle(.roundedBorder)
                    Button("Connect", action: session.connect).disabled(session.code.isEmpty || session.working)
                }
            } else { Label("Connected to OpenRouter for this session", systemImage: "checkmark") }
        } else {
            SecureField("Developer API key", text: $session.key).textFieldStyle(.roundedBorder).disabled(session.working)
            Text("Developer API billing applies, not your chat subscription. The key stays in memory until you close the panel or disconnect.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var diagnostic: String {
        let ready = models.filter(\.running).count, failed = models.filter(\.failed).count
        let blocked = models.filter { $0.stopped && $0.decision == "blocked" }.count
        return """
        Diagnose this Roster macOS installation: \(session.issue).
        Dependency check: \(inventory.healthy ? "passed" : "failed"). Offline recovery kit: \(inventory.hasKit ? "ready" : "not verified").
        Unified memory: \(ProcessInfo.processInfo.physicalMemory >> 30) GiB. Wired GPU limit: \(settings.wiredLabel).
        Library: \(models.count) models; \(ready) serving, \(failed) failed, \(blocked) blocked by admission.
        Suggest a safe next step using the app’s dependency check, offline recovery, or a confirmed restart. Do not suggest shell commands or claim to have performed repairs.
        """
    }
}
