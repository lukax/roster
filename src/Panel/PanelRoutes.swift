import SwiftUI
import ServiceManagement

// App-owned destinations belong here, not in new windows or browser tabs.
enum PanelRoute: Equatable {
    case dashboard, settings, workspace, catalog, repair, activity, history
    case modelSettings(String)
    case chat(id: String, name: String, port: Int)
    case log(name: String, url: URL)
    var title: String {
        switch self {
        case .dashboard: return "Roster"
        case .settings: return "App Settings"
        case .modelSettings: return "Model settings"
        case .workspace: return "Workspace"
        case .catalog: return "Add model"
        case .repair: return "Repair assistant"
        case .activity: return "Model activity"
        case .history: return "Chat history"
        case .chat(_, let name, _): return name
        case .log(let name, _): return "Log · " + name
        }
    }
}
struct PanelNotice {
    let title: String, detail: String
    var button: String? = nil
    var action: (() -> Void)? = nil
    var copyReport: (() -> Void)? = nil
    var logURL: URL? = nil
}
typealias PresentFilePanel = (NSSavePanel, @escaping () -> Void) -> Void

struct ModelPanel: View {
    private static let appIcon: NSImage? = Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap(NSImage.init(contentsOf:)) ?? NSApp.applicationIconImage
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let route: PanelRoute, dashboard: Dashboard, guide: StarterGuide
    @ObservedObject private var inventory = ToolInventory.shared
    @ObservedObject private var router = LocalModelRouter.shared
    let focusLocalServices: Bool
    let catalog: CatalogModel, workspace: ChatSession?, localChat: ChatSession?, historyChat: ChatSession?
    let settingsOrigin: ChatSession.Mode?
    let settings: () -> SettingsStatus, changed: () -> Void
    let notice: PanelNotice?, banner: String?, back: () -> Void, confirm: () -> Void
    let expanded: Bool, size: CGSize
    let capsDirectory: URL
    let capsRestart: (String) -> Void
    var applySettingsRestart: (String) -> Void = { _ in }
    let toggleSize: () -> Void, resize: (CGSize) -> Void, resizeCommit: () -> Void
    let presentFilePanel: PresentFilePanel
    let webLocation: (ChatSession) async throws -> URL, webFailure: (String) -> Void
    let shareFolder: (String, String) -> Void
    let openActivity: () -> Void
    let openHistory: () -> Void
    let lastControlFailure: PanelNotice?
    let review: (PanelNotice) -> Void
    var onBenchmark: (String, ModelBenchmarkResult) -> Void = { _, _ in }
    @ViewBuilder private var setupAttention: some View {
        if inventory.hasChecked {
            if let component = LocalComponent.allCases.first(where: {
                let state = inventory.result(for: $0).state
                return $0.required ? state != .ready : state == .failed
            }) {
                let check = inventory.result(for: component)
                attention("\(component.title) needs attention", action: "Review") {
                    let detail = component.required ? check.detail + "\n\n" + ToolInventory.restoreAdvice : check.detail
                    review(PanelNotice(title: component.title, detail: detail,
                                       button: "Check again", action: inventory.check, copyReport: {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(inventory.report, forType: .string)
                    }))
                }
            } else if settings().login == "Needs approval" {
                attention("Open at login needs macOS approval", action: "Review") {
                    SMAppService.openSystemSettingsLoginItems()
                }
            } else if let model = dashboard.models.first(where: { $0.failed || $0.unavailable }) {
                attention("\(model.name): \(model.caption)", action: "Model settings") {
                    dashboard.act(.modelSettings(model.id))
                }
            } else if dashboard.models.allSatisfy(\.needsSetup) {
                attention("Install or import a model to start chatting", action: "Add model") {
                    dashboard.act(.addModel)
                }
            } else if let model = dashboard.models.first(where: { $0.needsSetup && $0.id.hasPrefix("hub-") }) {
                attention("\(model.name): model files are unavailable", action: "Model settings") {
                    dashboard.act(.modelSettings(model.id))
                }
            }
        }
    }

