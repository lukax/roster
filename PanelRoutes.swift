import SwiftUI

// App-owned destinations belong here, not in new windows or browser tabs.
enum PanelRoute: Equatable {
    case dashboard, settings, workspace, catalog, login, capabilities, tools, activity
    case chat(id: String, name: String, port: Int)
    case log(name: String, url: URL)
    var title: String {
        switch self {
        case .dashboard: return "Local Models"
        case .settings: return "Settings"
        case .workspace: return "Workspace"
        case .catalog: return "Add model"
        case .login: return "Open at login"
        case .capabilities: return "Model capabilities"
        case .tools: return "Dependencies"
        case .activity: return "Model activity"
        case .chat(_, let name, _): return name
        case .log(let name, _): return "Log · " + name
        }
    }
}
struct PanelNotice {
    let title: String, detail: String
    var button: String? = nil
    var action: (() -> Void)? = nil
}
struct ModelPanel: View {
    let route: PanelRoute, dashboard: Dashboard, guide: StarterGuide
    let catalog: CatalogModel, workspace: ChatSession?, localChat: ChatSession?
    let settings: () -> SettingsStatus, changed: () -> Void
    let notice: PanelNotice?, banner: String?, back: () -> Void, confirm: () -> Void
    let expanded: Bool, size: CGSize
    let capsDirectory: URL
    let capsRestart: (String) -> Void
    let toggleSize: () -> Void, resize: (CGSize) -> Void, resizeCommit: () -> Void
    let webLocation: (ChatSession) async throws -> URL, webFailure: (String) -> Void
    let openActivity: () -> Void
    let review: (PanelNotice) -> Void
    private var width: CGFloat { size.width }
    private var height: CGFloat { size.height }
    private var headerChat: ChatSession? {
        switch route {
        case .chat: return localChat
        case .workspace: return workspace
        default: return nil
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if notice != nil || route != .dashboard {
                    Button(action: back) { Label("Back", systemImage: "chevron.backward") }
                        .buttonStyle(.bordered).keyboardShortcut("[", modifiers: .command)
                }
                if route == .dashboard {
                    Label(route.title, systemImage: "square.grid.2x2.fill").font(.headline)
                        .foregroundStyle(.primary)
                }
                else if notice == nil, case .chat(let id, let name, _) = route {
                    Menu {
                        ForEach(dashboard.models) { model in
                            Button {
                                dashboard.act(.selectChat(model.id))
                            } label: {
                                if model.id == id { Label(model.name, systemImage: "checkmark") }
                                else { Text("\(model.name) · \(model.running ? "Ready" : model.caption)") }
                            }.disabled(dashboard.busy || (!model.running && !model.stopped))
                        }
                        if let i = dashboard.models.firstIndex(where: { $0.id == id && $0.running }) {
                            Divider()
                            Button { dashboard.act(.copy(i)) } label: { Label("Copy API base URL", systemImage: "doc.on.doc") }
                            Button { dashboard.act(.workspace(i)) } label: {
                                if let path = dashboard.models[i].sharedFolderPath {
                                    Label("Workspace: \(URL(fileURLWithPath: path).lastPathComponent) (read-only)", systemImage: "folder")
                                } else { Label("Share a folder in Workspace…", systemImage: "folder.badge.plus") }
                            }
                        }
                    } label: {
                        Text(verbatim: name).font(.headline).lineLimit(1).truncationMode(.middle)
                    }
                    .menuStyle(.borderlessButton).help("Switch model · \(name)")
                    .accessibilityLabel("Active model: \(name)")
                }
                else { Text(route.title).font(.headline).lineLimit(1).truncationMode(.middle) }
                Spacer()
                if notice == nil, let chat = headerChat {
                    ChatActionsMenu(chat: chat, directory: capsDirectory, manage: guide.capabilities) {
                        if case .chat(_, _, let port) = route { conversationActions(chat, port: port) }
                    }.id(ObjectIdentifier(chat))
                }
                Button(action: toggleSize) {
                    Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }.frame(width: 26, height: 24).contentShape(Rectangle())
                    .help(expanded ? "Restore compact size" : "Expand panel")
                    .accessibilityLabel(expanded ? "Restore compact size" : "Expand panel")
            }.buttonStyle(.borderless).padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            if let notice {
                VStack(alignment: .leading, spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(notice.title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                            Text(notice.detail).textSelection(.enabled)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                    }
                    Divider()
                    HStack {
                        Spacer()
                        Button(notice.button == nil ? "Done" : "Cancel", action: back).keyboardShortcut(.cancelAction)
                        if let button = notice.button { Button(button, action: confirm).buttonStyle(.borderedProminent) }
                    }.padding(12)
                }
            } else {
                switch route {
                case .dashboard: dashboard
                case .settings: ScrollView { guide }
                case .tools: Dependencies(models: dashboard.models, settings: settings(), busy: dashboard.busy, restart: guide.restart, review: review)
                case .activity: ActivityLogView()
                case .workspace: if let workspace { NativeChatView(chat: workspace) }
                case .catalog: CatalogBrowser(model: catalog, recommendations: RecommendedModels(setup: guide.setup, settings: guide.settings) { repo, file in
                    catalog.select(repo); catalog.filter = file
                })
                case .chat: if let localChat { NativeChatView(chat: localChat) }
                case .log(_, let url): PanelLog(url: url)
                case .login: PanelPreferences(kind: .login, current: settings, changed: changed)
                case .capabilities: PanelPreferences(kind: .caps, current: settings, changed: changed, capsDirectory: capsDirectory, library: { dashboard.models.map { ($0.id, $0.name, $0.running) } }, restartModel: capsRestart).id(route.title)
                }
            }
            if route != .activity && headerChat == nil {
                Divider()
                ActivityStatusView(open: openActivity)
            }
        }.frame(width: width, height: height, alignment: .top)
        // Transient status (a copied URL) floats over the content; it never
        // replaces the transcript or a confirmation panel.
        .overlay(alignment: .bottom) {
            if let banner {
                Text(verbatim: banner).font(.callout).lineLimit(1)
                    .padding(.horizontal, 16).padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .overlay { Capsule().strokeBorder(Color.accentColor.opacity(0.35)) }
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .accessibilityLabel(banner)
            }
        }
        .animation(.spring(duration: 0.25), value: banner)
        .overlay(alignment: .bottomTrailing) { ResizeGrip(size: size, onChange: resize, onEnded: resizeCommit) }
    }

    @ViewBuilder private func conversationActions(_ chat: ChatSession, port: Int) -> some View {
        Button("New chat…") {
            review(PanelNotice(title: "Start a new conversation?", detail: "This clears the open chat and its draft, stops any reply, and disconnects browser access. Saved history is kept.", button: "New chat", action: { chat.clear() }))
        }
        Menu("History") {
            Button("Resume saved conversation…") {
                review(PanelNotice(title: "Resume saved conversation?", detail: "If saved turns are available, they will replace this chat and its draft.", button: "Resume", action: {
                    Task { @MainActor in
                        if await chat.resumeHistory() == 0 { chat.appendNotice("No saved conversation for this model.") }
                    }
                }))
            }
            Button("Clear saved conversation…", role: .destructive) {
                review(PanelNotice(title: "Clear saved conversation?", detail: "This deletes saved turns for \(chat.modelName). The open chat is not cleared.", button: "Clear history", action: { chat.clearHistory() }))
            }
        }
        Divider()
        Button("Open model’s Web chat") {
            if let url = URL(string: "http://127.0.0.1:\(port)/"), NSWorkspace.shared.open(url) {
                ModelActivity.shared.record("Opened the local Web UI.", model: chat.modelName)
            } else {
                ModelActivity.shared.record("Could not open the local Web UI.", model: chat.modelName, error: true)
                webFailure("Your default browser could not open the model’s Web UI.")
            }
        }
        Button("Continue this conversation in the browser") {
            Task { @MainActor in
                do {
                    let url = try await webLocation(chat)
                    guard NSWorkspace.shared.open(url) else { throw URLError(.cannotOpenFile) }
                    ModelActivity.shared.record("Opened browser continuation.", model: chat.modelName)
                } catch {
                    ModelActivity.shared.record("Could not open browser continuation.", model: chat.modelName, error: true)
                    webFailure(error.localizedDescription)
                }
            }
        }
        Divider()
    }
}

