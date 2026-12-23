import SwiftUI

struct ComputerUseSettings: View {
    let available: Bool
    let session: ComputerUse?
    let setEnabled: (Bool) -> Void
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSwitchRow("Computer Use", icon: "macwindow",
                              isOn: Binding(get: { session != nil }, set: setEnabled))
                .disabled(!available)
                .accessibilityLabel("Computer Use for this session")
                .help(available ? "Guide or act in one app for this session. Each action requires approval." : "Start the model to use Computer Use.")
            if let session {
                Divider().padding(.leading, 28)
                ComputerAccess(session: session, open: open).padding(.vertical, 10)
            }
        }
    }
}

struct ComputerUseView: View {
    @ObservedObject var session: ComputerUse

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                IconTile(symbol: "macwindow", color: .accentColor, size: 30, corner: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.enabled ? "Enabled for this session" : "Enable Computer Use").font(.headline)
                    Text(verbatim: "Local only · \(session.chat.modelName)").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Toggle("Enable Computer Use", isOn: Binding(get: { session.enabled }, set: session.setEnabled))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
            }.padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Color.clear.frame(height: 0).id("top")
                    if let step = session.step, let window = session.window {
                        review(step, window: window)
                    } else {
                        if !session.enabled {
                            Text("Choose one app and inspect its main window. Guide explains what to do. Act asks before each button press or text entry.")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let message = session.message { detail(message) }
                        if let failure = session.failure {
                            Label { Text(verbatim: failure).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle") }
                                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                        if let guidance = session.guidance {
                            ChatMarkdownView(blocks: guidance).padding(12).rowSurface()
                        }
                        if session.enabled && session.ready { taskControls }
                        ComputerAccess(session: session, open: nil).padding(12).rowSurface()
                        if !session.enabled {
                            detail("Off by default. Roster won’t inspect anything until you choose an app and click Inspect. Turning this off clears the preview, not your macOS permissions.")
                        }
                    }
                }.panelColumn().padding(.horizontal, 14).padding(.bottom, 14)
            }
            .onChange(of: session.status) { _, status in
                if status == nil { reader.scrollTo("top", anchor: .top) }
            }
            .onChange(of: session.step?.id) { _, _ in reader.scrollTo("top", anchor: .top) }
            }
            if let status = session.status {
                Divider()
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading) {
                        Text(verbatim: status).font(.callout)
                        if let timing = session.timing { Text(verbatim: timing).font(.caption).monospacedDigit() }
                    }
                    Spacer()
                    Button("Stop", action: session.reset).keyboardShortcut(.cancelAction)
                }.padding(12)
            }
        }
    }
}

private struct ComputerAccess: View {
    @ObservedObject var session: ComputerUse
    let open: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if open != nil, let failure = session.failure {
                Text(verbatim: failure).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                if open != nil {
                    Text("Session permissions").font(.callout.weight(.medium))
                } else if session.ready {
                    Button { session.showingAccess.toggle() } label: {
                        Label(session.screenshots ? "Access · With screenshots" : "Access · Labels only", systemImage: session.showingAccess ? "chevron.down" : "chevron.right")
                            .font(.callout.weight(.medium))
                    }.buttonStyle(.plain)
                } else {
                    Label("Permissions", systemImage: "lock.shield").font(.headline)
                }
                Spacer(minLength: 4)
                Button("Check again", action: session.checkAccess).controlSize(.small).disabled(session.status != nil)
            }
            if open != nil || !session.ready || session.showingAccess {
                Divider()
                permission(.accessibility, allowed: session.accessibility, requested: session.enabled)
                Divider()
                Toggle("Include window screenshots", isOn: Binding(get: { session.screenshots }, set: session.setScreenshots))
                    .toggleStyle(SettingsToggleStyle()).font(.callout)
                    .disabled(!session.enabled || (!session.chat.supportsScreenshots && !session.screenshots))
                if !session.chat.supportsScreenshots && !session.screenshots {
                    detail("This worker accepts labels only. Choose a vision model for screenshots.")
                } else if open == nil || session.screenshots {
                    permission(.screen, allowed: session.screen, requested: session.screenshots)
                } else {
                    detail("Optional · Requires a vision model and Screen Recording.")
                }
                if session.screenshots {
                    switch session.vision {
                    case .unknown: detail("Select Check again to verify model vision.")
                    case .checking: detail("Checking whether the running model can see images…")
                    case .supported: Label("Model supports images", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.green)
                    case .unsupported, .failed:
                        detail("Vision not confirmed. Turn off screenshots to use labels, or choose a vision model in the library and try again.")
                    }
                }
                if session.enabled && (!session.accessibility || (session.screenshots && !session.screen)) {
                    detail("Manage Roster in System Settings → Privacy & Security. macOS may ask you to authenticate or restart Roster. Reopen this panel and check again.")
                }
                if let open, session.ready {
                    Divider()
                    FlowLayout(spacing: 8) {
                        Button("Open Computer Use", action: open).buttonStyle(.borderedProminent).controlSize(.small)
                        detail("Back or closing the panel ends the session.")
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if session.returningFromSettings { session.checkAccess() }
        }
    }

    private func permission(_ item: ComputerPermission, allowed: Bool, requested: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(item.rawValue).font(.callout.weight(.medium))
                Spacer(minLength: 4)
                let color: Color = allowed ? .green : requested ? .orange : .secondary
                HStack(spacing: 5) {
                    StatusDot(color: color, size: 6)
                    Text(allowed ? "Allowed" : requested ? "Needs access" : "Not granted")
                }.font(.caption).foregroundStyle(color)
            }
            if item == .accessibility {
                detail("Required for control labels and approved actions. macOS grants broad access. Choose only the intended app if offered.")
            } else {
                detail("Optional · One image per inspection, including covered or sensitive content. Requires a vision model.")
            }
            if requested {
                if !allowed {
                    detail(item == .accessibility ? "Enable Roster under Accessibility or Device Control and Data Access." : "Enable Roster under Screen & System Audio Recording. No audio is captured.")
                }
                HStack {
                    if !allowed { Button("Request access") { session.resolve(item, settings: false) } }
                    Button(allowed ? "Manage access…" : "Privacy settings…") { session.resolve(item, settings: true) }
                }.controlSize(.small).disabled(session.status != nil)
            }
        }
    }

}