    private func attention(_ message: String, action: String, perform: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                Text(verbatim: message).font(.callout)
                Spacer(minLength: 4)
                Button(action, action: perform).controlSize(.small)
            }.padding(.horizontal, 14).padding(.vertical, 7)
                .background(Color.orange.opacity(0.10))
            Divider()
        }
    }
    private var width: CGFloat { size.width }
    private var height: CGFloat { size.height }
    // At the 320pt minimum the full Back label leaves no room for the active
    // model's name. Collapse it before the header starts truncating.
    private var compactHeader: Bool { width < 350 }
    private var headerChat: ChatSession? {
        switch route {
        case .chat: return localChat
        case .workspace: return workspace
        default: return nil
        }
    }
    private var chatModel: PanelModel? {
        let id: String
        switch route {
        case .chat(let modelID, _, _): id = modelID
        case .workspace:
            guard let workspace else { return nil }
            id = workspace.modelID
        default: return nil
        }
        return dashboard.models.first { $0.id == id }
    }
    private var routeTransitionKey: String {
        switch route {
        case .dashboard: return "dashboard"
        case .settings: return "settings"
        case .workspace: return "workspace"
        case .catalog: return "catalog"
        case .repair: return "repair"
        case .activity: return "activity"
        case .history: return "history"
        case .modelSettings(let id): return "model-\(id)"
        case .chat(let id, _, _): return "chat-\(id)"
        case .log(let name, _): return "log-\(name)"
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                // The mark identifies the library root; elsewhere Back owns the leading edge.
                if route == .dashboard, notice == nil, let icon = Self.appIcon {
                    Image(nsImage: icon)
                        .resizable().interpolation(.high)
                        .frame(width: 22, height: 22)
                        .accessibilityLabel("Roster")
                }
                if notice != nil || route != .dashboard {
                    Button(action: back) {
                        if compactHeader {
                            Image(systemName: "chevron.backward").frame(width: 16, height: 16)
                        } else {
                            Label("Back", systemImage: "chevron.backward")
                        }
                    }
                    .buttonStyle(.bordered).keyboardShortcut("[", modifiers: .command)
                    .help("Back (⌘[)").accessibilityLabel("Back")
                }
                if route == .dashboard && notice == nil {
                    let serving = dashboard.models.filter(\.running).count
                    HStack(spacing: 5) {
                        if serving > 0 { StatusDot(color: .green, size: 6) }
                        Text("\(dashboard.models.count) in library · \(serving) serving")
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }.padding(.horizontal, 8).padding(.vertical, 2.5).pillSurface()
                    if router.autopilotMode != .localOnly && !compactHeader {
                        let mode = router.autopilotMode
                        let tint: Color = mode == .shield ? .teal : .orange
                        HStack(spacing: 4) {
                            StatusDot(color: tint, size: 5.5)
                            Text(mode.shortLabel).font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(tint)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .tintedPill(tint)
                        .help(mode.subtitle)
                    }
                }
                else if notice == nil, case .chat(_, let name, _) = route {
                    // Switching models is the library's job, one Back away.
                    Text(verbatim: chatModel?.name ?? name).font(.headline).lineLimit(1).truncationMode(.middle)
                        .help(name).accessibilityLabel("Active model: \(name)")
                }
                else { Text(notice == nil ? route.title : notice?.logURL != nil ? "Report" : "Confirm").font(.headline).lineLimit(1).truncationMode(.middle) }
                if notice == nil, let model = chatModel {
                    let status = HStack(spacing: 4) {
                        StatusDot(color: model.tint, size: 6)
                        if !compactHeader { Text(verbatim: model.chatReadiness).font(.caption.weight(.medium)).fixedSize() }
                    }
                    // With an open chat the status chip is its one action menu; otherwise it only reports.
                    if let chat = headerChat {
                        Menu { chatActions(chat) } label: {
                            HStack(spacing: 4) {
                                status
                                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                            }
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .overlay {
                                Capsule().strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.75)
                                    .allowsHitTesting(false)
                            }
                            .contentShape(Capsule())
                            .hoverSurface(cornerRadius: 12)
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .help("\(model.caption) · Chat and model actions")
                        .accessibilityLabel("Chat status: \(model.chatReadiness). Chat and model actions")
                    } else if !compactHeader {
                        status
                            .foregroundStyle(model.tint)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .tintedPill(model.tint)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Chat status: \(model.chatReadiness)")
                            .help(model.caption)
                    }
                }
                Spacer()
                if notice == nil, route != .settings {
                    Button { dashboard.act(.settings) } label: { Image(systemName: "gearshape") }
                        .keyboardShortcut(",", modifiers: .command)
                        .frame(width: 26, height: 24).contentShape(Rectangle())
                        .hoverSurface(cornerRadius: 6)
                        .help("App Settings (⌘,)").accessibilityLabel("App Settings")
                }
                Button(action: toggleSize) {
                    Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .contentTransition(.symbolEffect(.replace))
                }.frame(width: 26, height: 24).contentShape(Rectangle())
                    .hoverSurface(cornerRadius: 6)
                    .help(expanded ? "Restore compact size" : "Expand panel")
                    .accessibilityLabel(expanded ? "Restore compact size" : "Expand panel")
            }.buttonStyle(.borderless).padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            Group {
            if let notice {
                let destructive = notice.button.map {
                    ["Stop", "Move to Trash", "Remove access", "Delete snapshot", "Clear history", "Remove folder"].contains($0)
                } ?? false
                VStack(alignment: .leading, spacing: 0) {
                    if let url = notice.logURL {
                        Text(notice.title).font(.headline).accessibilityAddTraits(.isHeader)
                            .padding(.horizontal, 12).padding(.top, 8)
                        PanelLog(url: url).id(url)
                        Divider()
                        noticeActions(notice, destructive: destructive)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                let question = !destructive && notice.button != nil && notice.title.hasSuffix("?")
                                let warning = !destructive && !question
                                HStack(alignment: .top, spacing: 12) {
                                    IconTile(symbol: destructive || warning ? "exclamationmark.triangle.fill" : "questionmark.circle.fill",
                                             color: destructive ? .red : warning ? .orange : .accentColor,
                                             size: 36, corner: 9)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(notice.title)
                                            .font(.title3.weight(.semibold))
                                            .fixedSize(horizontal: false, vertical: true)
                                            .accessibilityAddTraits(.isHeader)
                                        Text(notice.detail)
                                            .font(.callout).lineSpacing(2).foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Divider()
                                noticeActions(notice, destructive: destructive)
                            }
                            .padding(16).frame(maxWidth: 480, alignment: .leading).cardSurface(tint: destructive ? .red : nil)
                            .padding(18)
                        }
                    }
                }
            } else {
                if route == .dashboard || route == .settings { setupAttention }
                switch route {
                case .dashboard: dashboard
                case .modelSettings(let id):
                    if let i = dashboard.models.firstIndex(where: { $0.id == id }) {
                        let model = dashboard.models[i]
                        ModelBackendSettings(model: model, controlRoot: capsDirectory.deletingLastPathComponent(),
                                             restartModel: applySettingsRestart, changed: changed) { preview, editor in
                            modelSettings(model, index: i, preview: preview, backendEditor: editor)
                        }.id(ModelProfileIdentity(model))
                    } else {
                        PanelEmptyState(symbol: "questionmark.folder", title: "This model is no longer in the library",
                                        detail: "It may have been removed or reset. Return to the library to pick another model.") {
                            Button("Back to library", action: back).buttonStyle(.borderedProminent)
                        }
                    }
                case .settings:
                    ScrollViewReader { scroll in
                        ScrollView { guide }
                            .task(id: focusLocalServices) {
                                if focusLocalServices { scroll.scrollTo("local-services", anchor: .top) }
                            }
                    }
                case .repair: ScrollView { RepairAssistant(models: dashboard.models, settings: settings(), busy: dashboard.busy, restart: guide.restart, review: review).panelColumn().padding(14) }
                case .activity:
                    if let lastControlFailure {
                        Button("Last failure report") { review(lastControlFailure) }
                            .frame(maxWidth: .infinity, alignment: .trailing).padding(8)
                    }
                    ActivityLogView(runningModels: dashboard.models.filter(\.running).map { (id: $0.id, name: $0.name, port: $0.port) })
                case .history:
                    if let historyChat {
                        ChatHistoryView(chat: historyChat, review: review, presentFilePanel: presentFilePanel, onRestored: back)
                    } else {
                        Text("Chat history is unavailable.").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                case .workspace: if let workspace { NativeChatView(chat: workspace, presentFilePanel: presentFilePanel, model: chatModel, contextChip: chatContextChip(chatModel)) }
                case .catalog:
                    let recommendations = RecommendedModels(setup: guide.setup, catalog: catalog, installed: dashboard.models,
                        settings: guide.settings, review: { dashboard.act(.modelSettings($0)) },
                        openChat: { dashboard.act(.selectChat($0)) }) { repo, file in
                        catalog.select(repo); catalog.filter = file
                    }
                    CatalogBrowser(model: catalog, budget: { recommendations.budgetGiB }, recommendations: recommendations)
                        .disabled(!ToolInventory.shared.healthy || ToolInventory.shared.checking)
                case .chat(let id, _, _):
                    if let localChat { NativeChatView(chat: localChat, presentFilePanel: presentFilePanel, model: chatModel, contextChip: chatContextChip(chatModel)) }
                    else {
                        let stopped = chatModel?.stopped == true
                        let loading = chatModel.map { (dashboard.busy && $0.state == "Unavailable") || $0.state == "checking" || $0.state.hasPrefix("queued/loading") } ?? false
                        PanelEmptyState(symbol: stopped ? "stop.circle" : loading ? "arrow.clockwise.circle" : "bolt.horizontal.circle",
                                        title: stopped ? "The model is stopped" : loading ? "Restarting model…" : "Chat is disconnected",
                                        detail: stopped
                                            ? "Start the model to continue this conversation. Your draft and saved history stay."
                                            : loading
                                                ? "Your conversation will reload automatically when the model is ready."
                                                : "The model endpoint is not answering. Reconnect to keep this conversation going.") {
                            if loading {
                                ProgressView().controlSize(.small)
                            } else if let model = chatModel, model.endpointVerified || model.stopped {
                                Button(model.endpointVerified ? "Reconnect chat" : "Start model") { dashboard.act(.selectChat(id)) }
                                    .buttonStyle(.borderedProminent).disabled(dashboard.busy)
                            }
                        }.frame(maxHeight: .infinity)
                    }
                case .log(_, let url): PanelLog(url: url)
                }
            }
            }
            .id(notice == nil ? routeTransitionKey : "notice")
            .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.opacity.combined(with: .offset(x: 5)))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: routeTransitionKey)
            if route != .activity && route != .history && headerChat == nil {
                Divider()
                ActivityStatusView(open: openActivity)
            }
        }.frame(width: width, height: height, alignment: .top)
        .background { PanelBackdrop() }
        .background {
            if notice == nil, let chat = headerChat {
                Group {
                    Button("") {
                        let generation = chat.conversationID
                        review(PanelNotice(title: "Start a new conversation?",
                                           detail: "This clears the open chat and its draft, stops any reply, and disconnects browser access. Saved history is kept.",
                                           button: "New chat", action: {
                            guard !chat.invalidated, chat.conversationID == generation else { return }
                            chat.clear()
                        }))
                    }.keyboardShortcut("n", modifiers: .command)
                    Button("") { openHistory() }
                        .keyboardShortcut("h", modifiers: [.command, .shift])
                }.hidden()
            }
        }
        // Transient status (a copied URL) floats over the content; it never
        // replaces the transcript or a confirmation panel.
        .overlay(alignment: .bottom) {
            if let banner {
                Text(verbatim: banner).font(.callout.weight(.medium)).lineLimit(1)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(Color.panelBackground, in: Capsule())
                    .overlay { Capsule().strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 0.75) }
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                    .padding(.bottom, route != .activity && headerChat == nil ? 46 : 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .accessibilityLabel(banner)
            }
        }
        .animation(.spring(duration: 0.25), value: banner)
        .overlay(alignment: .bottomTrailing) { ResizeGrip(size: size, onChange: resize, onEnded: resizeCommit) }
    }

    @ViewBuilder private func noticeActions(_ notice: PanelNotice, destructive: Bool) -> some View {
        HStack(spacing: 6) {
            if let copy = notice.copyReport { Button("Copy report", action: copy) }
            Spacer(minLength: 4)
            Button(notice.button == nil ? "Done" : "Cancel", action: back).keyboardShortcut(.cancelAction)
            if let button = notice.button {
                Button(button, action: confirm)
                    .buttonStyle(.borderedProminent)
                    .tint(destructive ? .red : nil)
            }
        }
    }

    private func serverAction(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 26, height: 24).contentShape(Rectangle())
        }.buttonStyle(.borderless).hoverSurface(cornerRadius: 6).help(title).accessibilityLabel(title)
    }

    // Only a launch in flight needs a row of its own; a settled model is
    // controlled from its status pill.
    @ViewBuilder private func modelActions(_ model: PanelModel, registered: Bool) -> some View {
        let stoppable = registered && !model.endpointVerified
        if model.isStarting || stoppable {
            HStack(spacing: 6) {
                if model.isStarting {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini).accessibilityHidden(true)
                        Text("Starting…")
                    }
                }
                if stoppable {
                    Button { dashboard.act(.stop(model.id)) } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }.buttonStyle(.bordered).disabled(dashboard.busy)
                }
            }.controlSize(.small)
        }
    }

    private func modelSettings(_ model: PanelModel, index: Int, preview: ModelLaunchPreview, backendEditor: SplashBackendEditor?) -> some View {
        let controlRoot = capsDirectory.deletingLastPathComponent()
        let registered = PanelModel.registered(model.state)
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                let titleBlock = VStack(alignment: .leading, spacing: 4) {
                    Text(model.name)
                        .font(.title3.weight(.semibold)).tracking(-0.01)
                        .lineLimit(2)
                        .textSelection(.enabled)
                    FlowLayout(spacing: 6) {
                        if model.canRequestStart && !dashboard.busy {
                            StoppedStartBadge(name: model.name) { dashboard.act(.confirmStart(model.id)) }
                        } else if model.endpointVerified {
                            Menu {
                                Button("Chat") { dashboard.act(.chat(index)) }
                                Button("Stop…") { dashboard.act(.stop(model.id)) }
                            } label: {
                                ModelActionPill { _ in
                                    HStack(spacing: 4) {
                                        StatusDot(color: model.tint, size: 6)
                                        Text(model.running ? "Serving · :\(String(model.port))" : model.chatReadiness)
                                        Image(systemName: "chevron.down")
                                    }
                                }
                            }
                            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                            .disabled(dashboard.busy)
                            .help("Chat with or stop \(model.name)")
                        } else if !model.isStarting {
                            HStack(spacing: 4) {
                                StatusDot(color: model.tint, size: 6)
                                Text(model.running && model.port > 0 ? "Serving · :\(String(model.port))" : model.running ? "Serving" : model.stopped ? "Stopped" : model.caption)
                                    .lineLimit(1).truncationMode(.tail)
                            }
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(model.running ? model.tint : Color.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .tintedPill(model.tint)
                            .help(model.caption)
                        }
                        ModelSizeBadge(model: model)
                            .contentShape(Capsule()).fixedSize()
                            .help("Total weight size on disk for this model.")
                        if let quant = model.quantTag {
                            if let source = model.source, Hub.repositoryID(from: source.url) != nil {
                                SettingsChipMenu(title: quant, help: "Quantization \(quant); browse this repository's other quantizations") {
                                    Text(PanelModel.quantHelp(quant))
                                    Divider()
                                    Button("Browse quantizations…") { dashboard.act(.addModelURL(source.url)) }
                                }
                            } else {
                                Text(quant)
                                    .font(.caption2.weight(.medium)).monospacedDigit().foregroundStyle(.secondary)
                                    .padding(.horizontal, 6).padding(.vertical, 1.5).pillSurface()
                                    .contentShape(Capsule()).fixedSize()
                                    .help(PanelModel.quantHelp(quant))
                            }
                        }
                        if model.isDraftHelper {
                            Text("Draft")
                                .font(.caption2.weight(.semibold)).foregroundStyle(.indigo)
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .tintedPill(.indigo)
                                .contentShape(Capsule()).fixedSize()
                                .help("Speculative draft helper — cannot run chat alone. Pair it under a target model’s settings → Draft model to speed up generation.")
                        }
                        contextChip(model, preview: preview)
                        if let backendEditor {
                            backendEditor.chip(title: preview.profile?.backend.title ?? (model.isSplash ? "Splash" : "Backend"))
                                .disabled(dashboard.busy)
                        } else if model.isMLX || model.isSplash {
                            Text(model.isSplash ? "Splash" : "MLX")
                                .font(.caption2.weight(.semibold)).foregroundStyle(.teal)
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .background(Color.teal.opacity(0.12), in: Capsule())
                                .contentShape(Capsule()).fixedSize()
                                .help(model.isSplash
                                      ? "Splash accelerated backend — runs a prepared high-speed Metal package for this model."
                                      : "Native Apple Silicon MLX backend — runs directly on unified memory with Apple’s MLX framework.")
                        }
                        if model.hasVision {
                            HStack(spacing: 3) {
                                Image(systemName: "eye")
                                Text("Vision")
                            }
                            .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 1.5).pillSurface()
                            .contentShape(Capsule()).fixedSize()
                            .help("Supports image input — a matching vision projector (mmproj) is attached so you can drop images into chat.")
                        }
                        if let bench = model.benchmark {
                            HStack(spacing: 2.5) {
                                Image(systemName: "bolt.fill").imageScale(.small)
                                Text(bench.compactDecode).monospacedDigit()
                            }
                            .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 1.5).pillSurface()
                            .contentShape(Capsule()).fixedSize()
                            .help(model.benchmarkHelp ?? "Measured speed: \(bench.shortDecode)")
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 12) {
                        IconTile(symbol: model.icon, color: model.tint, size: 42, corner: 10)
                        titleBlock
                    }
                    modelActions(model, registered: registered)
                    if let profile = preview.profile, let info = preview.contextInfo, info.budgetGiB > 0 {
                        let reservedGiB = Double(profile.reservedMiB) / 1024.0
                        let fraction = reservedGiB / info.budgetGiB
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text("Memory footprint").font(.caption2).foregroundStyle(.secondary)
                                Spacer(minLength: 4)
                                Text("\(SizeText.gib(reservedGiB)) of \(SizeText.gib(info.budgetGiB)) budget")
                                    .font(.caption2.monospacedDigit()).foregroundStyle(fraction > 0.9 ? Color.orange : Color.secondary)
                            }
                            SegmentedMemoryBar(primary: fraction, primaryTint: fraction > 0.9 ? .orange : (model.running ? .green : .accentColor), height: 5)
                        }.padding(.top, 2)
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading).cardSurface()
                PanelSection("Inference", symbol: "cpu") {
                    ModelInferenceSettings(model: model, allModels: dashboard.models, controlRoot: controlRoot,
                                           preview: preview, backendEditor: backendEditor,
                                           applySettingsRestart: applySettingsRestart, busy: dashboard.busy)
                        .settingsGroup()
                }
                PanelSection("Server", symbol: "server.rack") {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 8) {
                            Image(systemName: "server.rack").frame(width: 20).foregroundStyle(.secondary)
                            if model.endpointVerified {
                                Button { dashboard.act(.copy(index)) } label: {
                                    HStack(spacing: 5) {
                                        Text(verbatim: "http://127.0.0.1:\(model.port)/v1")
                                            .font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                                        Image(systemName: "doc.on.doc").font(.caption).foregroundStyle(.secondary)
                                    }.padding(.horizontal, 5).padding(.vertical, 2).contentShape(Rectangle())
                                }.buttonStyle(.plain).hoverSurface(cornerRadius: 5).padding(.leading, -5).help("Copy API URL")
                            } else {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Local API endpoint").font(.callout)
                                    Text("No verified endpoint").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 4)
                            if model.stopped && model.decision == "blocked" {
                                serverAction("Why can’t this model start?", "exclamationmark.triangle") { dashboard.act(.explain(index)) }
                            } else if registered && !model.needsSetup {
                                serverAction("Restart model…", "arrow.clockwise") { dashboard.act(.restart(model.id)) }.disabled(dashboard.busy)
                            }
                        }.controlSize(.small).padding(.vertical, 9)
                        Divider().padding(.leading, 28)
                        ModelPortEditor(model: model) { dashboard.act(.setPort(model.id, $0)) }
                            .disabled(dashboard.busy || model.needsSetup || (!model.stopped && !registered))
                        if model.running {
                            Divider().padding(.leading, 28)
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "waveform.path.ecg").frame(width: 20).foregroundStyle(.secondary).padding(.top, 1)
                                    ModelTelemetryRow(name: nil, port: model.port)
                                }
                                if let warning = model.healthWarning {
                                    HStack(alignment: .top, spacing: 6) {
                                        Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange).padding(.top, 1.5)
                                        Text(warning).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                                    }
                                    .padding(.horizontal, 8).padding(.vertical, 5)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    .padding(.leading, 28)
                                }
                            }.padding(.vertical, 9)
                        }
                        if model.running || model.benchmark != nil {
                            Divider().padding(.leading, 28)
                            ModelBenchmarkRow(model: model, allModels: dashboard.models, controlRoot: controlRoot) { result in
                                onBenchmark(model.id, result)
                            }
                                .id("\(model.id)-\(model.workerPID)")
                        }
                    }.padding(.horizontal, 12).padding(.vertical, 2).rowSurface()
                }
                toolAccess(model)
                PanelSection("Configuration", symbol: "wrench.and.screwdriver") {
                    VStack(alignment: .leading, spacing: 0) {
                        ServiceRow("Display alias", status: model.name == model.originalName ? "Default" : model.name, icon: "pencil") {
                            ModelAliasEditor(model: model, changed: changed)
                        }
                        Divider().padding(.leading, 28)
                        ServiceRow(model.isMLX ? "MLX directory" : "GGUF file", status: model.weightsPath == nil ? "Unknown location" : "Location and source", icon: model.isMLX ? "folder" : "doc") {
                            if let path = model.weightsPath {
                                let url = URL(fileURLWithPath: path)
                                Text(verbatim: path).font(.caption.monospaced()).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(8).codeWellSurface()
                                HStack(spacing: 6) {
                                    Button("Copy path") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(path, forType: .string)
                                    }
                                    Button("Show in Finder") {
                                        NSWorkspace.shared.activateFileViewerSelecting([url])
                                    }
                                }.controlSize(.small)
                            } else {
                                Text("No model file is recorded.").font(.caption)
                            }
                            if let source = model.source {
                                Text(verbatim: source.label).font(.caption.monospaced()).textSelection(.enabled)
                                Button("Copy source URL") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(source.url.absoluteString, forType: .string)
                                }.controlSize(.small)
                            }
                        }
                        Divider().padding(.leading, 28)
                        ServiceRow("Workspace folder", status: WorkspaceFolder.accessEnabled ? (model.sharedFolderPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Not configured") : "Off in Settings", icon: "folder") {
                            FolderSetting(model: model, save: { shareFolder(model.id, $0) }, revoke: { dashboard.act(.revokeFolder(model.id)) }, presentFilePanel: presentFilePanel)
                        }
                        Divider().padding(.leading, 28)
                        ServiceRow("Connect clients", status: "Claude Code, Codex, omp, OpenCode", icon: "terminal") {
                            ClientSnippetView(model: model)
                        }
                        Divider().padding(.leading, 28)
                        ServiceRow("Advanced", status: "API capabilities", icon: "slider.horizontal.3") {
                            if model.running { ReportedCapabilities(port: model.port) }
                            if model.isMLX {
                                Text("MLX reports its own capabilities; overrides are unavailable.").font(.caption)
                            } else if preview.profile == nil {
                                Text("Capabilities can be edited once the next-start backend is verified.").font(.caption)
                            } else if preview.profile?.backend == .splash {
                                Text("Splash reports its own capabilities; overrides are unavailable.").font(.caption)
                            } else {
                                PanelPreferences(kind: .modelCaps, current: settings, changed: changed, capsDirectory: capsDirectory,
                                                 model: model, restartModel: applySettingsRestart)
                            }
                        }
                    }.settingsGroup()
                }
                if let url = model.logURL {
                    PanelSection("Logs", symbol: "doc.text.magnifyingglass", trailing: {
                        Button("Open full log") { dashboard.act(.log(index)) }
                            .buttonStyle(.link).font(.caption)
                    }) {
                        PanelLog(url: url).frame(height: 200).rowSurface()
                    }
                }
                PanelSection(model.sourceRoot != nil ? "Folder source" : "Storage", symbol: model.sourceRoot != nil ? "folder" : "externaldrive") {
                    Group {
                        if let folderRoot = model.sourceRoot {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "folder.badge.minus").frame(width: 20).foregroundStyle(.secondary).padding(.top, 2)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Indexed from folder").font(.callout.weight(.medium))
                                    Text(verbatim: folderRoot).font(.caption.monospaced()).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle).help(folderRoot)
                                    Text("Stops scanning this folder. Files on disk are not deleted.")
                                        .font(.caption).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 8)
                                Button("Remove folder source…") { dashboard.act(.removeFolderSource(model.id)) }
                                    .controlSize(.small).disabled(dashboard.busy)
                            }
                        } else {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "trash").frame(width: 20).foregroundStyle(.red.opacity(0.85)).padding(.top, 2)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Delete model").font(.callout.weight(.medium))
                                    Text("Moves weights to macOS Trash and removes Roster settings for this model.")
                                        .font(.caption).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 8)
                                Button("Move to Trash…", role: .destructive) { dashboard.act(.deleteModel(model.id)) }
                                    .controlSize(.small).tint(.red).disabled(dashboard.busy)
                            }
                        }
                    }.padding(.horizontal, 12).padding(.vertical, 10).rowSurface()
                }
            }.panelColumn().padding(16)
        }
    }

    private func toolAccess(_ model: PanelModel) -> some View {
        let title: String, fetch: String, read: String, create: String
        switch model.endpointVerified ? settingsOrigin : nil {
        case .general:
            title = "General chat"
            fetch = "Public HTTPS only"
            read = "Workspace only"
            create = "Workspace only"
        case .workspace:
            title = "This Workspace"
            if let workspace, workspace.modelID == model.id, let folder = workspace.folder {
                fetch = "Public HTTPS only"
                read = folder.name
                create = workspace.allowsFileCreation ? "Approval for each file" : "Off · enable in Workspace"
            } else {
                fetch = "Choose a folder first"
                read = "No accessible folder"
                create = "Off"
            }
        case nil:
            title = model.endpointVerified ? "By chat type" : "When running"
            fetch = "Public HTTPS only"
            read = model.sharedFolderPath.map { "Workspace · " + URL(fileURLWithPath: $0).lastPathComponent } ?? "Workspace only"
            create = model.sharedFolderPath == nil ? "Choose a Workspace folder first" : "Open Workspace · review each file"
        }
        return PanelSection("Chat tool access", symbol: "hammer", trailing: {
            Text(title).font(.caption).foregroundStyle(.secondary)
        }) {
            VStack(alignment: .leading, spacing: 0) {
                toolAccessRow(icon: "globe", label: "Fetch public URLs", value: fetch)
                Divider().padding(.leading, 28)
                toolAccessRow(icon: "folder", label: "Read Workspace files", value: WorkspaceFolder.accessEnabled ? read : "Off in Settings")
                Divider().padding(.leading, 28)
                toolAccessRow(icon: "doc.badge.plus", label: "Request a new file", value: WorkspaceFolder.accessEnabled ? create : "Off in Settings")
                if WorkspaceFolder.accessEnabled && (!model.endpointVerified || settingsOrigin != .general) {
                    Divider().padding(.leading, 28)
                    Text("Each new .txt or .md file needs your approval. Workspace can’t overwrite existing files or run commands.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 28).padding(.vertical, 8)
                }
            }.padding(.horizontal, 12).padding(.vertical, 2).rowSurface()
        }
    }

    private func toolAccessRow(icon: String, label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary)
            Text(label).font(.callout)
            Spacer(minLength: 8)
            Text(value).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }.padding(.vertical, 8)
    }

    @ViewBuilder private func conversationActions(_ chat: ChatSession, port: Int) -> some View {
        if chatModel?.offersWorkerWebUI == true {
            Button {
                guard !chat.invalidated else { return }
                if let url = URL(string: "http://127.0.0.1:\(port)/"), NSWorkspace.shared.open(url) {
                    ModelActivity.shared.record("Opened the local Web UI.", model: chat.modelName)
                } else {
                    ModelActivity.shared.record("Could not open the local Web UI.", model: chat.modelName, error: true)
                    webFailure("Your default browser could not open the model’s Web UI.")
                }
            } label: { Label("Open model’s Web chat", systemImage: "safari") }
        }
        Button {
            let generation = chat.conversationID
            Task { @MainActor in
                guard !chat.invalidated, chat.conversationID == generation else { return }
                do {
                    let url = try await webLocation(chat)
                    guard !chat.invalidated, chat.conversationID == generation else { return }
                    guard NSWorkspace.shared.open(url) else { throw URLError(.cannotOpenFile) }
                    ModelActivity.shared.record("Opened browser continuation.", model: chat.modelName)
                } catch {
                    guard !chat.invalidated, chat.conversationID == generation else { return }
                    ModelActivity.shared.record("Could not open browser continuation.", model: chat.modelName, error: true)
                    webFailure(error.localizedDescription)
                }
            }
        } label: { Label("Continue this conversation in the browser", systemImage: "arrow.up.forward.app") }
        Divider()
    }

    // Everything an open chat can do sits in its status chip's menu, for general
    // chat and Workspace alike.
    @ViewBuilder private func chatActions(_ chat: ChatSession) -> some View {
        ConversationHistoryActions(chat: chat, review: review, presentFilePanel: presentFilePanel, openHistory: openHistory)
        if case .chat(_, _, let port) = route { conversationActions(chat, port: port) }
        chatModelActions(chat)
        Divider()
        Button(role: .destructive) { dashboard.act(.stop(chat.modelID)) } label: {
            Label("Stop model…", systemImage: "stop.fill")
        }.disabled(dashboard.busy)
    }

    // One context chip for Model settings and the chat welcome: a menu when the window can
    // change (a running model restarts onto the choice), plain text otherwise.
    @ViewBuilder private func contextChip(_ model: PanelModel, preview: ModelLaunchPreview, suffix: String = "") -> some View {
        let controlRoot = capsDirectory.deletingLastPathComponent()
        if let ctx = model.contextTokens ?? preview.profile?.context {
            let title = ContextPreference.formatTokens(ctx) + suffix
            if let splash = preview.splash {
                SplashContextEditor(model: model, controlRoot: controlRoot, settings: splash,
                    applySettingsRestart: applySettingsRestart, saved: preview.refresh,
                    feedback: Binding(get: { preview.splashFeedback }, set: { preview.splashFeedback = $0 }),
                    chip: title)
                    .disabled(dashboard.busy)
            } else if preview.profile != nil, let info = preview.contextInfo, info.allowsOverrides {
                ModelContextEditor(model: model, controlRoot: controlRoot, applyContextRestart: applySettingsRestart,
                    info: info, parallel: preview.profile?.slots ?? 1, saved: preview.refresh,
                    chip: title).disabled(dashboard.busy)
            } else {
                Text(title)
                    .font(.caption2.weight(.medium)).monospacedDigit().foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1.5).pillSurface()
                    .contentShape(Capsule()).fixedSize()
                    .help("Context window (\(ContextPreference.formatTokens(ctx)) tokens) — how much conversation history and code fits in one session.")
            }
        }
    }

    private func chatContextChip(_ model: PanelModel?) -> AnyView? {
        guard let model, model.contextTokens != nil else { return nil }
        return AnyView(ModelBackendSettings(model: model, controlRoot: capsDirectory.deletingLastPathComponent(),
                                            restartModel: applySettingsRestart, changed: changed) { preview, _ in
            contextChip(model, preview: preview, suffix: " context")
        }.id(ModelProfileIdentity(model)))
    }

    @ViewBuilder private func chatModelActions(_ chat: ChatSession) -> some View {
        if let i = dashboard.models.firstIndex(where: { $0.id == chat.modelID && $0.endpointVerified }) {
            if case .chat = route {
                Button { dashboard.act(.workspace(i)) } label: {
                    if !WorkspaceFolder.accessEnabled {
                        Label("Workspace folder access is off in Settings", systemImage: "folder")
                    } else if workspace?.modelID == chat.modelID {
                        Label("Return to Workspace", systemImage: "folder")
                    } else if let path = dashboard.models[i].sharedFolderPath {
                        Label("Open Workspace: Read \(URL(fileURLWithPath: path).lastPathComponent) and propose new files for review", systemImage: "folder")
                    } else {
                        Label("Open Workspace: Choose a folder to read…", systemImage: "folder.badge.plus")
                    }
                }.disabled(!WorkspaceFolder.accessEnabled)
            }
            Button { dashboard.act(.copy(i)) } label: { Label("Copy API base URL", systemImage: "doc.on.doc") }
        }
        Button { dashboard.act(.modelSettings(chat.modelID)) } label: {
            Label("Model settings…", systemImage: "cpu")
        }
    }
}

