import SwiftUI
import WebKit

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
    let catalog: CatalogModel, workspace: WorkspaceChat?
    let webChat: WebChatSession?
    let settings: () -> SettingsStatus, changed: () -> Void
    let notice: PanelNotice?, back: () -> Void, confirm: () -> Void
    private var height: CGFloat { min(465, max(260, (NSScreen.main?.visibleFrame.height ?? 760) - 148)) }
    var body: some View {
        VStack(spacing: 0) {
            if let notice {
                VStack(alignment: .leading, spacing: 12) {
                    Text(notice.title).font(.headline); Text(notice.detail).textSelection(.enabled)
                    if let button = notice.button { Button(button, action: confirm).buttonStyle(.borderedProminent) }
                }.padding(16).frame(width: 404, alignment: .leading)
            } else {
                if route != .dashboard && route != .settings {
                    HStack { Text(route.title).font(.headline).lineLimit(1); Spacer() }.padding(12); Divider()
                }
                switch route {
                case .dashboard: dashboard
                case .settings: ScrollView { guide }.frame(width: 404, height: height)
                case .workspace: if let workspace { WorkspaceChatView(chat: workspace).frame(width: 490, height: height) }
                case .catalog: CatalogBrowser(model: catalog).frame(width: 490, height: height)
                case .chat:
                    if let webChat { LocalWebChat(session: webChat).id(ObjectIdentifier(webChat)).frame(width: 490, height: height) }
                case .log(_, let url): PanelLog(url: url).frame(width: 490, height: height)
                case .memory, .login: PanelPreferences(kind: route == .memory ? .memory : .login, current: settings, changed: changed).id(route.title).frame(width: 404, height: min(360, height))
                }
            }
            if notice != nil || route != .dashboard {
                Divider()
                Button(action: back) { Label("Back", systemImage: "chevron.backward").font(.headline).frame(maxWidth: .infinity, minHeight: 32) }
                    .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut("[", modifiers: .command)
                    .accessibilityHint("Return to the previous screen").padding(12)
            }
        }
    }
}

// WebKit holds its navigation delegate weakly. Keep the policy alive with the page,
// including while the page is detached from the popover.
@MainActor
final class WebChatSession: NSObject, WKNavigationDelegate {
    let modelID: String, port: Int
    let webView = WKWebView()

    init(modelID: String, port: Int) {
        self.modelID = modelID; self.port = port
        super.init()
        webView.navigationDelegate = self
        webView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!))
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        decisionHandler(action.targetFrame != nil && url?.scheme == "http" && url?.host == "127.0.0.1" && url?.port == port ? .allow : .cancel)
    }
}

private struct LocalWebChat: NSViewRepresentable {
    let session: WebChatSession
    func makeNSView(context: Context) -> WKWebView { session.webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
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
