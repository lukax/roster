import AppKit
import SwiftUI

@MainActor final class RepairSession: ObservableObject {
    static let shared = RepairSession()
    @Published var provider: RepairProvider = .openRouter
    @Published var expanded = false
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
    var awaitingBrowserCode: Bool {
        guard expanded, signIn != nil, !working, let codeDeadline else { return false }
        return ContinuousClock.now < codeDeadline
    }

    func disconnect() {
        task?.cancel(); task = nil; working = false
        key = ""; code = ""; signIn = nil; preview = nil; advice = ""; error = ""
        codeDeadline = nil
    }

    func copySignInURL() {
        do {
            let challenge = try RepairSignIn()
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(challenge.url.absoluteString, forType: .string) else {
                error = "Could not copy the sign-in link."; return
            }
            signIn = challenge; code = ""; error = ""
            codeDeadline = ContinuousClock.now.advanced(by: .seconds(600))
        } catch { self.error = error.localizedDescription }
    }

    func connect() {
        guard let signIn, !code.isEmpty, !working else { return }
        guard awaitingBrowserCode else { self.signIn = nil; error = "Sign-in expired. Copy a new link."; return }
        let code = self.code.trimmingCharacters(in: .whitespacesAndNewlines)
        self.code = ""
        run {
            let key = try await signIn.exchange(code: code)
            try Task.checkCancellation()
            self.key = key; self.signIn = nil
        }
    }

    func send() {
        guard let preview, !key.isEmpty, !working else { return }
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
        VStack(alignment: .leading, spacing: 8) {
            Button {
                session.expanded.toggle()
                if !session.expanded { session.disconnect() }
            } label: {
                HStack {
                    Label("Troubleshoot with a provider", systemImage: "stethoscope")
                    Spacer()
                    Image(systemName: session.expanded ? "chevron.up" : "chevron.down")
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if session.expanded {
                Text("Optional and online. The provider gets only the diagnostic you approve. It cannot run commands, read files, or change your Mac.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Provider", selection: Binding(get: { session.provider }, set: { session.disconnect(); session.provider = $0 })) {
                    ForEach(RepairProvider.allCases) { provider in Text(provider.title).tag(provider) }
                }.disabled(session.working)
                if session.preview == nil {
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
                    connection
                    HStack {
                        Button("Discard") { session.disconnect() }
                        Button("Send to \(session.provider.title)") { session.send() }
                            .buttonStyle(.borderedProminent).disabled(session.working || session.key.isEmpty)
                    }
                }
                if session.working { ProgressView().controlSize(.small) }
                if !session.error.isEmpty { Label(session.error, systemImage: "exclamationmark.triangle").textSelection(.enabled) }
                if !session.advice.isEmpty {
                    Divider()
                    Text("Provider advice").font(.headline)
                    Text(verbatim: session.advice).textSelection(.enabled)
                    Text("Local actions · you choose").font(.headline)
                    Button("Check and repair dependencies…") {
                        review(PanelNotice(title: "Run the local checklist?", detail: "Verify the installed app and repair missing offline recovery files from the verified bundle. No model will be stopped or started.", button: "Run checklist", action: inventory.check))
                    }.disabled(inventory.checking)
                    ForEach(models.filter { PanelModel.registered($0.state) && !$0.needsSetup }) { model in
                        Button("Restart \(model.name)…") { restart(model.id) }.disabled(busy)
                    }
                    Button("Disconnect and clear advice") { session.disconnect() }
                }
            }
        }.padding(10).rowSurface().onDisappear {
            if !session.awaitingBrowserCode { session.disconnect(); session.expanded = false }
        }
    }

    @ViewBuilder private var connection: some View {
        if session.provider == .openRouter {
            if session.key.isEmpty {
                Button(session.signIn == nil ? "Copy OpenRouter sign-in link" : "Copy a new sign-in link", action: session.copySignInURL)
                    .disabled(session.working)
                if session.signIn != nil {
                    Text("Paste the link in your browser, authorize OpenRouter, then paste its one-time code here.").font(.caption)
                    SecureField("One-time authorization code", text: $session.code)
                    Button("Connect", action: session.connect).disabled(session.code.isEmpty || session.working)
                }
            } else { Label("Connected to OpenRouter for this session", systemImage: "checkmark") }
        } else {
            SecureField("Developer API key", text: $session.key).disabled(session.working)
            Text("Developer API billing applies, not your chat subscription. The key stays in memory until you leave or disconnect.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var diagnostic: String {
        let ready = models.filter(\.running).count, failed = models.filter(\.failed).count
        let blocked = models.filter { $0.stopped && $0.decision == "blocked" }.count
        return """
        Diagnose this Local Models macOS installation: \(session.issue).
        Dependency check: \(inventory.healthy ? "passed" : "failed"). Offline recovery kit: \(inventory.hasKit ? "ready" : "not verified").
        Unified memory: \(ProcessInfo.processInfo.physicalMemory >> 30) GiB. Wired GPU limit: \(settings.wiredLabel).
        Library: \(models.count) models; \(ready) serving, \(failed) failed, \(blocked) blocked by admission.
        Suggest a safe next step using the app’s dependency check, offline recovery, or a confirmed restart. Do not suggest shell commands or claim to have performed repairs.
        """
    }
}