// Tucked corner resize grip: drag to grow or shrink the panel. The size persists
// across navigation; only the Expand/Restore toggle or the grip changes it.
private struct ResizeGrip: View {
    private final class GripStart: ObservableObject {
        @Published var value: CGSize?
        @Published var over = false
    }
    let size: CGSize
    let onChange: (CGSize) -> Void
    let onEnded: () -> Void
    @StateObject private var start = GripStart()

    var body: some View {
        Canvas { context, sz in
            let stroke = Color.primary.opacity(start.over ? 0.35 : 0.14)
            var path = Path()
            path.move(to: CGPoint(x: sz.width - 4, y: sz.height - 9))
            path.addLine(to: CGPoint(x: sz.width - 9, y: sz.height - 4))
            path.move(to: CGPoint(x: sz.width - 4, y: sz.height - 5.5))
            path.addLine(to: CGPoint(x: sz.width - 5.5, y: sz.height - 4))
            context.stroke(path, with: .color(stroke), style: StrokeStyle(lineWidth: 1, lineCap: .round))
        }
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
            .help("Drag to resize the panel")
            .accessibilityLabel("Resize panel")
            .onHover { start.over = $0 }
            .onDisappear { start.over = false }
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
        @Published var follow = true
        @Published var errorsOnly = false
    }
    @StateObject private var tail = Tail()
    private static let errorMarkers = ["error", "fail", "fatal", "panic", "abort", "exception", "assert", "unusable"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                PanelSearchField(text: $tail.filter).help("Filter log lines")
                Toggle("Errors", isOn: $tail.errorsOnly).toggleStyle(.button).controlSize(.small)
                    .help("Show only lines containing error or failure markers.")
                Toggle("Follow", isOn: $tail.follow).toggleStyle(.button).controlSize(.small)
                    .help("Keep the newest matching log line visible. Turn off to read earlier lines.")
                Button {
                    guard !tail.copied, !tail.text.isEmpty else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(displayLog(), forType: .string)
                    tail.copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        tail.copied = false
                    }
                } label: {
                    if tail.copied {
                        Label("Copied", systemImage: "checkmark").contentTransition(.symbolEffect(.replace))
                    } else {
                        Text("Copy")
                    }
                }.controlSize(.small).disabled(displayLog().isEmpty || tail.text == "Loading…")
                    .accessibilityLabel("Copy the shown log to the clipboard")
            }.padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    let lines = tail.text.split(separator: "\n", omittingEmptySubsequences: false)
                    if tail.text.isEmpty {
                        Text("Waiting for the first log entry…").foregroundStyle(.secondary)
                    } else if tail.filter.isEmpty && !tail.errorsOnly {
                        ForEach(lines.indices, id: \.self) { i in
                            let isErr = Self.isErrorLine(lines[i])
                            Text(verbatim: String(lines[i])).font(.caption.monospaced())
                                .foregroundStyle(isErr ? Color.orange : Color.primary)
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 4).padding(.vertical, isErr ? 1 : 0)
                                .background(isErr ? Color.orange.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                    } else {
                        let matches = lines.indices.filter {
                            (!tail.errorsOnly || Self.isErrorLine(lines[$0])) &&
                            (tail.filter.isEmpty || lines[$0].localizedCaseInsensitiveContains(tail.filter))
                        }
                        if matches.isEmpty {
                            Text(tail.errorsOnly ? "No error lines" : "No matching lines").font(.caption).foregroundStyle(.secondary).padding(.vertical, 8)
                        } else {
                            ForEach(matches, id: \.self) { i in
                                let isErr = Self.isErrorLine(lines[i])
                                Text(verbatim: String(lines[i])).font(.caption.monospaced())
                                    .foregroundStyle(isErr ? Color.orange : Color.primary)
                                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 4).padding(.vertical, isErr ? 1 : 0)
                                    .background(isErr ? Color.orange.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            }
                        }
                    }
                    Color.clear.frame(height: 1).id("log-bottom")
                }.padding(10)
            }
            .onChange(of: tail.text, initial: true) { _, _ in if tail.follow { proxy.scrollTo("log-bottom", anchor: .bottom) } }
            .onChange(of: tail.filter) { _, _ in if tail.follow { proxy.scrollTo("log-bottom", anchor: .bottom) } }
            .onChange(of: tail.follow) { _, follow in if follow { proxy.scrollTo("log-bottom", anchor: .bottom) } }
            }
            .task(id: url) {
                while !Task.isCancelled {
                    tail.text = await Task.detached { [url] in
                        do {
                            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? file.close() }
                            var info = stat()
                            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return "The model log is not a regular file." }
                            let end = try file.seekToEnd(), length = min(end, 32_768)
                            try file.seek(toOffset: end - length)
                            return String(decoding: try file.read(upToCount: Int(length)) ?? Data(), as: UTF8.self)
                        } catch { return error.localizedDescription }
                    }.value
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                }
            }
            Divider()
            HStack(spacing: 6) {
                StatusDot(color: .green, size: 5.5)
                Text("Live log · last 32 KiB · refreshes every 3 seconds")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text("\(displayLog().split(separator: "\n", omittingEmptySubsequences: false).count) lines")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
            }.padding(.horizontal, 12).padding(.vertical, 8)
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

