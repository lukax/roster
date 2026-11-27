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
    let expanded: Bool, available: CGSize, toggleSize: () -> Void
    private var height: CGFloat { min(expanded ? 720 : 465, max(1, available.height - 148)) }
    private var width: CGFloat {
        let compact: CGFloat
        switch route { case .chat, .workspace, .catalog, .log: compact = 490; default: compact = 404 }
        return min(expanded ? 900 : compact, max(1, available.width - 40))
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if route == .dashboard { Label(route.title, systemImage: "cpu").font(.title3.weight(.semibold)) }
                else { Text(route.title).font(.headline).lineLimit(1).truncationMode(.middle) }
                Spacer()
                if route == .dashboard && notice == nil {
                    Button { dashboard.act(.settings) } label: { Image(systemName: "gearshape") }
                        .help("Settings").accessibilityLabel("Settings")
                }
                Button(action: toggleSize) {
                    Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .frame(width: 26, height: 24).contentShape(Rectangle())
                }.help(expanded ? "Restore compact size" : "Expand panel")
                    .accessibilityLabel(expanded ? "Restore compact size" : "Expand panel")
            }.buttonStyle(.borderless).padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            if let notice {
                VStack(alignment: .leading, spacing: 12) {
                    Text(notice.title).font(.headline); Text(notice.detail).textSelection(.enabled)
                    if let button = notice.button { Button(button, action: confirm).buttonStyle(.borderedProminent) }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                switch route {
                case .dashboard: dashboard
                case .settings: ScrollView { guide }.frame(height: height)
                case .workspace: if let workspace { WorkspaceChatView(chat: workspace).frame(height: height) }
                case .catalog: CatalogBrowser(model: catalog).frame(height: height)
                case .chat:
                    if let webChat { LocalWebChat(session: webChat).id(ObjectIdentifier(webChat)).frame(height: height).background(.regularMaterial) }
                case .log(_, let url): PanelLog(url: url).frame(height: height)
                case .memory, .login: PanelPreferences(kind: route == .memory ? .memory : .login, current: settings, changed: changed).id(route.title).frame(height: min(360, height))
                }
            }
            if notice != nil || route != .dashboard {
                Divider()
                Button(action: back) { Label("Back", systemImage: "chevron.backward").font(.headline).frame(maxWidth: .infinity, minHeight: 32) }
                    .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut("[", modifiers: .command)
                    .accessibilityHint("Return to the previous screen").padding(12)
            }
        }.frame(width: width)
    }
}

// WebKit holds its navigation delegate weakly. Keep the policy alive with the page,
// including while the page is detached from the popover.
@MainActor
final class WebChatSession: NSObject, WKNavigationDelegate {
    let modelID: String, port: Int
    let webView: WKWebView
    private var reducedTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency

    init(modelID: String, port: Int) {
        self.modelID = modelID; self.port = port
        webView = WKWebView()
        webView.underPageBackgroundColor = .clear
        // On macOS WebKit paints an opaque base independently of the under-page (overscroll) color.
        // If this optional WebKit property is absent, keep its opaque backing.
        if webView.responds(to: NSSelectorFromString("_setDrawsBackground:")) {
            webView.setValue(false, forKey: "drawsBackground")
        }
        super.init()
        installAppearance()
        webView.navigationDelegate = self
        webView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!))
    }

    func setReducedTransparency(_ reduced: Bool) {
        guard reduced != reducedTransparency else { return }
        reducedTransparency = reduced
        installAppearance()
    }

    private func installAppearance() {
        // WKWebView does not consistently expose the macOS Reduce Transparency preference to CSS.
        // Remove our stylesheet entirely for that preference so the original page theme wins.
        let script = """
        if (location.origin === "http://127.0.0.1:\(port)") {
            document.getElementById('local-models-canvas')?.remove();
            if (!\(reducedTransparency)) {
                const sheet = document.createElement('style');
                sheet.id = 'local-models-canvas';
                sheet.textContent = `html { background-color: transparent !important }
                    html body { background-color: rgba(250,250,252,.72) !important }
                    html.dark body { background-color: rgba(25,25,28,.74) !important }`;
                document.head.append(sheet);
            }
        }
        """
        let styles = webView.configuration.userContentController
        styles.removeAllUserScripts()
        styles.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        if webView.url != nil {
            webView.evaluateJavaScript(script, in: nil, in: .defaultClient, completionHandler: nil)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        decisionHandler(action.targetFrame != nil && url?.scheme == "http" && url?.host == "127.0.0.1" && url?.port == port ? .allow : .cancel)
    }
}

private struct LocalWebChat: NSViewRepresentable {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let session: WebChatSession
    func makeNSView(context: Context) -> WKWebView { session.webView }
    func updateNSView(_ nsView: WKWebView, context: Context) { session.setReducedTransparency(reduceTransparency) }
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