private extension ComputerUseView {
    private var taskControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Menu {
                    ForEach(session.apps, id: \.processIdentifier) { app in
                        Button(app.localizedName ?? "App \(app.processIdentifier)") { session.select(app) }
                    }
                    Divider()
                    Button("Refresh apps", action: session.checkAccess)
                } label: { Text(verbatim: session.app?.localizedName ?? "Choose an app").lineLimit(1) }
                Button(session.window == nil ? "Inspect" : "Refresh window", action: session.inspect)
                    .disabled(session.app == nil)
            }
            if let window = session.window {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: window.title.isEmpty ? "Main window" : window.title).font(.callout.weight(.medium)).textSelection(.enabled)
                    if let jpeg = window.jpeg, let image = NSImage(data: jpeg) {
                        Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 170)
                            .accessibilityLabel("Window screenshot to send")
                    }
                    DisclosureGroup("\(window.controls.count) labels to send", isExpanded: $session.showingLabels) {
                        ForEach(window.controls.indices, id: \.self) { i in
                            Text(verbatim: "\(i + 1). \(window.controls[i].description)").font(.caption).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.font(.caption)
                }.padding(10).rowSurface()
                Picker("Mode", selection: Binding(get: { session.mode }, set: session.choose)) {
                    ForEach(ComputerUse.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented)
                TextField(session.mode == .guide ? "What do you want help with?" : "What should change?", text: $session.request, axis: .vertical)
                    .lineLimit(2...5).textFieldStyle(.roundedBorder)
                HStack {
                    Button("Discard preview", action: session.reset)
                    Spacer()
                    Button(session.mode == .guide ? "Get guidance" : "Propose step", action: session.ask)
                        .disabled(!session.canAsk).buttonStyle(.borderedProminent)
                }.controlSize(.small)
                detail(session.mode == .guide ? "Sends this preview to the local model for advice only." : "Sends this preview to the local model. Review one press or fill an empty field before anything changes.")
            } else {
                detail("Inspect the app’s main window to preview what the local model will see. Nothing enters chat history.")
            }
        }.disabled(session.status != nil)
    }

    private func review(_ step: ComputerStep, window: ComputerWindow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Review one action", systemImage: "hand.raised").font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: session.app?.localizedName ?? "Selected app").font(.headline)
                Text(verbatim: window.title.isEmpty ? "Main window" : window.title)
                Divider()
                Text(step.text == nil ? "Press control" : "Fill empty field").font(.caption).foregroundStyle(.secondary)
                Text(verbatim: step.control.description).font(.body.weight(.medium))
                if let text = step.text {
                    Text(verbatim: text).font(.body.monospaced()).textSelection(.enabled).padding(8).frame(maxWidth: .infinity, alignment: .leading).codeWellSurface()
                }
            }.fixedSize(horizontal: false, vertical: true).padding(12).rowSurface()
            if let guidance = session.guidance {
                Text("Model’s suggestion").font(.caption).foregroundStyle(.secondary)
                ChatMarkdownView(blocks: guidance)
            }
            detail("Check the destination and consequences. A press can send, delete or publish immediately.")
            HStack {
                Button("Decline") { session.decide(step.id, approve: false) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(step.text == nil ? "Press once" : "Fill once") { session.decide(step.id, approve: true) }.buttonStyle(.borderedProminent)
            }
        }
    }

}

private func detail(_ text: String) -> some View {
    Text(verbatim: text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
}