private struct ModelPortEditor: View {
    private final class Draft: ObservableObject {
        @Published var automatic = true
        @Published var number = ""
    }
    @StateObject private var draft = Draft()
    let model: PanelModel
    let apply: (Int?) -> Void

    private var port: Int? {
        guard draft.number.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(draft.number), (1024...65535).contains(value) else { return nil }
        return value
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "network").frame(width: 20).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Auto port").font(.callout)
                    if !draft.automatic {
                        Text("Fixed loopback port (1024–65535)").font(.caption).foregroundStyle(.secondary)
                    } else if model.port > 0 {
                        Text("Currently assigned :\(String(model.port))").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if !draft.automatic {
                    TextField("1024–65535", text: $draft.number)
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                        .frame(width: 84).accessibilityLabel("Custom port")
                        .onSubmit {
                            if let port, draft.number != model.portMode {
                                let selection = port
                                reset()
                                apply(selection)
                            }
                        }
                }
                Toggle("Auto port", isOn: Binding(
                    get: { draft.automatic },
                    set: { enable in
                        draft.automatic = enable
                        if enable && model.portMode != "auto" {
                            reset()
                            apply(nil)
                        }
                    }
                )).labelsHidden().toggleStyle(.switch)
            }
            if !draft.automatic && (model.portMode == "auto" || draft.number != model.portMode) {
                if port == nil {
                    Text("Enter a port between 1024 and 65535.").font(.caption).foregroundStyle(.orange).padding(.leading, 28)
                }
                HStack(spacing: 6) {
                    Spacer()
                    Button("Cancel", action: reset)
                    Button("Apply") {
                        let selection = port
                        reset()
                        apply(selection)
                    }.buttonStyle(.borderedProminent).disabled(port == nil)
                }.padding(.top, 2)
            }
        }.controlSize(.small).padding(.vertical, 9)
            .onAppear(perform: reset).onChange(of: model.portMode) { _, _ in reset() }
    }
    private func reset() {
        draft.automatic = model.portMode == "auto"
        draft.number = draft.automatic ? (model.port > 0 ? String(model.port) : "") : model.portMode
    }
}

private struct ModelAliasEditor: View {
    private final class Draft: ObservableObject { @Published var text = "" }
    @StateObject private var draft = Draft()
    let model: PanelModel
    let changed: () -> Void
    private var original: String { model.originalName ?? model.name }
    private var alias: String { draft.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func save() {
        let key = PanelModel.aliasKey(model.id)
        if alias.isEmpty || alias == original { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(alias, forKey: key) }
        changed()
    }
    var body: some View {
        HStack(spacing: 6) {
            TextField(original, text: $draft.text).textFieldStyle(.roundedBorder).accessibilityLabel("Display alias").onSubmit(save)
            Button("Save", action: save).disabled((alias.isEmpty ? original : alias) == model.name)
        }.controlSize(.small).help("Clear the alias to restore the original model name.")
            .onAppear { draft.text = model.name == original ? "" : model.name }
    }
}

private struct FolderSetting: View {
    private final class Draft: ObservableObject { @Published var path = "" }
    @StateObject private var draft = Draft()
    let model: PanelModel, save: (String) -> Void, revoke: () -> Void
    let presentFilePanel: PresentFilePanel

