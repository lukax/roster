import SwiftUI

// App-owned destinations belong here, not in new windows or browser tabs.
enum PanelRoute: Equatable {
    case dashboard, settings, workspace, catalog, memory, login, capabilities
    case chat(id: String, name: String, port: Int)
    case log(name: String, url: URL)
    var title: String {
        switch self {
        case .dashboard: return "Local Models"
        case .settings: return "Settings"
        case .workspace: return "Workspace"
        case .catalog: return "Model catalog"
        case .memory: return "GPU memory budget"
        case .login: return "Open at login"
        case .capabilities: return "Model capabilities"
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
private final class HeaderClearArm: ObservableObject { @Published var armed = false }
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
    @StateObject private var clear = HeaderClearArm()
    private var width: CGFloat { size.width }
    private var height: CGFloat { size.height }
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
                            Button { dashboard.act(.workspace(i)) } label: {
                                if let path = dashboard.models[i].sharedFolderPath {
                                    Label("Workspace: \(URL(fileURLWithPath: path).lastPathComponent) (read-only)", systemImage: "folder")
                                } else { Label("Share a folder in Workspace…", systemImage: "folder.badge.plus") }
                            }
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("ACTIVE MODEL").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            Text(verbatim: name).lineLimit(1).truncationMode(.middle).font(.headline)
                        }
                    }
                    .menuStyle(.borderlessButton).help("Switch chat model")
                }
                else { Text(route.title).font(.headline).lineLimit(1).truncationMode(.middle) }
                Spacer()
                if route == .dashboard && notice == nil {
                    Button { dashboard.act(.settings) } label: { Image(systemName: "gearshape") }
                        .frame(width: 26, height: 24).contentShape(Rectangle())
                        .help("Settings (⌘,)").accessibilityLabel("Settings")
                        .keyboardShortcut(",", modifiers: .command)
                }
                Button(action: toggleSize) {
                    Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }.frame(width: 26, height: 24).contentShape(Rectangle())
                    .help(expanded ? "Restore compact size" : "Expand panel")
                    .accessibilityLabel(expanded ? "Restore compact size" : "Expand panel")
                if notice == nil, case .chat = route, let localChat {
                    Button {
                        if clear.armed {
                            clear.armed = false; localChat.clear()
                        } else {
                            clear.armed = true
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(2.5))
                                if clear.armed { withAnimation(.easeOut(duration: 0.2)) { clear.armed = false } }
                            }
                        }
                    } label: {
                        Image(systemName: clear.armed ? "trash" : "square.and.pencil")
                            .foregroundStyle(clear.armed ? Color.red : Color.primary)
                    }
                    .frame(width: 26, height: 24).contentShape(Rectangle())
                    .disabled(localChat.entries.isEmpty && localChat.draft.isEmpty && localChat.status == nil)
                    .keyboardShortcut("n", modifiers: .command)
                    .accessibilityLabel(clear.armed ? "Clear this conversation" : "New chat")
                    .help(clear.armed ? "Click again to clear this conversation" : "Clear the conversation and start again (⌘N)")
                    .animation(.easeOut(duration: 0.2), value: clear.armed)
                }
                if notice == nil, case .chat = route, let localChat {
                    Menu {
                        Button("Resume last conversation") {
                            Task { @MainActor in _ = await localChat.resumeHistory() }
                        }
                        Divider()
                        Button("Clear saved conversation", role: .destructive) { localChat.clearHistory() }
                    } label: { Image(systemName: "clock.arrow.circlepath") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden)
                        .frame(width: 26, height: 24).contentShape(Rectangle())
                        .accessibilityLabel("Conversation history: resume or clear")
                        .help("Resume or clear this model's saved conversation (resume replaces the current one)")
                }
                if notice == nil, case .chat(_, _, let port) = route, let localChat {
                    // Default opens the model's own llama.cpp chat — the full frontend
                    // the popover doesn't carry. Continuing this conversation in the
                    // browser stays available from the menu.
                    Menu {
                        Button {
                            Task { @MainActor in
                                do {
                                    let url = try await webLocation(localChat)
                                    if !NSWorkspace.shared.open(url) { webFailure("Your default browser could not open this conversation.") }
                                } catch { webFailure(error.localizedDescription) }
                            }
                        } label: { Label("Continue this conversation in the browser", systemImage: "arrow.up.right.square") }
                    } label: { Image(systemName: "arrow.up.right.square") } primaryAction: {
                        if let url = URL(string: "http://127.0.0.1:\(port)/") { NSWorkspace.shared.open(url) }
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .frame(width: 26, height: 24).contentShape(Rectangle())
                    .accessibilityLabel("Open browser chat")
                    .help("Open llama.cpp's own chat for this model")
                }
            }.buttonStyle(.borderless).padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            if let notice {
                VStack(alignment: .leading, spacing: 12) {
                    Text(notice.title).font(.headline); Text(notice.detail).textSelection(.enabled)
                    if let button = notice.button { Button(button, action: confirm).buttonStyle(.borderedProminent) }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                switch route {
                case .dashboard: dashboard.frame(height: height)
                case .settings: ScrollView { guide }.frame(height: height)
                case .workspace: if let workspace { NativeChatView(chat: workspace).frame(height: height) }
                case .catalog: CatalogBrowser(model: catalog).frame(height: height)
                case .chat: if let localChat { NativeChatView(chat: localChat).frame(height: height) }
                case .log(_, let url): PanelLog(url: url).frame(height: height)
                case .memory, .login: PanelPreferences(kind: route == .memory ? .memory : .login, current: settings, changed: changed).id(route.title).frame(height: min(360, height))
                case .capabilities: PanelPreferences(kind: .caps, current: settings, changed: changed, capsDirectory: capsDirectory, library: { dashboard.models.map { ($0.id, $0.name, $0.running) } }, restartModel: capsRestart).id(route.title).frame(height: min(420, height))
                }
            }
        }.frame(width: width)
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
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.tertiary)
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
                Text("Live tail · last 32 KB").font(.caption).foregroundStyle(.secondary)
                    .accessibilityLabel("Live log tail, last 32 kilobytes")
                TextField("Filter", text: $tail.filter)
                    .textFieldStyle(.roundedBorder).controlSize(.small)
                    .frame(maxWidth: 150)
                    .accessibilityLabel("Filter log lines")
                Spacer()
                Button(tail.copied ? "Copied" : "Copy") {
                    guard !tail.copied, !tail.text.isEmpty else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(displayLog(), forType: .string)
                    tail.copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        tail.copied = false
                    }
                }.controlSize(.small).disabled(tail.text.isEmpty || tail.text == "Loading…")
                    .accessibilityLabel("Copy the shown log to the clipboard")
            }.padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    let lines = tail.text.split(separator: "\n", omittingEmptySubsequences: false)
                    if tail.filter.isEmpty {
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
