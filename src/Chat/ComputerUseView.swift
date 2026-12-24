import SwiftUI

struct ComputerUseSettings: View {
    let session: ComputerUse?
    let revealTask: () -> Void

    var body: some View {
        if let session {
            ComputerUseView(session: session, revealTask: revealTask)
        } else {
            SettingsSwitchRow("Computer Use", icon: "macwindow", isOn: .constant(false))
                .disabled(true).help("Start the model to use Computer Use.")
            Divider().padding(.leading, 28)
            SettingsSwitchRow("Window screenshots", icon: "camera.viewfinder", isOn: .constant(false))
                .disabled(true).help("Turn on Computer Use first.")
        }
    }
}

private struct ComputerUseView: View {
    @ObservedObject var session: ComputerUse
    let revealTask: () -> Void

    var body: some View {
        SettingsSwitchRow("Computer Use", icon: "macwindow",
                          isOn: Binding(get: { session.enabled }, set: session.setEnabled),
                          detail: session.accessibility ? nil : "Accessibility required") {
            if session.enabled { permissionButton(.accessibility) }
        }
        .help(session.accessibility ? "Reads labels in the window you inspect. Each action requires your approval." :
              "Open Device Control and Data Access (Accessibility) to allow Roster. If already on, remove Roster and add this copy again.")
        Divider().padding(.leading, 28)
        SettingsSwitchRow("Window screenshots", icon: "camera.viewfinder",
                          isOn: Binding(get: { session.screenshots }, set: session.setScreenshots),
                          detail: screenshotStatus) {
            if session.screenshots { permissionButton(.screen) }
        }
        .disabled(!session.enabled || !session.chat.supportsScreenshots || session.vision == .unsupported || session.vision == .checking)
        .help(session.enabled && !session.screen && !session.screenshotsDisabled && session.chat.supportsScreenshots ?
              "Open Screen & System Audio Recording to allow Roster. Restart Roster if asked." :
              "Only Inspect or Refresh window takes a screenshot. Covered content may be visible. No audio is captured.")
        if session.vision == .failed {
            Button("Retry vision check", action: session.checkAccess)
                .controlSize(.small).padding(.leading, 28).padding(.bottom, 8)
        }
        if session.ready || session.status != nil || session.failure != nil {
            Divider().padding(.leading, 28)
            VStack(alignment: .leading, spacing: 10) {
                if let status = session.status {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading) {
                            Text(verbatim: status).font(.callout)
                            if let timing = session.timing { Text(verbatim: timing).font(.caption).monospacedDigit() }
                        }
                        Spacer(minLength: 4)
                        Button("Stop", action: session.reset).controlSize(.small).keyboardShortcut(.cancelAction)
                    }
                }
                if let failure = session.failure {
                    Label { Text(verbatim: failure).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle") }
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if let step = session.step, let window = session.window {
                    review(step, window: window)
                } else if session.ready {
                    if let message = session.message { detail(message) }
                    if let guidance = session.guidance {
                        ChatMarkdownView(blocks: guidance).padding(10).rowSurface()
                    }
                    taskControls
                }
            }.padding(.leading, 28).padding(.vertical, 8)
                .id("computer-task")
                .onChange(of: session.status) { _, status in
                    if status == nil && (session.guidance != nil || session.failure != nil || session.message != nil) {
                        revealTask()
                    }
                }
        }
    }

    private var screenshotStatus: String? {
        guard session.enabled else { return "Turn on Computer Use first." }
        guard session.chat.supportsScreenshots else { return "Requires a vision model." }
        switch session.vision {
        case .unknown: return !session.screenshotsDisabled && !session.screen ? "Screen Recording required" : nil
        case .checking: return "Checking model vision…"
        case .supported: return nil
        case .unsupported: return "Requires a vision model."
        case .failed: return "Couldn’t verify model vision."
        }
    }

    private func permissionButton(_ item: ComputerPermission) -> some View {
        ViewThatFits(in: .horizontal) {
            Button("Manage…") { session.resolve(item) }.fixedSize()
            Button { session.resolve(item) } label: { Image(systemName: "gearshape") }.fixedSize()
        }
        .controlSize(.small).disabled(session.status != nil)
        .accessibilityLabel("Manage \(item.rawValue)")
        .help("\(item.rawValue) allowed. Manage in System Settings.")
    }

    private var taskControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Menu {
                    ForEach(session.apps, id: \.processIdentifier) { app in
                        Button(app.localizedName ?? "App \(app.processIdentifier)") { session.select(app) }
                    }
                    Divider()
                    Button("Refresh apps", action: session.refreshApps)
                } label: { Text(verbatim: session.app?.localizedName ?? "Choose an app").lineLimit(1).truncationMode(.middle) }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button(session.window == nil ? "Inspect" : "Refresh window", action: session.inspect)
                    .fixedSize().disabled(session.app == nil)
            }.controlSize(.small)
            if let window = session.window {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: window.title.isEmpty ? "Main window" : window.title).font(.callout.weight(.medium)).textSelection(.enabled)
                    if let jpeg = window.jpeg, let image = NSImage(data: jpeg) {
                        Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 170)
                            .accessibilityLabel("Window screenshot to send")
                    }
                    DisclosureGroup(window.controls.count == 1 ? "1 label to send" : "\(window.controls.count) labels to send", isExpanded: $session.showingLabels) {
                        ForEach(window.controls.indices, id: \.self) { i in
                            Text(verbatim: "\(i + 1). \(window.controls[i].description)").font(.caption).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.font(.caption)
                }.padding(10).rowSurface()
                Picker("Mode", selection: Binding(get: { session.mode }, set: session.choose)) {
                    ForEach(ComputerUse.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented)
                PanelInput(symbol: "text.bubble", clearLabel: "Clear request", clear: session.request.isEmpty ? nil : { session.request = "" }) {
                    TextField(session.mode == .guide ? "What do you want help with?" : "What should change?", text: $session.request, axis: .vertical)
                        .lineLimit(1...5)
                }
                HStack(spacing: 6) {
                    Button("Discard", action: session.reset).help("Discard this window preview")
                    Spacer(minLength: 0)
                    Button(session.mode == .guide ? "Get guidance" : "Propose step", action: session.ask)
                        .disabled(!session.canAsk).buttonStyle(.borderedProminent)
                }.controlSize(.small)
                detail(session.mode == .guide ? "Sends this preview to the local model for advice only." : "Only labeled controls can be used. Review one press or fill an empty field before anything changes.")
            } else {
                detail("Inspect to preview the window before sending it to the local model. Nothing enters chat history.")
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
