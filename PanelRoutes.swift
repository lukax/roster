import SwiftUI

// App-owned destinations belong here, not in new windows or browser tabs.
enum PanelRoute: Equatable {
    case dashboard, settings, workspace, catalog, memory, login
    case chat(id: String, name: String, port: Int)
    case log(name: String, url: URL)
    var title: String {
        switch self {
        case .dashboard: return "Local Models"
        case .settings: return "Settings"
        case .workspace: return "Workspace"
        case .catalog: return "Model catalog"
        case .memory: return "GPU memory"
        case .login: return "Open at login"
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
    let notice: PanelNotice?, back: () -> Void, confirm: () -> Void
    let expanded: Bool, available: CGSize, toggleSize: () -> Void
    let webLocation: (ChatSession) async throws -> URL, webFailure: (String) -> Void
    private var height: CGFloat { min(expanded ? 720 : 465, max(1, available.height - 148)) }
    private var width: CGFloat {
        let compact: CGFloat
        switch route { case .chat, .workspace, .catalog, .log: compact = 538; case .dashboard: compact = 448; default: compact = 404 }
        return min(expanded ? 900 : compact, max(1, available.width - 40))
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
                        .help("Settings").accessibilityLabel("Settings")
                }
                if notice == nil, case .chat(let id, _, let port) = route,
                   let i = dashboard.models.firstIndex(where: { $0.id == id && $0.port == port && $0.running }) {
                    Button { dashboard.act(.copy(i)) } label: { Label("Copy API", systemImage: "doc.on.doc") }
                        .help("Copy http://127.0.0.1:\(port)/v1")
                }
                Button(action: toggleSize) {
                    Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .frame(width: 26, height: 24).contentShape(Rectangle())
                }.help(expanded ? "Restore compact size" : "Expand panel")
                    .accessibilityLabel(expanded ? "Restore compact size" : "Expand panel")
                if notice == nil, case .chat(_, _, let port) = route, let localChat {
                    // Click continues this conversation; the menu also offers the server's own separate UI.
                    Menu {
                        if let url = URL(string: "http://127.0.0.1:\(port)/") {
                            Link(destination: url) { Label("Open llama.cpp chat (separate history)", systemImage: "safari") }
                        }
                    } label: { Label("Web chat", systemImage: "arrow.up.right.square") } primaryAction: {
                        Task { @MainActor in
                            do {
                                let url = try await webLocation(localChat)
                                if !NSWorkspace.shared.open(url) { webFailure("Your default browser could not open this conversation.") }
                            } catch { webFailure(error.localizedDescription) }
                        }
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    .help("Continue this same conversation in your browser; the arrow opens llama.cpp's own chat")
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
                }
            }
        }.frame(width: width)
    }
}

private struct PanelLog: View {
    let url: URL
    private final class Tail: ObservableObject { @Published var text = "Loading…" }
    @StateObject private var tail = Tail()
    var body: some View {
        ScrollView { Text(verbatim: tail.text).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }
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