    private func chooseFolder() {
        let picker = NSOpenPanel()
        picker.title = "Choose Workspace folder"
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = true
        if let current = model.sharedFolderPath {
            picker.directoryURL = URL(fileURLWithPath: current, isDirectory: true)
        }
        presentFilePanel(picker) {
            guard let url = picker.url else { return }
            draft.path = url.path
            save(url.path)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let current = model.sharedFolderPath {
                Text(verbatim: current).font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8).codeWellSurface()
            } else {
                Text("No shared folder configured.").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                TextField("Existing folder path", text: $draft.path).textFieldStyle(.roundedBorder).disabled(!WorkspaceFolder.accessEnabled)
                Button("Choose…", action: chooseFolder).disabled(!WorkspaceFolder.accessEnabled)
            }.controlSize(.small)
            HStack(spacing: 6) {
                Button("Share folder…") { save(draft.path) }.disabled(!WorkspaceFolder.accessEnabled || draft.path.isEmpty)
                Button("Use default…") { save(WorkspaceFolder.sharedURL.path) }.disabled(!WorkspaceFolder.accessEnabled)
                Button("Revoke…", action: revoke).disabled(model.sharedFolderPath == nil)
            }.controlSize(.small)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ModelSizeBadge: View {
    private final class State: ObservableObject { @Published var label: String? }
    @StateObject private var state = State()
    let model: PanelModel

    var body: some View {
        Group {
            if let label = state.label {
                Text(label).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }.task(id: model.id) {
            let id = model.id, path = model.weightsPath, root = model.sourceRoot
            let bytes = await Task.detached(priority: .utility) {
                Hub.diskSizeBytes(for: id, weightsPath: path, sourceRoot: root)
            }.value
            if !Task.isCancelled { state.label = bytes.map(SizeText.bytes) }
        }
    }
}


private struct ModelBenchmarkRow: View {
    private final class State: ObservableObject {
        @Published var phase: ModelBenchmark.Phase?
        @Published var error = ""
        @Published var showComparison = false
        var task: Task<Void, Never>?

        var isRunning: Bool { phase != nil }

        func cancel() {
            task?.cancel()
            task = nil
            phase = nil
        }
    }
    @StateObject private var state = State()
    let model: PanelModel
    let allModels: [PanelModel]
    let controlRoot: URL
    var onSaved: (ModelBenchmarkResult) -> Void = { _ in }

    private func measuredModels(current: ModelBenchmarkResult) -> [(id: String, name: String, result: ModelBenchmarkResult)] {
        allModels.compactMap { m in
            if m.id == model.id { return (m.id, m.name, current) }
            guard let b = m.benchmark, let config = current.config, b.config?.contextTokens == config.contextTokens else { return nil }
            return (m.id, m.name, b)
        }.sorted { $0.result.decodeTokPerSec > $1.result.decodeTokPerSec }
    }

    private func rankLabel(for measured: [(id: String, name: String, result: ModelBenchmarkResult)]) -> String? {
        guard measured.count >= 2, let idx = measured.firstIndex(where: { $0.id == model.id }) else { return nil }
        return "Output #\(idx + 1) of \(measured.count) measured at this context"
    }

    private func runBenchmark() {
        state.cancel()
        state.error = ""
        state.phase = .speed
        state.task = Task { @MainActor in
            defer {
                state.phase = nil
                state.task = nil
            }
            do {
                let result = try await ModelBenchmark.runSuite(model: model) { phase in
                    state.phase = phase
                }
                try Task.checkCancellation()
                do {
                    try ModelBenchmarkResult.save(result, id: model.id, controlRoot: controlRoot)
                    if let readiness = result.agentReadiness {
                        ModelActivity.shared.record("Benchmark: \(result.shortDecode) · \(readiness.rating) (\(readiness.passedCount)/\(readiness.totalCount)).", model: model.name)
                    } else {
                        ModelActivity.shared.record("Measured local speed: \(result.shortDecode).", model: model.name)
                    }
                    onSaved(result)
                } catch {
                    state.error = "Measured, but could not save: \(error.localizedDescription)"
                }
            } catch {
                if !Task.isCancelled { state.error = error.localizedDescription }
            }
        }
    }

    private var actionTitle: String {
        guard let result = model.benchmark else { return "Run" }
        return result.agentReadiness == nil ? "Run full check" : "Re-run"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: "gauge.with.dots.needle.67percent").frame(width: 20).foregroundStyle(.secondary)
                Text("Benchmark").font(.callout)
                Spacer(minLength: 4)
                if state.isRunning {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(state.phase?.rawValue ?? "Running…")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Cancel") { state.cancel() }.controlSize(.small)
                    }
                } else if model.state == "ready" {
                    Button(actionTitle, action: runBenchmark)
                        .controlSize(.small)
                        .help("Measure prompt/output speed and run 3 agent readiness checks (tool calls, code edits, strict JSON).")
                } else if model.state == "sleeping" {
                    Text("Wake model to run").font(.caption).foregroundStyle(.tertiary)
                } else {
                    Text("Start model to re-run").font(.caption).foregroundStyle(.tertiary)
                }
            }
            if let result = model.benchmark {
                let measured = measuredModels(current: result)
                HStack(spacing: 12) {
                    MetricTile(label: "Prompt", value: String(format: "%.0f tok/s", result.prefillTokPerSec))
                    MetricTile(label: "Output", value: String(format: "%.1f tok/s", result.decodeTokPerSec), tint: .accentColor)
                    if let rss = result.rssGiB {
                        MetricTile(label: "Memory", value: String(format: "%.1f GiB", rss))
                    }
                }.padding(.leading, 28)

                if let readiness = result.agentReadiness {
                    let tint: Color = readiness.rating == "Agent Ready" ? .green : (readiness.passedCount > 0 ? .orange : .secondary)
                    let symbol = readiness.rating == "Agent Ready" ? "checkmark.seal.fill" : (readiness.passedCount > 0 ? "exclamationmark.triangle" : "bubble.left")
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Image(systemName: symbol).font(.caption).foregroundStyle(tint).accessibilityHidden(true)
                            Text(readiness.rating).font(.caption.weight(.semibold)).foregroundStyle(tint)
                            Text("\(readiness.passedCount)/\(readiness.totalCount)")
                                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            HStack(spacing: 8) {
                                ForEach(readiness.checks, id: \.label) { check in
                                    HStack(spacing: 3) {
                                        Image(systemName: check.passed ? "checkmark.circle.fill" : "xmark.circle")
                                            .font(.caption2)
                                            .foregroundStyle(check.passed ? Color.green : Color.secondary)
                                            .accessibilityHidden(true)
                                        Text(check.label)
                                            .font(.caption2)
                                            .foregroundStyle(check.passed ? .primary : .secondary)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .codeWellSurface()
                    .padding(.leading, 28)
                } else {
                    Text("Speed measured automatically · Run full check to test tool calls, code edits, and JSON output.")
                        .font(.caption2).foregroundStyle(.tertiary)
                        .padding(.leading, 28)
                }

                if let rank = rankLabel(for: measured) {
                    HStack(spacing: 8) {
                        Text([rank, result.configSummary].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption2).foregroundStyle(.tertiary)
                        Spacer(minLength: 4)
                        Button(state.showComparison ? "Hide" : "Compare (\(measured.count))") {
                            state.showComparison.toggle()
                        }.buttonStyle(.link).font(.caption2)
                    }.padding(.leading, 28)
                    if state.showComparison {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(measured, id: \.id) { entry in
                                HStack(spacing: 6) {
                                    Text(verbatim: entry.name)
                                        .font(.caption2.weight(entry.id == model.id ? .semibold : .regular))
                                        .foregroundStyle(entry.id == model.id ? .primary : .secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    Text(String(format: "%.1f output tok/s", entry.result.decodeTokPerSec))
                                        .font(.caption2.monospacedDigit().weight(entry.id == model.id ? .semibold : .regular))
                                    Text(String(format: "· %.0f prompt tok/s", entry.result.prefillTokPerSec))
                                        .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                                    if let rss = entry.result.rssGiB {
                                        Text(String(format: "· %.1fG", rss))
                                            .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                                    }
                                    if let readiness = entry.result.agentReadiness {
                                        Text(readiness.rating == "Agent Ready" ? "· Agent Ready" : "· \(readiness.passedCount)/\(readiness.totalCount)")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(readiness.rating == "Agent Ready" ? .green : .secondary)
                                    }
                                }
                                if let summary = entry.result.configSummary {
                                    Text(summary).font(.caption2).foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .padding(8).codeWellSurface().padding(.leading, 28)
                    }
                } else if let cfg = result.configSummary {
                    Text(cfg).font(.caption2).foregroundStyle(.tertiary).padding(.leading, 28)
                }
            }
            if !state.error.isEmpty {
                Text(verbatim: state.error).font(.caption).foregroundStyle(.orange).padding(.leading, 28)
            }
        }.padding(.vertical, 9)
            .onDisappear { state.cancel() }
    }
}

private struct ModelActionPill<Content: View>: View {
    private final class Hover: ObservableObject { @Published var active = false }
    @StateObject private var hover = Hover()
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(hover.active)
            .font(.caption2.weight(.medium))
            .actionPill(highlighted: hover.active)
            .contentShape(Capsule())
            .onHover { hover.active = $0 }
            .onDisappear { hover.active = false }
    }
}

private struct StoppedStartBadge: View {
    let name: String, action: () -> Void

    var body: some View {
        Button(action: action) {
            ModelActionPill { hovered in
                ZStack {
                    Label("Stopped", systemImage: "play.fill").hidden()
                    Label(hovered ? "Start" : "Stopped", systemImage: "play.fill")
                }
            }
        }
        .buttonStyle(.plain)
        .help("Start \(name)")
        .accessibilityLabel("Start \(name)")
        .accessibilityValue("Stopped")
    }
}

private struct ModelProfileIdentity: Hashable {
    let id: String, path: String?, needsSetup: Bool, mlx: Bool
    init(_ model: PanelModel) {
        id = model.id; path = model.weightsPath; needsSetup = model.needsSetup; mlx = model.isMLX
    }
}


private final class ModelLaunchPreview: ObservableObject {
    @Published var profile: NextStartProfile?
    @Published var contextInfo: ModelContextInfo?
    @Published var message = "Checking next start…"
    @Published var loading = true
    @Published var overrides: [String] = []
    @Published var backend = SplashPreference.automatic
    @Published var splash: SplashSettings?
    @Published var splashFeedback = ""
    @Published var revision = 0

    func refresh() {
        profile = nil; splash = nil; overrides = []; loading = true; message = "Checking next start…"; revision += 1
    }

    @MainActor func load(_ model: PanelModel, controlRoot: URL) async {
        let id = model.id, request = revision
        defer { if !Task.isCancelled && revision == request { loading = false } }
        if model.isDraftHelper { message = "Pair this draft with a target model in its advanced settings."; return }
        if model.needsSetup { message = "Install or locate this model to preview its next start."; return }
        let expectedPath = model.weightsPath
        let (choice, names, nextProfile, info, settings, ok, text) = await Task.detached(priority: .utility) {
            let choice = SplashPreference.read(id: id, controlRoot: controlRoot)
            let (ok, text) = control("next-profile", LocalModel(id: id, name: id, logPath: ""))
            let profile = ok ? NextStartProfile(text, expectedPath: expectedPath) : nil
            let response = profile.map { _ in control("context-info", LocalModel(id: id, name: id, logPath: "")) }
            let info = response.flatMap { $0.0 ? ModelContextInfo.parse($0.1) : nil }
            var settings: SplashSettings?
            var names = [String]()
            if choice != .automatic { names.append("backend") }
            if let profile, profile.backend == .splash {
                let context = SplashContextPreference.read(id: id, controlRoot: controlRoot)
                let slots = ParallelSlotsPreference.saved(id: id, controlRoot: controlRoot)
                let detail = response?.1 ?? ""
                settings = SplashSettings(profile: profile, context: context, slots: slots, budgetGiB: info?.budgetGiB,
                                          budgetMessage: detail.hasPrefix("blocked ") ? String(detail.dropFirst(8)) : "Model memory budget unavailable.")
                if context != nil { names.append("Splash context") }
                if slots != nil { names.append("slots") }
                if SamplingPreset.override(id: id, controlRoot: controlRoot) != nil { names.append("sampling") }
            } else if choice != .splash {
                if ContextPreference.read(id: id, controlRoot: controlRoot) != .auto { names.append("context") }
                if ParallelSlotsPreference.read(id: id, controlRoot: controlRoot) != 1 { names.append("slots") }
                if !SlotCachePreference.read(id: id, controlRoot: controlRoot) { names.append("idle cache") }
                if DraftModelPreference.read(id: id, controlRoot: controlRoot) != nil { names.append("draft") }
                if SpeculativePreference.read(id: id, controlRoot: controlRoot) != .auto { names.append("speculation") }
                if ReasoningBudget.read(id: id, controlRoot: controlRoot) != .runtimeDefault { names.append("reasoning") }
                if SamplingPreset.override(id: id, controlRoot: controlRoot) != nil { names.append("sampling") }
            }
            return (choice, names, profile, info, settings, ok, text)
        }.value
        guard !Task.isCancelled, revision == request else { return }
        backend = choice; overrides = names
        contextInfo = info
        splash = settings
        profile = nextProfile
        message = !ok && text.hasPrefix("blocked ") ? String(text.dropFirst(8)) : "Next-start profile unavailable."
    }
}

private struct ModelBackendSettings<Content: View>: View {
    let model: PanelModel, controlRoot: URL
    let restartModel: (String) -> Void
    let changed: () -> Void
    @ViewBuilder let content: (ModelLaunchPreview, SplashBackendEditor?) -> Content
    @StateObject private var preview = ModelLaunchPreview()
    @StateObject private var form = SplashBackendForm()

    var body: some View {
        let candidate = model.id.hasPrefix("hub-") && !model.isMLX && model.weightsPath.flatMap { SplashPackage.variant(for: URL(fileURLWithPath: $0)) } != nil
        let editor = candidate || preview.backend != .automatic
            ? SplashBackendEditor(model: model, controlRoot: controlRoot, preference: preview.backend, form: form, restartModel: restartModel) {
                preview.refresh(); changed()
            } : nil
        content(preview, editor)
            .task(id: preview.revision) { await preview.load(model, controlRoot: controlRoot) }
            .onChange(of: model.plannedContextTokens) { _, _ in preview.refresh() }
            .onChange(of: model.workerPID) { _, _ in preview.refresh() }
    }
}

private struct ModelInferenceSettings: View {
    let model: PanelModel, allModels: [PanelModel], controlRoot: URL
    @ObservedObject var preview: ModelLaunchPreview
    let backendEditor: SplashBackendEditor?, applySettingsRestart: (String) -> Void, busy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Next start").font(.callout.weight(.semibold))
                    Spacer()
                    if !model.needsSetup && !model.isDraftHelper {
                        Button { preview.refresh() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless).accessibilityLabel("Refresh next-start profile")
                            .disabled(preview.loading)
                            .help("Recheck this model and its saved settings")
                    }
                }
                if let profile = preview.profile {
                    let tokens = ContextPreference.formatTokens(profile.context)
                    Text(verbatim: "\(profile.backend.title) · \(tokens) context per chat")
                        .font(.callout)
                    Text(verbatim: "\(profile.slots) \(profile.slots == 1 ? "slot" : "slots") · \(profile.kv) KV · reserves \(SizeText.gib(Double(profile.reservedMiB) / 1024)) on start")
                    if profile.backend == .splash {
                        if profile.slots == SplashContextPreference.rotationLanes {
                            Text("Up to \(SplashContextPreference.rotationResidents) streams take turns, \(profile.slots) at a time. Splash starts with \(ParallelSlotsPreference.splashDefault) slots if memory is tight.")
                        }
                        Text("Splash uses the prepared DFlash2 draft. Only context, slots and sampling settings apply.")
                    } else if profile.backend == .mlx {
                        Text("MLX manages decoding and serves one request at a time.")
                    } else if let strategy = profile.speculation {
                        Text("Speculative decoding: \(strategy.label)")
                    }
                } else { Text(verbatim: preview.message) }
                if !preview.overrides.isEmpty {
                    Text("Saved overrides: \(preview.overrides.joined(separator: ", ")).")
                } else if preview.profile != nil {
                    Text("Automatic settings")
                }
                if preview.profile != nil && model.stopped && ["blocked", "switch", "trial", "start-anyway"].contains(model.decision) {
                    Label(model.caption, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if model.endpointVerified { Text("Changes apply immediately and restart the running server.") }
            }.font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).padding(.vertical, 9)
            if !model.needsSetup && !model.isDraftHelper {
                Divider()
                ServiceRow("Advanced inference", status: preview.overrides.isEmpty ? "Optional" : "Customized", icon: "slider.horizontal.3") {
                    backendEditor
                    if preview.loading {
                        Text("Checking next start…")
                    } else if let splash = preview.splash {
                        SplashContextEditor(model: model, controlRoot: controlRoot, settings: splash,
                                            applySettingsRestart: applySettingsRestart, saved: preview.refresh, feedback: $preview.splashFeedback)
                        Divider()
                        SplashSlotsEditor(model: model, controlRoot: controlRoot, settings: splash,
                                          applySettingsRestart: applySettingsRestart, saved: preview.refresh, feedback: $preview.splashFeedback)
                        Divider()
                        ModelSamplingEditor(model: model, controlRoot: controlRoot, applySettingsRestart: applySettingsRestart, saved: preview.refresh)
                    } else if preview.backend != .splash {
                        if preview.profile == nil {
                            Text("These are saved preferences, not a verified launch profile.")
                        }
                        if model.id == "qwen" || model.id.hasPrefix("hub-") {
                            ModelRuntimeEditors(model: model, allModels: allModels, controlRoot: controlRoot,
                                                applySettingsRestart: applySettingsRestart,
                                                verified: preview.profile != nil, saved: preview.refresh)
                            Divider()
                        }
                        if !model.isMLX && preview.profile?.backend != .mlx {
                            ModelReasoningEditor(model: model, controlRoot: controlRoot, applySettingsRestart: applySettingsRestart, saved: preview.refresh)
                            Divider()
                        }
                        ModelSamplingEditor(model: model, controlRoot: controlRoot, applySettingsRestart: applySettingsRestart, saved: preview.refresh)
                    }
                }.disabled(busy)
                    .onChange(of: model.workerPID) { _, _ in preview.splashFeedback = "" }
                    .onChange(of: preview.backend) { _, _ in preview.splashFeedback = "" }
            }
        }
    }
}

private final class SplashBackendForm: ObservableObject {
    @Published var available: Bool?
    @Published var saving = false
    @Published var problem = ""

