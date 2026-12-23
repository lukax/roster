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
                .accessibilityLabel("Computer Use")
                .help(available ? "On when Accessibility is allowed unless you turn it off for this model. Each action requires approval." : "Start the model to use Computer Use.")
            if let session {
                Divider().padding(.leading, 28)
                ComputerAccess(session: session, open: open).padding(.leading, 28)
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
                        ComputerAccess(session: session, open: nil).settingsGroup()
                        if !session.enabled {
                            detail("Roster won’t inspect anything until you choose an app and click Inspect. Turning this off is remembered for this model and doesn’t change macOS permissions.")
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
        VStack(alignment: .leading, spacing: 0) {
            if open == nil && session.ready {
                Button { session.showingAccess.toggle() } label: {
                    Label(session.screenshots ? "Access · With screenshots" : "Access · Labels only", systemImage: session.showingAccess ? "chevron.down" : "chevron.right")
                        .font(.callout.weight(.medium)).padding(.vertical, 8).settingsRowHover()
                }.buttonStyle(.plain)
                if session.showingAccess { separator }
            }
            if open != nil || !session.ready || session.showingAccess {
                permission(.accessibility, allowed: session.accessibility)
                separator
                SettingsSwitchRow("Window screenshots", icon: "camera.viewfinder",
                                  isOn: Binding(get: { session.screenshots }, set: session.setScreenshots),
                                  detail: screenshotStatus)
                    .disabled(!session.enabled || (!session.chat.supportsScreenshots && !session.screenshots))
                    .help("Include one image of the selected window per inspection. Requires Vision and Screen Recording. No audio is captured.")
                if session.screenshots {
                    if session.vision == .failed {
                        Button("Retry vision check", action: session.checkAccess)
                            .controlSize(.small).padding(.leading, 28).padding(.bottom, 8)
                    }
                    separator
                    permission(.screen, allowed: session.screen)
                }
                if open != nil, let failure = session.failure {
                    Text(verbatim: failure).font(.caption).foregroundStyle(.orange)
                        .padding(.leading, 28).padding(.bottom, 8)
                }
                if let open, session.ready {
                    separator
                    Button(action: open) {
                        HStack(spacing: 8) {
                            icon("macwindow.badge.plus")
                            Text("Open Computer Use")
                            Spacer(minLength: 6)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary).accessibilityHidden(true)
                        }.font(.callout).padding(.vertical, 8).settingsRowHover()
                    }.buttonStyle(.plain)
                        .help("Choose an app to inspect. Back or closing the panel ends the session.")
                }
            }
        }
    }

    private var separator: some View { Divider().padding(.leading, 28) }

    private func icon(_ name: String) -> some View {
        Image(systemName: name).frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
    }

    private var screenshotStatus: String? {
        guard session.screenshots else { return session.chat.supportsScreenshots ? nil : "Requires a vision model." }
        switch session.vision {
        case .unknown, .checking: return "Checking model vision…"
        case .supported: return nil
        case .unsupported: return "This model can’t use images. Turn off screenshots to use labels only."
        case .failed: return "Couldn’t verify model vision."
        }
    }

    private func permission(_ item: ComputerPermission, allowed: Bool) -> some View {
        let action = session.accessAction(for: item)
        let explanation = item == .accessibility
            ? "Reads window labels and performs actions you approve. macOS may grant access to other apps."
            : "Screenshots may include sensitive content, even in covered windows. No audio is captured."
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                icon(item == .accessibility ? "accessibility" : "record.circle")
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.rawValue).font(.callout)
                    HStack(spacing: 5) {
                        StatusDot(color: allowed ? .green : action == nil ? .secondary : .orange, size: 6)
                        Text(allowed ? "Allowed" : action == nil ? "Not granted" : "Needs access")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if let action {
                    Button(action.rawValue) { session.resolve(item) }
                        .controlSize(.small).disabled(session.status != nil)
                        .accessibilityHint("Opens macOS privacy controls for \(item.rawValue).")
                }
            }
            if action == .settings {
                detail(item == .accessibility ? "Enable Roster in Device Control and Data Access (Accessibility). Already on? Remove Roster and add this copy again." : "Enable Roster in Screen & System Audio Recording. Restart Roster if asked.")
                    .padding(.leading, 28)
            } else if !allowed {
                detail(explanation).padding(.leading, 28)
            }
        }.padding(.vertical, 8).settingsRowHover().help(explanation)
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
                    Button("Refresh apps", action: session.refreshApps)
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