// Tucked corner resize grip: drag to grow or shrink the panel. The size persists
// across navigation; only the Expand/Restore toggle or the grip changes it.
private struct ResizeGrip: View {
    private final class GripStart: ObservableObject { @Published var value: CGSize? }
    let size: CGSize
    let onChange: (CGSize) -> Void
    let onEnded: () -> Void
    @StateObject private var start = GripStart()

    var body: some View {
        Color.clear
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
            .help("Drag to resize the panel")
            .accessibilityLabel("Resize panel")
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { value in
                    if start.value == nil { start.value = size }
                    if let base = start.value {
                        onChange(CGSize(width: base.width + value.translation.width,
                                        height: base.height + value.translation.height))
                    }
                }
                .onEnded { _ in start.value = nil; onEnded() })
    }
}

private struct PanelLog: View {
    let url: URL
    private final class Tail: ObservableObject {
        @Published var text = "Loading…"
        @Published var copied = false
        @Published var filter = ""
    }
    @StateObject private var tail = Tail()
    private static let errorMarkers = ["error", "fail", "fatal", "panic", "abort", "exception", "assert", "unusable"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Filter log lines", text: $tail.filter)
                    .textFieldStyle(.roundedBorder).controlSize(.small)
                    .accessibilityLabel("Filter log lines")
                if !tail.filter.isEmpty {
                    Button { tail.filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).accessibilityLabel("Clear log filter")
                }
                Button(tail.copied ? "Copied" : "Copy") {
                    guard !tail.copied, !tail.text.isEmpty else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(displayLog(), forType: .string)
                    tail.copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        tail.copied = false
                    }
                }.controlSize(.small).disabled(displayLog().isEmpty || tail.text == "Loading…")
                    .accessibilityLabel("Copy the shown log to the clipboard")
            }.padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    let lines = tail.text.split(separator: "\n", omittingEmptySubsequences: false)
                    if tail.text.isEmpty {
                        Text("Waiting for the first log entry…").foregroundStyle(.secondary)
                    } else if tail.filter.isEmpty {
                        ForEach(lines.indices, id: \.self) { i in
                            Text(verbatim: String(lines[i])).font(.caption.monospaced())
                                .foregroundStyle(Self.isErrorLine(lines[i]) ? Color.orange : Color.primary)
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        let matches = lines.indices.filter { lines[$0].localizedCaseInsensitiveContains(tail.filter) }
                        if matches.isEmpty {
                            Text("No matching lines").font(.caption).foregroundStyle(.secondary).padding(.vertical, 8)
                        } else {
                            ForEach(matches, id: \.self) { i in
                                Text(verbatim: String(lines[i])).font(.caption.monospaced())
                                    .foregroundStyle(Self.isErrorLine(lines[i]) ? Color.orange : Color.primary)
                                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }.padding()
            }
            .task(id: url) {
                while !Task.isCancelled {
                    tail.text = await Task.detached { [url] in
                        do {
                            let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
                            let end = try file.seekToEnd(), length = min(end, 32_768)
                            try file.seek(toOffset: end - length)
                            return String(decoding: try file.read(upToCount: Int(length)) ?? Data(), as: UTF8.self)
                        } catch { return error.localizedDescription }
                    }.value
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                }
            }
            Divider()
            Label("Live log · last 32 KiB · updates every 3 seconds", systemImage: "waveform")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 8)
        }
    }

    private func displayLog() -> String {
        guard !tail.filter.isEmpty else { return tail.text }
        return tail.text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.localizedCaseInsensitiveContains(tail.filter) }
            .joined(separator: "\n")
    }

    private static func isErrorLine(_ line: Substring) -> Bool {
        let lower = line.lowercased()
        return errorMarkers.contains { lower.contains($0) }
    }
}