    static func availability(id: String) async -> (Bool, String) {
        await Task.detached(priority: .utility) {
            control("splash-available", LocalModel(id: id, name: id, logPath: ""))
        }.value
    }
}

private struct SettingsChipMenu<Items: View>: View {
    let title: String, help: String
    @ViewBuilder let items: () -> Items
    var body: some View {
        Menu(content: items) {
            ModelActionPill { _ in
                HStack(spacing: 3) {
                    Text(verbatim: title).monospacedDigit()
                    Image(systemName: "chevron.down")
                }
            }
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help(help).accessibilityLabel(help).accessibilityValue(title)
    }
}

private struct SplashBackendEditor: View {
    let model: PanelModel, controlRoot: URL, preference: SplashPreference
    @ObservedObject var form: SplashBackendForm
    let restartModel: (String) -> Void
    let changed: () -> Void

    private func select(_ choice: SplashPreference) {
        guard choice != preference else { return }
        form.saving = true
        Task { @MainActor in
            defer { form.saving = false }
            if choice == .splash {
                let (ok, detail) = await SplashBackendForm.availability(id: model.id)
                form.available = ok
                guard ok else { form.problem = detail; return }
            }
            do {
                try SplashPreference.write(choice, id: model.id, controlRoot: controlRoot)
                form.problem = ""
                changed()
                if PanelModel.registered(model.state),
                   let available = form.available,
                   model.isSplash != (choice == .automatic ? available : choice == .splash) {
                    restartModel(model.id)
                }
            } catch { form.problem = error.localizedDescription }
        }
    }

    func chip(title: String) -> some View {
        SettingsChipMenu(title: title, help: "Choose inference backend; changes may restart the model") {
            Picker("Backend", selection: Binding(get: { preference }, set: select)) {
                Text("Automatic").tag(SplashPreference.automatic)
                Text("llama.cpp").tag(SplashPreference.llama)
                Text("Splash").tag(SplashPreference.splash).disabled(form.available != true)
            }.pickerStyle(.inline)
        }.disabled(form.saving || form.available == nil)
            .task(id: model.weightsPath) {
                let (ok, _) = await SplashBackendForm.availability(id: model.id)
                if !Task.isCancelled { form.available = ok }
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Backend for next start").font(.callout)
            Picker("Backend for next start", selection: Binding(get: { preference }, set: select)) {
                Text("Automatic").tag(SplashPreference.automatic)
                Text("llama.cpp").tag(SplashPreference.llama)
                Text("Splash").tag(SplashPreference.splash).disabled(form.available != true)
            }.pickerStyle(.segmented).labelsHidden().controlSize(.small).disabled(form.saving)
            if let available = form.available {
                Text(available ? "Automatic uses Splash on this Mac." : "Automatic uses llama.cpp on this Mac.")
                if !available && preference == .splash {
                    Text("Splash could not be verified. Select Automatic or llama.cpp to start this model.")
                }
            }
            if !form.problem.isEmpty { Text(verbatim: form.problem).foregroundStyle(.orange) }
        }.font(.caption).foregroundStyle(.secondary).padding(.vertical, 9)
            .task(id: model.weightsPath) {
                let (ok, detail) = await SplashBackendForm.availability(id: model.id)
                if !Task.isCancelled {
                    form.available = ok
                    form.problem = !ok && detail.hasPrefix("blocked ") ? String(detail.dropFirst(8)) : ""
                }
            }
        Divider()
    }
}

private struct SplashSettings {
    let profile: NextStartProfile
    let context: Int?, slots: Int?
    let budgetGiB: Double?
    let budgetMessage: String

    // The controller owns the selected profile. Estimate only alternatives, choosing the
    // window before rotation so Auto never trades a longer context for more slots.
    func estimate(context: Int?, slots: Int?) -> (tokens: Int, lanes: Int, mib: Int)? {
        if context == self.context, slots == self.slots {
            return (profile.context, profile.slots, profile.reservedMiB)
        }
        guard let budgetGiB else { return nil }
        let tokens = context ?? SplashContextPreference.automatic(budgetGiB: budgetGiB, lanes: slots ?? ParallelSlotsPreference.splashDefault)
        let lanes = slots ?? SplashContextPreference.automaticLanes(for: tokens, budgetGiB: budgetGiB)
        return (tokens, lanes, SplashContextPreference.reservationMiB(for: tokens, lanes: lanes))
    }

    func fits(_ mib: Int) -> Bool {
        budgetGiB.map { Double(mib) <= $0 * 1024 } == true
    }

    func cost(_ mib: Int) -> String {
        let over = budgetGiB != nil && !fits(mib)
        return SizeText.gib(Double(mib) / 1024) + (over ? " · over budget" : "")
    }
}

private struct SplashContextEditor: View {
    let model: PanelModel, controlRoot: URL, settings: SplashSettings
    let applySettingsRestart: (String) -> Void, saved: () -> Void
    @Binding var feedback: String
    var chip: String? = nil

    /// `choice == nil` is Automatic: the largest window up to 64K that fits the budget.
    private func apply(_ choice: Int?) {
        guard choice != settings.context else { return }
        do {
            try SplashContextPreference.write(choice, id: model.id, controlRoot: controlRoot)
            // Restart only if the next start differs from what is serving and fits the budget.
            let target = settings.estimate(context: choice, slots: settings.slots)
            let registered = PanelModel.registered(model.state) && target.map {
                $0.tokens != model.contextTokens && settings.fits($0.mib)
            } == true
            feedback = registered ? "Applying and restarting…" : "Saved for next start."
            ModelActivity.shared.record("Saved Splash context window.", model: model.name)
            saved()
            if registered { applySettingsRestart(model.id) }
        } catch {
            feedback = error.localizedDescription
            ModelActivity.shared.record("Could not save Splash context window.", model: model.name, error: true)
        }
    }

    private func label(_ choice: Int?) -> String {
        guard let estimate = settings.estimate(context: choice, slots: settings.slots) else { return "Auto" }
        let size = ContextPreference.formatTokens(estimate.tokens)
        return "\(choice == nil ? "Auto (\(size))" : size) · \(settings.cost(estimate.mib))"
    }

    @ViewBuilder private var choices: some View {
        Button(label(nil)) { apply(nil) }
        ForEach(SplashContextPreference.options, id: \.self) { choice in
            Button(label(choice)) { apply(choice) }
        }
    }

    var body: some View {
        if let chip {
            SettingsChipMenu(title: chip, help: "Choose Splash context; changes may restart the model") { choices }
                .disabled(settings.budgetGiB == nil)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Splash context window").font(.callout)
                    Spacer()
                    Menu {
                        choices
                    } label: { Text(verbatim: label(settings.context)) }
                        .accessibilityLabel("Splash context window")
                        .frame(maxWidth: 190, alignment: .trailing)
                        .disabled(settings.budgetGiB == nil)
                }
                if let budgetGiB = settings.budgetGiB {
                    if !settings.fits(settings.profile.reservedMiB) {
                        Text("Saved context exceeds the \(SizeText.gib(budgetGiB)) budget. Choose a smaller window before starting.")
                            .foregroundStyle(.orange)
                    } else {
                        Text("Reservation per window · \(SizeText.gib(budgetGiB)) model memory budget")
                    }
                } else { Text(verbatim: settings.budgetMessage) }
                if !feedback.isEmpty { Text(verbatim: feedback) }
            }.font(.caption).foregroundStyle(.secondary).controlSize(.small).padding(.vertical, 9)
        }
    }
}

private struct SplashSlotsEditor: View {
    let model: PanelModel, controlRoot: URL, settings: SplashSettings
    let applySettingsRestart: (String) -> Void, saved: () -> Void
    @Binding var feedback: String

    private func apply(_ choice: Int?) {
        guard choice != settings.slots else { return }
        do {
            try ParallelSlotsPreference.write(choice, id: model.id, controlRoot: controlRoot, splash: true)
            // Restart only onto a profile that still fits the budget.
            let target = settings.estimate(context: settings.context, slots: choice)
            let registered = PanelModel.registered(model.state) && target.map { settings.fits($0.mib) } == true
            feedback = registered ? "Applying and restarting…" : "Saved for next start."
            ModelActivity.shared.record("Saved Splash parallel slots.", model: model.name)
            saved()
            if registered { applySettingsRestart(model.id) }
        } catch {
            feedback = error.localizedDescription
            ModelActivity.shared.record("Could not save Splash parallel slots.", model: model.name, error: true)
        }
    }

    private func label(_ choice: Int?) -> String {
        let estimate = settings.estimate(context: settings.context, slots: choice)
        guard let lanes = choice ?? estimate?.lanes else { return "Auto" }
        let title = (choice == nil ? "Auto · " : "") + "\(lanes) \(lanes == 1 ? "slot" : "slots")"
        guard let estimate else { return title }
        return "\(title) · \(settings.cost(estimate.mib))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Parallel slots").font(.callout)
                Spacer()
                Menu {
                    Button(label(nil)) { apply(nil) }
                    ForEach(ParallelSlotsPreference.options, id: \.self) { choice in Button(label(choice)) { apply(choice) } }
                } label: { Text(verbatim: label(settings.slots)) }
                    .accessibilityLabel("Splash parallel slots")
                    .frame(maxWidth: 190, alignment: .trailing)
            }
            Text("Auto rotates up to \(SplashContextPreference.rotationResidents) streams in groups of \(SplashContextPreference.rotationLanes), or runs \(ParallelSlotsPreference.splashDefault) at a time when memory is tight. Fixed counts never rotate.")
                .font(.caption).foregroundStyle(.secondary)
        }.controlSize(.small).padding(.vertical, 9)
            .help("Each stream can use the full context window. Running more requests together can slow individual replies. Each additional stream reserves \(SplashContextPreference.additionalLaneMiB) MiB, including those waiting for their turn in the rotation.")
    }
}

private struct ModelRuntimeEditors: View {
    private final class Preview: ObservableObject {
        @Published var info: ModelContextInfo?
        @Published var activeParallel = 1
        @Published var message = "Checking context estimate…"
        @Published var canResetContext = false
    }
    @StateObject private var preview = Preview()
    let model: PanelModel, allModels: [PanelModel], controlRoot: URL
    let applySettingsRestart: (String) -> Void
    let verified: Bool, saved: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let info = preview.info {
                ModelContextEditor(model: model, controlRoot: controlRoot, applyContextRestart: applySettingsRestart,
                                   info: info, parallel: preview.activeParallel, saved: saved)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.left.and.right.text.vertical").frame(width: 20).foregroundStyle(.secondary)
                    Text(verbatim: preview.message).font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 9)
                if preview.canResetContext {
                    Button("Use automatic context for next start") {
                        do {
                            try ContextPreference.write(.auto, id: model.id, controlRoot: controlRoot)
                            saved()
                            if PanelModel.registered(model.state) { applySettingsRestart(model.id) }
                        } catch { preview.message = error.localizedDescription }
                    }.controlSize(.small)
                }
            }
            if !model.isMLX {
                Divider().padding(.leading, 28)
                ModelPerformanceEditor(model: model, allModels: allModels, controlRoot: controlRoot,
                                       applySettingsRestart: applySettingsRestart,
                                       adjustable: preview.info?.allowsOverrides,
                                       onParallelChange: { preview.activeParallel = $0 }, saved: saved)
            }
        }.task(id: verified) {
            preview.info = nil
            preview.canResetContext = false
            preview.message = "Checking context estimate…"
            let id = model.id
            guard verified else {
                preview.message = "Context estimate unavailable."
                preview.canResetContext = ContextPreference.read(id: id, controlRoot: controlRoot) != .auto
                return
            }
            let (ok, text) = await Task.detached(priority: .utility) {
                control("context-info", LocalModel(id: id, name: id, logPath: ""))
            }.value
            guard !Task.isCancelled else { return }
            preview.activeParallel = model.isMLX ? 1 : ParallelSlotsPreference.read(id: id, controlRoot: controlRoot)
            preview.info = ok ? ModelContextInfo.parse(text) : nil
            preview.canResetContext = preview.info == nil && ContextPreference.read(id: id, controlRoot: controlRoot) != .auto
            preview.message = text.hasPrefix("blocked ") ? String(text.dropFirst(8)) : "Context estimate unavailable."
        }
    }
}

private struct ModelPerformanceEditor: View {
    private final class Draft: ObservableObject {
        @Published var savedParallel = 1
        @Published var parallel = 1
        @Published var savedSlotCache = false
        @Published var slotCache = false
        @Published var savedDraft = ""
        @Published var draftID = ""
        @Published var savedSpec: SpeculativePreference = .auto
        @Published var spec: SpeculativePreference = .auto
        @Published var candidateSizes: [String: Int64] = [:]
        @Published var feedback = ""
    }
    @StateObject private var draft = Draft()
    let model: PanelModel
    let allModels: [PanelModel]
    let controlRoot: URL
    let applySettingsRestart: (String) -> Void
    let adjustable: Bool?
    let onParallelChange: (Int) -> Void
    let saved: () -> Void

    private var draftCandidates: [PanelModel] {
        allModels
            .filter { $0.id != model.id && !$0.needsSetup && !$0.isMLX && ($0.id == "qwen" || $0.id.hasPrefix("hub-")) }
            .sorted { a, b in
                if a.isDraftHelper != b.isDraftHelper { return a.isDraftHelper }
                let sa = draft.candidateSizes[a.id] ?? Int64.max
                let sb = draft.candidateSizes[b.id] ?? Int64.max
                return sa != sb ? sa < sb : a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
    }

    private func load() {
        draft.savedParallel = ParallelSlotsPreference.read(id: model.id, controlRoot: controlRoot)
        draft.parallel = draft.savedParallel
        onParallelChange(draft.parallel)
        draft.savedSlotCache = SlotCachePreference.read(id: model.id, controlRoot: controlRoot)
        draft.slotCache = draft.savedSlotCache
        draft.savedDraft = DraftModelPreference.read(id: model.id, controlRoot: controlRoot) ?? ""
        draft.draftID = draft.savedDraft
        draft.savedSpec = SpeculativePreference.read(id: model.id, controlRoot: controlRoot)
        draft.spec = draft.savedSpec
        draft.feedback = ""
    }

    private func apply(parallel: Int? = nil, slotCache: Bool? = nil, draftID: String? = nil, spec: SpeculativePreference? = nil) {
        let nextParallel = parallel ?? draft.savedParallel
        let nextSlotCache = slotCache ?? draft.savedSlotCache
        let nextDraft = draftID ?? draft.savedDraft
        let nextSpec = spec ?? draft.savedSpec
        guard nextParallel != draft.savedParallel || nextSlotCache != draft.savedSlotCache ||
              nextDraft != draft.savedDraft || nextSpec != draft.savedSpec else { return }
        do {
            if nextParallel != draft.savedParallel {
                try ParallelSlotsPreference.write(nextParallel, id: model.id, controlRoot: controlRoot)
                draft.savedParallel = nextParallel
                draft.parallel = nextParallel
                onParallelChange(nextParallel)
            }
            if nextSlotCache != draft.savedSlotCache {
                try SlotCachePreference.write(nextSlotCache, id: model.id, controlRoot: controlRoot)
                draft.savedSlotCache = nextSlotCache
                draft.slotCache = nextSlotCache
            }
            if nextDraft != draft.savedDraft {
                try DraftModelPreference.write(nextDraft.isEmpty ? nil : nextDraft, id: model.id, controlRoot: controlRoot)
                draft.savedDraft = nextDraft
                draft.draftID = nextDraft
            }
            if nextSpec != draft.savedSpec {
                try SpeculativePreference.write(nextSpec, id: model.id, controlRoot: controlRoot)
                draft.savedSpec = nextSpec
                draft.spec = nextSpec
            }
            let registered = PanelModel.registered(model.state)
            draft.feedback = registered ? "Applying and restarting…" : "Saved for next start."
            ModelActivity.shared.record("Saved performance settings.", model: model.name)
            saved()
            if registered { applySettingsRestart(model.id) }
        } catch {
            draft.feedback = error.localizedDescription
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up").frame(width: 20).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Parallel slots").font(.callout)
                    Text("Concurrent requests sharing the KV pool").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if adjustable == true {
                    Picker("Parallel slots", selection: Binding(
                        get: { draft.parallel },
                        set: { apply(parallel: $0) }
                    )) {
                        ForEach(ParallelSlotsPreference.options, id: \.self) { n in
                            Text("\(n)").tag(n)
                        }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 108)
                } else { Text(adjustable == false ? "1 (fixed)" : "Not verified").font(.caption).foregroundStyle(.secondary) }
            }.padding(.vertical, 9)
            Divider().padding(.leading, 28)
            Toggle(isOn: Binding(
                get: { draft.slotCache },
                set: { apply(slotCache: $0) }
            )) {
                HStack(spacing: 8) {
                    Image(systemName: "memorychip").frame(width: 20).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Warm KV cache across sleep").font(.callout)
                        Text("Retains prompt cache on disk while idle").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.toggleStyle(SettingsToggleStyle())
                .disabled(Bundle.main.url(forResource: "llama-idle-cache", withExtension: nil) == nil)
                .help("With the patched runtime, cached prompts stay in private temporary files during idle sleep. Stopping the worker discards them.")
                .padding(.vertical, 9)
            if !draftCandidates.isEmpty || !draft.savedDraft.isEmpty {
                Divider().padding(.leading, 28)
                HStack(spacing: 8) {
                    Image(systemName: "hare").frame(width: 20).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Draft model").font(.callout)
                        Text("Speculative decoding accelerator").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Picker("Draft model", selection: Binding(
                        get: { draft.draftID },
                        set: { apply(draftID: $0) }
                    )) {
                        Text("Off").tag("")
                        if !draft.savedDraft.isEmpty && !draftCandidates.contains(where: { $0.id == draft.savedDraft }) {
                            Text("Unavailable draft").tag(draft.savedDraft)
                        }
                        ForEach(draftCandidates) { candidate in
                            let quantSuffix = candidate.quantTag.map { " · \($0)" } ?? ""
                            let sizeSuffix = draft.candidateSizes[candidate.id].map { " · \(SizeText.bytes($0))" } ?? ""
                            Text(verbatim: candidate.name + quantSuffix + sizeSuffix).tag(candidate.id)
                        }
                    }.labelsHidden().frame(maxWidth: 190, alignment: .trailing)
                }.padding(.vertical, 9)
            }
            Divider().padding(.leading, 28)
            HStack(spacing: 8) {
                Image(systemName: "bolt.horizontal").frame(width: 20).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Speculative decoding").font(.callout)
                    Text("Auto uses a compatible mode when available").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Picker("Speculative decoding", selection: Binding(
                    get: { draft.spec },
                    set: { apply(spec: $0) }
                )) {
                    ForEach(SpeculativePreference.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }.labelsHidden().frame(maxWidth: 190, alignment: .trailing)
            }.padding(.vertical, 9)
            if draft.savedParallel != 1 || !draft.savedSlotCache || !draft.savedDraft.isEmpty || draft.savedSpec != .auto {
                Button("Use performance defaults") {
                    apply(parallel: 1, slotCache: true, draftID: "", spec: .auto)
                }.controlSize(.small).padding(.bottom, 6)
            }
            if !draft.feedback.isEmpty {
                Text(draft.feedback).font(.caption).foregroundStyle(.secondary).padding(.leading, 28).padding(.bottom, 8)
            }
        }.controlSize(.small)
            .onAppear(perform: load)
            .onChange(of: model.id) { _, _ in load() }
            .onChange(of: model.workerPID) { _, _ in
                if draft.feedback == "Applying and restarting…" { draft.feedback = "" }
            }
            .task(id: allModels.map(\.id)) {
                let candidates = allModels.filter { $0.id != model.id && !$0.needsSetup && !$0.isMLX && ($0.id == "qwen" || $0.id.hasPrefix("hub-")) }
                    .map { ($0.id, $0.weightsPath, $0.sourceRoot) }
                let sizes = await Task.detached(priority: .utility) {
                    var map = [String: Int64]()
                    for (id, path, root) in candidates {
                        if let bytes = Hub.diskSizeBytes(for: id, weightsPath: path, sourceRoot: root) { map[id] = bytes }
                    }
                    return map
                }.value
                if !Task.isCancelled { draft.candidateSizes = sizes }
            }
    }
}

private struct ClientSnippetView: View {
    private final class State: ObservableObject {
        @Published var selected: ClientSnippet = .omp
        @Published var copied = false
    }
    @StateObject private var state = State()
    @ObservedObject private var router = LocalModelRouter.shared
    let model: PanelModel

    var body: some View {
        let worker = LocalModelRouter.Worker(id: model.id, port: model.port, pid: model.workerPID)
        let snippet = model.endpointVerified ? router.snippet(for: worker, client: state.selected) : nil
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("Client", selection: $state.selected) {
                    ForEach(ClientSnippet.allCases) { kind in Text(kind.rawValue).tag(kind) }
                }.labelsHidden().pickerStyle(.menu).frame(maxWidth: 160, alignment: .leading)
                Spacer(minLength: 4)
                Button {
                    guard let snippet, snippet == router.snippet(for: worker, client: state.selected) else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(snippet, forType: .string)
                    state.copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        state.copied = false
                    }
                } label: {
                    Label(state.copied ? "Copied" : "Copy", systemImage: state.copied ? "checkmark" : "doc.on.doc")
                }.controlSize(.small).disabled(snippet == nil)
            }
            if let snippet {
                Text(verbatim: snippet).font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8).codeWellSurface()
            } else {
                Text("Client configuration requires a verified running endpoint and its reported context size.").font(.caption)
            }
        }
    }
}

private struct ModelContextEditor: View {
    private final class Draft: ObservableObject {
        @Published var saved: ContextPreference = .auto
        @Published var selectedTokens: Int = 0 // 0 = auto
        @Published var kvCache: KVCacheQuantization = .q8
        @Published var customK: String?
        @Published var feedback = ""
    }
    @StateObject private var draft = Draft()
    let model: PanelModel
    let controlRoot: URL
    let applyContextRestart: (String) -> Void
    let info: ModelContextInfo, parallel: Int
    let saved: () -> Void
    var chip: String? = nil

    private var proposed: ContextPreference {
        if let tokens = customTokens { return .fixed(tokens: tokens, kv: draft.kvCache) }
        return draft.selectedTokens == 0 ? .auto : .fixed(tokens: draft.selectedTokens, kv: draft.kvCache)
    }

    private var customTokens: Int? {
        guard let text = draft.customK, let k = Int(text), k >= ContextPreference.minTokens / 1024,
              k <= info.maxSelectableTokens / 1024 else { return nil }
        return k * 1024
    }

    private var options: [Int] {
        let nativeK = min(info.trainedContext, info.maxSelectableTokens) / 1024
        let maxK = info.maxSelectableTokens / 1024
        var list = ContextPreference.presets.filter { $0 <= info.maxSelectableTokens }
        for k in [nativeK, maxK] where k >= ContextPreference.minTokens / 1024 && !list.contains(k * 1024) {
            list.append(k * 1024)
        }
        if draft.selectedTokens > 0 && !list.contains(draft.selectedTokens) { list.append(draft.selectedTokens) }
        return list.sorted()
    }

    private func load() {
        let current = ContextPreference.read(id: model.id, controlRoot: controlRoot)
        draft.saved = current
        draft.customK = nil
        switch current {
        case .auto:
            draft.selectedTokens = 0
            draft.kvCache = info.effectiveCache(for: .auto)
        case let .fixed(tokens, kv):
            draft.selectedTokens = tokens
            draft.kvCache = kv
        }
        draft.feedback = ""
    }

    private func apply(tokens: Int, kv: KVCacheQuantization) {
        let next: ContextPreference = tokens == 0 ? .auto : .fixed(tokens: tokens, kv: kv)
        guard next != draft.saved else { return }
        do {
            try ContextPreference.write(next, id: model.id, controlRoot: controlRoot)
            draft.saved = next
            draft.selectedTokens = tokens
            draft.kvCache = tokens == 0 ? info.effectiveCache(for: .auto) : kv
            let registered = PanelModel.registered(model.state)
            draft.feedback = registered ? "Applying and restarting…" : "Saved for next start."
            ModelActivity.shared.record("Saved context window setting.", model: model.name)
            saved()
            if registered { applyContextRestart(model.id) }
        } catch {
            draft.feedback = error.localizedDescription
            ModelActivity.shared.record("Could not save context window setting.", model: model.name, error: true)
        }
    }

    private func optionTitle(_ tokens: Int) -> String {
        let label = ContextPreference.formatTokens(tokens)
        if tokens > info.maxSelectableTokens { return "\(label) (capped)" }
        return info.isExtended(tokens) && !model.isMLX ? "\(label) (extended · YaRN)" : label
    }

    var body: some View {
        Group {
        if let chip {
            SettingsChipMenu(title: chip, help: "Choose context window; changing it restarts a running model") {
                Picker("Context window", selection: Binding(get: { draft.selectedTokens }, set: {
                    apply(tokens: $0, kv: $0 == 0 ? info.effectiveCache(for: .auto) : draft.kvCache)
                })) {
                    Text("Auto (\(ContextPreference.formatTokens(info.estimate(for: .auto, parallel: parallel).tokens)))").tag(0)
                    ForEach(options, id: \.self) { tokens in
                        Text(optionTitle(tokens)).tag(tokens)
                    }
                }.pickerStyle(.inline)
            }
        } else {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.left.and.right.text.vertical").frame(width: 20).foregroundStyle(.secondary)
                Text("Context window").font(.callout)
                Spacer(minLength: 8)
                if info.allowsOverrides {
                    Picker("Context window", selection: Binding(
                        get: { draft.customK == nil ? draft.selectedTokens : -1 },
                        set: { tokens in
                            if tokens == -1 {
                                draft.customK = String((draft.selectedTokens == 0 ? info.estimate(for: .auto, parallel: parallel).tokens : draft.selectedTokens) / 1024)
                                return
                            }
                            draft.customK = nil
                            let kv = tokens == 0 ? info.effectiveCache(for: .auto) : draft.kvCache
                            apply(tokens: tokens, kv: kv)
                        }
                    )) {
                        Text("Auto (\(ContextPreference.formatTokens(info.estimate(for: .auto, parallel: parallel).tokens)))").tag(0)
                        ForEach(options, id: \.self) { tokens in
                            Text(optionTitle(tokens)).tag(tokens)
                        }
                        if info.maxSelectableTokens >= ContextPreference.minTokens { Text("Custom…").tag(-1) }
                    }.labelsHidden().frame(maxWidth: 200, alignment: .trailing)
                } else { Text("\(ContextPreference.formatTokens(info.defaultTokens)) (fixed)").font(.caption).foregroundStyle(.secondary) }
            }
            if draft.customK != nil {
                HStack {
                    TextField("Context (Ki tokens)", text: Binding(get: { draft.customK ?? "" }, set: { draft.customK = $0 }))
                        .textFieldStyle(.roundedBorder)
                    Text("× 1,024 tokens").font(.caption)
                    Button("Set window") {
                        guard let tokens = customTokens else { return }
                        draft.customK = nil
                        apply(tokens: tokens, kv: draft.kvCache)
                    }.disabled(customTokens == nil)
                }.padding(.leading, 28)
            }
            Group {
                let est = info.estimate(for: proposed, parallel: parallel)
                let ratio = info.budgetGiB > 0 ? est.totalGiB / info.budgetGiB : 0
                VStack(alignment: .leading, spacing: 4) {
                    MeterBar(fraction: ratio, tint: est.fitsBudget ? .accentColor : .orange, height: 4.5)
                    HStack(spacing: 6) {
                        Text(String(format: "~%.1f / %.1f GiB budget", est.totalGiB, info.budgetGiB))
                            .font(.caption).monospacedDigit()
                            .foregroundStyle(est.fitsBudget ? Color.secondary : Color.orange)
                        Spacer(minLength: 4)
                        if est.kvDeltaGiB > 0.05 {
                            Text(String(format: "+%.1f GiB KV", est.kvDeltaGiB))
                                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        } else {
                            Text("Native \(ContextPreference.formatTokens(info.trainedContext))")
                                .font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                }.padding(.leading, 28)
                if info.allowsOverrides && info.supportsQuantizedKV && draft.selectedTokens > 0 {
                    HStack(spacing: 8) {
                        Text("KV cache").font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Picker("KV cache", selection: Binding(
                            get: { draft.kvCache },
                            set: { kv in apply(tokens: draft.selectedTokens, kv: kv) }
                        )) {
                            ForEach(KVCacheQuantization.allCases, id: \.self) { mode in
                                Text(mode.shortLabel).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                        .frame(maxWidth: 168)
                    }
                    .padding(.leading, 28)
                    .help("F16 keeps full precision; Q8 roughly halves context memory; Q4 cuts context memory by ~70% for tight RAM budgets.")
                }
                if !model.isMLX, let yarn = info.yarnExtension(for: est.tokens) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange).padding(.top, 1.5)
                        Text("Exceeds native \(ContextPreference.formatTokens(yarn.origCtx)) context; uses \(yarn.scale)× YaRN scaling. Experimental — quality may degrade at long range.")
                            .font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.orange.opacity(0.24), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                    .padding(.leading, 28)
                }
            }
            if !draft.feedback.isEmpty {
                Text(draft.feedback).font(.caption).foregroundStyle(.secondary).padding(.leading, 28)
            }
        }.controlSize(.small).padding(.vertical, 9)
        }
        }
            .onAppear(perform: load)
            .onChange(of: model.id) { _, _ in load() }
            .onChange(of: model.workerPID) { _, _ in
                if draft.feedback == "Applying and restarting…" { draft.feedback = "" }
            }
    }
}

private struct ModelReasoningEditor: View {
    private final class Draft: ObservableObject {
        @Published var saved: ReasoningBudget = .runtimeDefault
        @Published var selected: ReasoningBudget = .runtimeDefault
        @Published var feedback = ""
    }
    @StateObject private var draft = Draft()
    let model: PanelModel
    let controlRoot: URL
    let applySettingsRestart: (String) -> Void
    let saved: () -> Void

    private func load() {
        let current = ReasoningBudget.read(id: model.id, controlRoot: controlRoot)
        draft.saved = current
        draft.selected = current
        draft.feedback = ""
    }

    private func apply(_ next: ReasoningBudget) {
        guard next != draft.saved else { return }
        do {
            try ReasoningBudget.write(next, id: model.id, controlRoot: controlRoot)
            draft.saved = next
            draft.selected = next
            let registered = PanelModel.registered(model.state)
            draft.feedback = registered ? "Applying and restarting…" : "Saved for next start."
            ModelActivity.shared.record("Saved thinking budget setting.", model: model.name)
            saved()
            if registered { applySettingsRestart(model.id) }
        } catch {
            draft.feedback = error.localizedDescription
            ModelActivity.shared.record("Could not save thinking budget setting.", model: model.name, error: true)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "brain").frame(width: 20).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Thinking budget").font(.callout)
                    Text("Caps reasoning tokens per reply").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Picker("Thinking budget", selection: Binding(
                    get: { draft.selected },
                    set: { apply($0) }
                )) {
                    let options = ReasoningBudget.allOptions
                    ForEach(options.contains(draft.saved) ? options : options + [draft.saved], id: \.self) { option in
                        Text(option.label).tag(option)
                    }
                }.labelsHidden().frame(maxWidth: 160, alignment: .trailing)
            }
            if !draft.feedback.isEmpty {
                Text(draft.feedback).font(.caption).foregroundStyle(.secondary).padding(.leading, 28)
            }
        }.controlSize(.small).padding(.vertical, 9)
            .onAppear(perform: load)
            .onChange(of: model.id) { _, _ in load() }
            .onChange(of: model.workerPID) { _, _ in
                if draft.feedback == "Applying and restarting…" { draft.feedback = "" }
            }
    }
}

private struct ModelSamplingEditor: View {
    private final class Draft: ObservableObject {
        @Published var saved: SamplingPreset?
        @Published var selected: SamplingPreset?
        @Published var feedback = ""
    }
    @StateObject private var draft = Draft()
    let model: PanelModel
    let controlRoot: URL
    let applySettingsRestart: (String) -> Void
    let saved: () -> Void

    private func load() {
        let current = SamplingPreset.override(id: model.id, controlRoot: controlRoot)
        draft.saved = current
        draft.selected = current
        draft.feedback = ""
    }

    private func apply(_ next: SamplingPreset?) {
        guard next != draft.saved else { return }
        do {
            try SamplingPreset.write(next ?? .runtimeDefault, id: model.id, controlRoot: controlRoot,
                                     explicitDefault: next != nil)
            draft.saved = next
            draft.selected = next
            let registered = PanelModel.registered(model.state)
            draft.feedback = registered ? "Applying and restarting…" : "Saved for next start."
            ModelActivity.shared.record("Saved sampling preset (\(next?.label ?? "Automatic")).", model: model.name)
            saved()
            if registered { applySettingsRestart(model.id) }
        } catch {
            draft.feedback = error.localizedDescription
            ModelActivity.shared.record("Could not save sampling preset.", model: model.name, error: true)
        }
    }

    var body: some View {
        let options: [SamplingPreset] = {
            if let current = draft.saved, case .custom = current, !SamplingPreset.presets.contains(current) {
                return SamplingPreset.presets + [current]
            }
            return SamplingPreset.presets.filter { $0 != .runtimeDefault || draft.saved == .runtimeDefault }
        }()
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "dial.medium").frame(width: 20).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Sampling preset").font(.callout)
                    Text(draft.selected?.summary ?? "Model and runtime defaults")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Picker("Sampling preset", selection: Binding(
                    get: { draft.selected },
                    set: { apply($0) }
                )) {
                    Text("Automatic (model defaults)").tag(nil as SamplingPreset?)
                    ForEach(options, id: \.self) { option in
                        Text(option.label).tag(Optional(option))
                    }
                }.labelsHidden().frame(maxWidth: 185, alignment: .trailing)
            }
            if !draft.feedback.isEmpty {
                Text(draft.feedback).font(.caption).foregroundStyle(.secondary).padding(.leading, 28)
            }
        }.controlSize(.small).padding(.vertical, 9)
            .onAppear(perform: load)
            .onChange(of: model.id) { _, _ in load() }
            .onChange(of: model.workerPID) { _, _ in
                if draft.feedback == "Applying and restarting…" { draft.feedback = "" }
            }
    }
}
