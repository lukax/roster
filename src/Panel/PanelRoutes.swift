import SwiftUI
import ServiceManagement

// App-owned destinations belong here, not in new windows or browser tabs.
enum PanelRoute: Equatable {
    case dashboard, settings, workspace, catalog, repair, activity, history, quickAsk
    case modelSettings(String)
    case chat(id: String, name: String, port: Int)
    case log(name: String, url: URL)
    var title: String {
        switch self {
        case .dashboard: return "Roster"
        case .settings: return "App Settings"
        case .modelSettings: return "Model Controls"
        case .workspace: return "Workspace"
        case .catalog: return "Add model"
        case .repair: return "Repair assistant"
        case .activity: return "Model activity"
        case .history: return "Chat history"
        case .quickAsk: return "Quick Ask"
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
    @StateObject private var measurement = BenchmarkMeasurement()
    let focusLocalServices: Bool
    let catalog: CatalogModel, workspace: ChatSession?, localChat: ChatSession?, historyChat: ChatSession?
    let settingsOrigin: ChatSession.Mode?
    let settings: () -> SettingsStatus, changed: () -> Void
    let notice: PanelNotice?, banner: String?, back: () -> Void, confirm: () -> Void
    let expanded: Bool, size: CGSize
    let capsDirectory: URL
    let capsRestart: (String) -> Void
    var applySettingsRestart: (String) -> Void = { _ in }
    let switchForBenchmark: @MainActor (PanelModel, Bool) async throws -> PanelModel
    let toggleSize: () -> Void, resize: (CGSize) -> Void, resizeCommit: () -> Void
    let presentFilePanel: PresentFilePanel
    let webLocation: (ChatSession) async throws -> URL, webFailure: (String) -> Void
    let shareFolder: (String, String) -> Void
    let openActivity: () -> Void
    let openHistory: () -> Void
    let computerUse: ComputerUse?, focusComputerUse: Bool
    let openComputerUse: (String) -> Void
    let quickAsk: QuickAskDraft, quickModel: PanelModel?
    let openQuickAsk: () -> Void, quickCommand: (QuickAskView.Command) -> Void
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
                attention("\(model.name): \(model.caption)", action: "Model Controls") {
                    dashboard.act(.modelSettings(model.id))
                }
            } else if dashboard.models.allSatisfy(\.needsSetup) {
                attention("Install or import a model to start chatting", action: "Add model") {
                    dashboard.act(.addModel)
                }
            } else if let model = dashboard.models.first(where: { $0.needsSetup && $0.id.hasPrefix("hub-") }) {
                attention("\(model.name): model files are unavailable", action: "Model Controls") {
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
        case .quickAsk: return "quick-ask"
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
                        if !compactHeader { Text(verbatim: model.chatReadiness) }
                    }
                    // With an open chat the status chip is its one action menu; otherwise it only reports.
                    if let chat = headerChat {
                        Menu { chatActions(chat) } label: {
                            HStack(spacing: 4) {
                                status
                                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                            }
                            .modelPill(interactive: true).hoverSurface(cornerRadius: 12)
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .help("\(model.caption) · Chat and model actions")
                        .accessibilityLabel("Chat status: \(model.chatReadiness). Chat and model actions")
                    } else if !compactHeader {
                        status.modelPill()
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Chat status: \(model.chatReadiness)")
                            .help(model.caption)
                    }
                }
                Spacer()
                if notice == nil, let model = chatModel {
                    Button { dashboard.act(.modelSettings(model.id)) } label: { Image(systemName: "slider.horizontal.3") }
                        .frame(width: 26, height: 24).contentShape(Rectangle())
                        .hoverSurface(cornerRadius: 6)
                        .help("Model Controls").accessibilityLabel("Model Controls for \(model.name)")
                }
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
                case .dashboard: library
                case .quickAsk: QuickAskView(draft: quickAsk, model: quickModel, perform: quickCommand)
                case .modelSettings(let id):
                    if let i = dashboard.models.firstIndex(where: { $0.id == id }) {
                        let model = dashboard.models[i]
                        ModelBackendSettings(model: model, controlRoot: capsDirectory.deletingLastPathComponent(),
                                             restartModel: applySettingsRestart, changed: changed, optimize: optimizer(model),
                                             comparing: measurement.comparing && measurement.isRunning(for: model)) { preview, editor in
                            ScrollViewReader { scroll in
                                modelSettings(model, index: i, preview: preview, backendEditor: editor, scroll: scroll)
                                    .task(id: preview.loading) {
                                        if focusComputerUse && !preview.loading && preview.revision == 0 {
                                            scroll.scrollTo("tools", anchor: .top)
                                        }
                                    }
                            }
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
                case .workspace: if let workspace { nativeChat(workspace) }
                case .catalog:
                    let recommendations = RecommendedModels(setup: guide.setup, catalog: catalog, installed: dashboard.models,
                        settings: guide.settings, review: { dashboard.act(.modelSettings($0)) },
                        openChat: { dashboard.act(.selectChat($0)) }) { repo, file in
                        catalog.select(repo); catalog.filter = file
                    }
                    CatalogBrowser(model: catalog, budget: { recommendations.budgetGiB }, recommendations: recommendations)
                        .disabled(!ToolInventory.shared.healthy || ToolInventory.shared.checking)
                case .chat(let id, _, _):
                    if let localChat { nativeChat(localChat) }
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
            if route != .activity && route != .history && route != .quickAsk && headerChat == nil {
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
        .onChange(of: measurement.modelID.flatMap { id in dashboard.models.first { $0.id == id }?.workerPID }) { _, pid in
            if pid != measurement.workerPID && !measurement.comparing { measurement.reset() }
        }
        .onDisappear { measurement.reset() }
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

    private func modelSettings(_ model: PanelModel, index: Int, preview: ModelLaunchPreview, backendEditor: SplashBackendEditor?,
                               scroll: ScrollViewProxy) -> some View {
        let controlRoot = capsDirectory.deletingLastPathComponent()
        let registered = PanelModel.registered(model.state)
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                let titleBlock = VStack(alignment: .leading, spacing: 4) {
                    ModelAliasEditor(model: model, changed: changed)
                    FlowLayout(spacing: 6) {
                        if model.canRequestStart && !dashboard.busy {
                            StoppedStartBadge(name: model.name) { dashboard.act(.confirmStart(model.id)) }
                        } else if model.endpointVerified {
                            Menu {
                                Button("Chat") { dashboard.act(.chat(index)) }
                                Button("Restart…") { dashboard.act(.restart(model.id)) }
                                    .disabled(model.needsSetup)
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
                            .help("Chat with, restart or stop \(model.name)")
                        } else if !model.isStarting {
                            HStack(spacing: 4) {
                                StatusDot(color: model.tint, size: 6)
                                Text(model.running && model.port > 0 ? "Serving · :\(String(model.port))" : model.running ? "Serving" : model.stopped ? "Stopped" : model.caption)
                                    .lineLimit(1).truncationMode(.tail)
                            }
                            .modelPill().help(model.caption)
                        }
                        ModelSizeBadge(model: model).help("Total weight size on disk for this model.")
                        modelChips(model, preview: preview, backendEditor: backendEditor, showControls: false)
                    }
                    benchmarkError(model)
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
                PanelSection("Inference", symbol: "cpu", trailing: {
                    if !model.needsSetup && !model.isDraftHelper {
                        if model.endpointVerified {
                            Text("Changes restart the model").font(.caption).foregroundStyle(.secondary)
                        }
                        Button { preview.refresh() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless).controlSize(.small).disabled(preview.loading)
                            .accessibilityLabel("Refresh inference settings").help("Recheck this model and its saved settings")
                    }
                }) {
                    VStack(alignment: .leading, spacing: 0) {
                        ModelInferenceSettings(model: model, allModels: dashboard.models, controlRoot: controlRoot,
                                               preview: preview, act: dashboard.act, backendEditor: backendEditor,
                                               applySettingsRestart: applySettingsRestart, busy: dashboard.busy || measurement.isRunning(for: model))
                        if measurement.isRunning(for: model), measurement.check == .optimize, let phase = measurement.phase {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text(phase).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("Cancel") { measurement.reset() }.controlSize(.small)
                            }.padding(.vertical, 8)
                        }
                    }.settingsGroup()
                }
                if !model.isDraftHelper { toolAccess(model, scroll: scroll).id("tools") }
                PanelSection("Server", symbol: "server.rack") {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 8) {
                            Image(systemName: "server.rack").frame(width: 20).foregroundStyle(.secondary)
                            if model.endpointVerified {
                                let address = "127.0.0.1:\(model.port)/v1"
                                Button { dashboard.act(.copy(index)) } label: {
                                    ViewThatFits(in: .horizontal) {
                                        Text(verbatim: "http://\(address)").fixedSize()
                                        Text(verbatim: address).minimumScaleFactor(0.8)
                                    }
                                    .font(.callout.monospaced()).lineLimit(1)
                                    .frame(minHeight: 20).contentShape(Rectangle())
                                }.buttonStyle(.plain).help("Copy http://\(address)").accessibilityHint("Copy API URL")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                Text(model.stopped ? "Server stopped" : "No verified endpoint")
                                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            if model.stopped && model.decision == "blocked" {
                                serverAction("Why can’t this model start?", "exclamationmark.triangle") { dashboard.act(.explain(index)) }
                            } else if registered && !model.needsSetup {
                                Button("Restart") { dashboard.act(.restart(model.id)) }
                                    .fixedSize().disabled(dashboard.busy).help("Restart this model")
                            }
                            Toggle("Server", isOn: Binding(
                                get: { model.endpointVerified },
                                set: { start in
                                    dashboard.act(start ? .confirmStart(model.id) : .stop(model.id))
                                }
                            ))
                            .labelsHidden().toggleStyle(.switch).fixedSize()
                            .disabled(dashboard.busy || (!model.endpointVerified && !model.canRequestStart))
                            .help(model.endpointVerified ? "Stop this model’s server" : "Start this model’s server")
                        }.controlSize(.small).frame(minHeight: 36).settingsRowHover()
                        Divider().padding(.leading, 28)
                        ModelPortEditor(model: model, compact: width < 390) { dashboard.act(.setPort(model.id, $0)) }
                            .disabled(dashboard.busy || model.needsSetup || (!model.stopped && !registered))
                        if model.running {
                            ModelTelemetryRow(name: nil, port: model.port).id(model.workerPID)
                            if let warning = model.healthWarning {
                                Label(warning, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, 8).padding(.vertical, 5)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    .padding(.leading, 28).padding(.bottom, 9)
                            }
                        }
                        if model.endpointVerified || model.benchmark != nil {
                            Divider().padding(.leading, 28)
                            ModelBenchmarkRow(model: model, allModels: dashboard.models, measurement: measurement,
                                              run: { measure(model, check: .full) }).disabled(dashboard.busy)
                                .id("\(model.id)-\(model.workerPID)")
                        }
                    }.settingsGroup()
                }
                PanelSection("Configuration", symbol: "wrench.and.screwdriver") {
                    VStack(alignment: .leading, spacing: 0) {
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
                        ServiceRow("Connect clients", status: "Claude Code, Codex, omp, OpenCode", icon: "terminal") {
                            ClientSnippetView(model: model)
                        }
                        Divider().padding(.leading, 28)
                        ServiceRow("Advanced", status: "API capabilities", icon: "slider.horizontal.3") {
                            if model.endpointVerified { ReportedCapabilities(port: model.port, workerPID: model.workerPID) }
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

    private func nativeChat(_ chat: ChatSession) -> some View {
        NativeChatView(chat: chat, presentFilePanel: presentFilePanel, modelChips: chatModel.map { quickModelPills($0, showControls: true) }) {
            dashboard.act(.setTool(chat.modelID, $0, $1))
        }
    }

    private func toolAccess(_ model: PanelModel, scroll: ScrollViewProxy) -> some View {
        let access = WorkspaceFolder.accessEnabled
        let current = settingsOrigin == .workspace && workspace?.modelID == model.id ? workspace : nil
        let toolSupport = model.capabilities.tools != false
        let canRead = access && toolSupport && ModelToolAccess.readEnabled(model.id)
        let hasFolder = current.map { $0.folder != nil } ?? (model.sharedFolderPath != nil)
        let folderHelp = "This model’s chat template doesn’t support file tools."
        let requestHelp: String
        if !toolSupport { requestHelp = folderHelp }
        else if !canRead { requestHelp = "Turn on Read Workspace files first." }
        else if !hasFolder { requestHelp = "Choose a Workspace folder first." }
        else if !model.endpointVerified { requestHelp = "Start the model first." }
        else if current?.browsing != nil { requestHelp = "Finish choosing a Workspace folder first." }
        else {
            let scope = current == nil ? "Opens Workspace." : "Only for this Workspace session."
            requestHelp = "\(scope) Review and approve each new .txt or .md file. No overwrites or shell commands."
        }

        return PanelSection("Tools & Access", symbol: "lock.shield") {
            VStack(alignment: .leading, spacing: 0) {
                ComputerUseSettings(session: computerUse,
                                    revealTask: { scroll.scrollTo("computer-task", anchor: .top) })
                Divider().padding(.leading, 28)
                SettingsSwitchRow("Fetch public URLs", icon: "globe", isOn: Binding(
                    get: { ModelToolAccess.fetchEnabled(model.id) },
                    set: { dashboard.act(.setTool(model.id, .fetch, $0)) }
                ))
                .help(toolSupport ? "Allow this model to fetch public HTTPS pages, including for /research." : "Allow /research to fetch public HTTPS pages. This model can’t call fetch_url directly.")
                Divider().padding(.leading, 28)
                let folder = model.sharedFolderPath.map { URL(fileURLWithPath: $0).lastPathComponent }
                ServiceRow("Workspace folder", status: access ? (folder ?? "Not configured") : "Off in App Settings",
                           icon: "folder.badge.gearshape") {
                    if access {
                        FolderSetting(model: model, save: { shareFolder(model.id, $0) }, revoke: { dashboard.act(.revokeFolder(model.id)) },
                                      presentFilePanel: presentFilePanel)
                        Divider()
                        SettingsSwitchRow("Read Workspace files", icon: "doc.text", isOn: Binding(
                            get: { canRead },
                            set: { dashboard.act(.setTool(model.id, .read, $0)) }
                        ), detail: toolSupport ? nil : folderHelp)
                        .disabled(!toolSupport)
                        .help(toolSupport ? "List and read files in the approved folder in Workspace only." : folderHelp)
                        Divider().padding(.leading, 28)
                        SettingsSwitchRow("Request a new file", icon: "doc.badge.plus", isOn: Binding(
                            get: { current?.allowsFileCreation == true },
                            set: { dashboard.act(.setTool(model.id, .fileRequests, $0)) }
                        ), detail: canRead && (!hasFolder || !model.endpointVerified) ? requestHelp : nil)
                        .disabled(!canRead || !hasFolder || !model.endpointVerified || current?.browsing != nil || dashboard.busy)
                        .help(requestHelp)
                    } else {
                        Text("Turn on Workspace folder access in App Settings to manage this model’s folder.")
                    }
                }
            }.settingsGroup()
        }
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
        if case .chat(_, _, let port) = route {
            Button(action: openQuickAsk) { Label("Quick Ask…", systemImage: "sparkle.magnifyingglass") }
            conversationActions(chat, port: port)
            Button { openComputerUse(chat.modelID) } label: { Label("Computer Use…", systemImage: "macwindow") }
        }
        chatModelActions(chat)
        Divider()
        Button(role: .destructive) { dashboard.act(.stop(chat.modelID)) } label: {
            Label("Stop model…", systemImage: "stop.fill")
        }.disabled(dashboard.busy)
    }

    private var library: Dashboard {
        var view = dashboard
        view.modelPills = { quickModelPills($0, showControls: false) }
        return view
    }

    @ViewBuilder private func contextChip(_ model: PanelModel, preview: ModelLaunchPreview?) -> some View {
        let controlRoot = capsDirectory.deletingLastPathComponent()
        if let ctx = model.contextTokens ?? preview?.profile?.context ?? model.plannedContextTokens {
            if let preview, let splash = preview.splash {
                SplashContextEditor(model: model, controlRoot: controlRoot, settings: splash,
                    applySettingsRestart: applySettingsRestart, saved: preview.refresh,
                    feedback: Binding(get: { preview.splashFeedback }, set: { preview.splashFeedback = $0 }),
                    chip: ctx)
                    .disabled(dashboard.busy)
            } else if let preview, preview.profile != nil, let info = preview.contextInfo, info.allowsOverrides {
                ModelContextEditor(model: model, controlRoot: controlRoot, applyContextRestart: applySettingsRestart,
                    info: info, parallel: preview.profile?.slots ?? 1, saved: preview.refresh,
                    chip: ctx).disabled(dashboard.busy)
            } else {
                Text(ContextPreference.formatTokens(ctx)).modelPill()
                    .overlay { PillTooltip(contextHelp(ctx)) }
                    .accessibilityLabel("\(contextLabel(model)): \(ContextPreference.formatTokens(ctx))")
            }
        }
    }

    private func measure(_ model: PanelModel, check: BenchmarkMeasurement.Check) {
        measurement.start(model, check: check, controlRoot: capsDirectory.deletingLastPathComponent(), saved: onBenchmark)
    }

    private func optimizer(_ model: PanelModel) -> (() -> Void)? {
        guard model.endpointVerified, !model.isDraftHelper, !model.needsSetup else { return nil }
        return {
            review(PanelNotice(title: "Optimize for this Mac?",
                               detail: "Test Splash and llama.cpp with local prompts. Switching backends restarts the model up to twice and disconnects active clients. Context size and vision support can change.",
                               button: "Optimize", action: {
                measurement.compare(model, root: capsDirectory.deletingLastPathComponent(),
                                    switchWorker: switchForBenchmark, saved: onBenchmark)
            }))
        }
    }

    @ViewBuilder private func benchmarkError(_ model: PanelModel) -> some View {
        if measurement.modelID == model.id, !measurement.error.isEmpty {
            Text(verbatim: measurement.error).font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func modelChips(_ model: PanelModel, preview: ModelLaunchPreview?,
                                         backendEditor: SplashBackendEditor?, showControls: Bool) -> some View {
        if let quant = model.quantTag {
            if let source = model.source, Hub.repositoryID(from: source.url) != nil {
                SettingsChipMenu(title: quant, label: "Quantization", help: "Browse other quantizations") {
                    Text(PanelModel.quantHelp(quant))
                    Divider()
                    Button("Browse quantizations…") { dashboard.act(.addModelURL(source.url)) }
                }.disabled(dashboard.busy)
            } else {
                Text(verbatim: quant).modelPill().help(PanelModel.quantHelp(quant))
            }
        }
        if model.isDraftHelper {
            Text("Draft").modelPill()
                .overlay { PillTooltip("Suggests tokens for a main model to verify. Pair it in the main model’s Inference settings.") }
        }
        contextChip(model, preview: preview)
        if let backendEditor, let preview {
            let title = model.endpointVerified ? (model.isSplash ? "Splash" : "llama.cpp") : preview.profile?.backend.title ?? "Backend"
            backendEditor.chip(title: title).disabled(dashboard.busy || preview.loading || measurement.phase != nil)
        } else if model.isMLX || model.isSplash || model.endpointVerified {
            Text(model.isSplash ? "Splash" : model.isMLX ? "MLX" : "llama.cpp").modelPill()
                .help("Inference backend")
        }
        if model.endpointVerified || model.benchmark != nil {
            let running = measurement.isRunning(for: model)
            Button {
                if running { measurement.reset() } else { measure(model, check: .speed) }
            } label: {
                ModelActionPill { hovered in
                    HStack(spacing: 3) {
                        Image(systemName: running ? "stop.fill" : "bolt.fill").imageScale(.small)
                        if running {
                            ZStack {
                                Text("Measuring…").hidden()
                                Text(hovered ? "Cancel" : "Measuring…")
                            }
                        } else if let result = model.benchmark {
                            Text(result.compactDecode).monospacedDigit()
                        }
                    }
                }
            }
            .buttonStyle(.plain).fixedSize()
            .disabled(!running && (dashboard.busy || measurement.phase != nil || !model.endpointVerified))
            .overlay {
                PillTooltip(running ? "Cancel benchmark" : !model.endpointVerified ? "Start the model to measure speed" :
                    (model.benchmarkHelp.map { $0 + "\nClick to measure again." } ?? "Measure output speed (tok/s)") +
                    "\nRight-click to optimize for this Mac." + (model.benchmark?.optimization.map { "\n" + $0.summary } ?? ""))
            }
            .accessibilityLabel(running ? "Cancel benchmark" : "Measure output speed")
            .accessibilityValue(model.benchmark?.compactDecode ?? "Not measured")
            .contextMenu {
                if !running && model.endpointVerified && !model.isDraftHelper {
                    Button("Optimize for this Mac…") { measure(model, check: .optimize) }
                }
            }
        }
        ForEach(model.roles) { role in
            Text(role.rawValue).modelPill()
                .help("Default \(role.rawValue.lowercased()) model (\(role.aliasID)) for connected tools and API clients.")
        }
        if showControls {
            Button { dashboard.act(.modelSettings(model.id)) } label: {
                ModelActionPill { _ in Label("Model Controls", systemImage: "slider.horizontal.3") }
            }.buttonStyle(.plain).fixedSize()
                .accessibilityLabel("Model Controls")
        }
    }

    // Chat and the library use the same controls. Inactive rows use only the
    // existing dashboard snapshot, never a per-model launch or backend probe.
    private func quickModelPills(_ model: PanelModel, showControls: Bool) -> AnyView {
        @MainActor func strip(_ preview: ModelLaunchPreview?, _ editor: SplashBackendEditor?) -> some View {
            VStack(alignment: .leading, spacing: 4) {
                FlowLayout(spacing: 6) {
                    modelChips(model, preview: preview, backendEditor: editor, showControls: showControls)
                    if !showControls, let path = model.sharedFolderPath {
                        let access = WorkspaceFolder.accessEnabled
                        let readable = access && ModelToolAccess.readEnabled(model.id)
                        let hint = access ? "Click to change folder" : "Enable Workspace folder access in App Settings"
                        let detail = "\(path) · \(readable ? "Read-only" : "Access off")\n\(hint)"
                        Button {
                            FolderSetting.chooseFolder(for: model, presentFilePanel: presentFilePanel) { shareFolder(model.id, $0) }
                        } label: {
                            ModelActionPill { _ in Image(systemName: readable ? "folder" : "folder.badge.minus").frame(width: 14) }
                        }
                        .buttonStyle(.plain).fixedSize().disabled(!access)
                        .overlay { PillTooltip("Workspace folder: \(detail)") }
                        .accessibilityValue(detail)
                        .accessibilityLabel("Change Workspace folder for \(model.name)")
                    }
                }
                benchmarkError(model)
                if let editor, !editor.form.problem.isEmpty {
                    Text(verbatim: editor.form.problem).font(.caption).foregroundStyle(.orange)
                }
            }
        }
        guard model.endpointVerified else { return AnyView(strip(nil, nil)) }
        return AnyView(ModelBackendSettings(model: model, controlRoot: capsDirectory.deletingLastPathComponent(),
                                            restartModel: applySettingsRestart, changed: changed, optimize: optimizer(model),
                                            comparing: measurement.comparing && measurement.isRunning(for: model), content: strip)
            .id(ModelProfileIdentity(model)))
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
            Label("Model Controls…", systemImage: "slider.horizontal.3")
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
    @FocusState private var editing: Bool
    let model: PanelModel
    let compact: Bool
    let apply: (Int?) -> Void

    private var port: Int? {
        guard draft.number.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(draft.number), (1024...65535).contains(value) else { return nil }
        return value
    }
    private var changed: Bool {
        !draft.automatic && draft.number != (model.portMode == "auto" ? "" : model.portMode)
    }

    private func submit() {
        guard changed, let port else { return }
        reset()
        apply(port)
    }

    var body: some View {
        SettingsSwitchRow("Auto port", icon: "network", isOn: Binding(
            get: { draft.automatic },
            set: { automatic in
                if automatic {
                    reset()
                    if model.portMode != "auto" { apply(nil) }
                } else {
                    draft.automatic = false
                }
            }
        )) {
            if !draft.automatic {
                HStack(spacing: 6) {
                    TextField(model.port > 0 ? String(model.port) : "Port", text: $draft.number)
                        .textFieldStyle(.roundedBorder).monospacedDigit().focused($editing)
                        .onAppear { if model.portMode == "auto" { editing = true } }
                        .frame(width: compact ? 56 : 64).accessibilityLabel("Custom port")
                        .overlay {
                            if changed && port == nil {
                                RoundedRectangle(cornerRadius: 5).strokeBorder(Color.orange)
                                    .allowsHitTesting(false)
                            }
                        }
                        .help("Enter a loopback port between 1024 and 65535.")
                        .accessibilityHint("Enter a loopback port between 1024 and 65535.")
                        .onSubmit(submit)
                    if changed {
                        if compact {
                            actions.labelStyle(.iconOnly).buttonBorderShape(.circle).fixedSize()
                        } else {
                            actions.labelStyle(.titleOnly).fixedSize()
                        }
                    }
                }.controlSize(.small).frame(height: 20)
            }
        }
        .help("Automatically assign an available loopback port. Turn off to choose a fixed port.")
        .onAppear(perform: reset)
        .onChange(of: model.portMode) { _, _ in reset() }
    }

    private var actions: some View {
        HStack(spacing: 5) {
            Button(action: reset) { Label("Cancel", systemImage: "xmark") }.help("Cancel")
            Button(action: submit) { Label("Apply", systemImage: "checkmark") }
                .buttonStyle(.borderedProminent).disabled(port == nil)
                .help(port == nil ? "Enter a port between 1024 and 65535." : "Apply port")
        }
    }

    private func reset() {
        draft.automatic = model.portMode == "auto"
        draft.number = draft.automatic ? "" : model.portMode
    }
}

private struct ModelAliasEditor: View {
    private final class Draft: ObservableObject {
        @Published var editing = false
        @Published var text = ""
    }
    @StateObject private var draft = Draft()
    @FocusState private var focused: Bool
    let model: PanelModel
    let changed: () -> Void
    private var original: String { model.originalName ?? model.name }
    private var alias: String { draft.text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save(_ name: String) {
        draft.editing = false
        let resolved = name.isEmpty ? original : name
        guard resolved != model.name else { return }
        let key = PanelModel.aliasKey(model.id)
        if resolved == original { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(resolved, forKey: key) }
        changed()
    }

    var body: some View {
        if draft.editing {
            VStack(alignment: .leading, spacing: 6) {
                TextField(original, text: $draft.text)
                    .textFieldStyle(.roundedBorder).focused($focused)
                    .accessibilityLabel("Model name")
                    .onAppear { focused = true }
                    .onSubmit { save(alias) }
                    .onExitCommand { draft.editing = false }
                FlowLayout(spacing: 6) {
                    Button("Save") { save(alias) }
                        .buttonStyle(.borderedProminent)
                        .disabled((alias.isEmpty ? original : alias) == model.name)
                    Button("Cancel") { draft.editing = false }
                    if model.name != original {
                        Button("Reset name") { save(original) }.help("Restore \(original)")
                    }
                }.controlSize(.small)
            }
        } else {
            Button {
                draft.text = model.name
                draft.editing = true
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: model.name)
                        .font(.title3.weight(.semibold)).tracking(-0.01)
                        .lineLimit(2).truncationMode(.middle)
                    Image(systemName: "pencil").font(.callout).foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).hoverSurface(cornerRadius: 5)
            .accessibilityLabel("Rename \(model.name)")
            .help("Rename \(model.name) in Roster")
        }
    }
}

private struct FolderSetting: View {
    private final class Draft: ObservableObject { @Published var path = "" }
    @StateObject private var draft = Draft()
    let model: PanelModel, save: (String) -> Void, revoke: () -> Void
    let presentFilePanel: PresentFilePanel

    static func chooseFolder(for model: PanelModel, presentFilePanel: PresentFilePanel, save: @escaping (String) -> Void) {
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
                TextField("Existing folder path", text: $draft.path).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Workspace folder path")
                Button("Choose…") {
                    Self.chooseFolder(for: model, presentFilePanel: presentFilePanel) { path in
                        draft.path = path
                        save(path)
                    }
                }
            }.controlSize(.small)
            FlowLayout(spacing: 6) {
                Button("Share folder…") { save(draft.path) }.disabled(draft.path.isEmpty)
                Button("Use default…") { save(WorkspaceFolder.sharedURL.path) }
                Button("Revoke…", role: .destructive, action: revoke).disabled(model.sharedFolderPath == nil)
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
                Text(label).modelPill()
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


@MainActor private final class BenchmarkMeasurement: ObservableObject {
    @Published private(set) var modelID: String?
    private(set) var workerPID: Int?
    enum Check { case speed, full, optimize }
    @Published private(set) var phase: String?
    private(set) var check: Check?
    @Published private(set) var error = ""
    private var task: Task<Void, Never>?

    func isRunning(for model: PanelModel) -> Bool { modelID == model.id && phase != nil }

    private(set) var comparing = false

    func reset() {
        if comparing { task?.cancel(); return }
        task?.cancel()
        task = nil
        phase = nil
        modelID = nil
        workerPID = nil
        error = ""
    }

    func compare(_ model: PanelModel, root: URL,
                 switchWorker: @escaping @MainActor (PanelModel, Bool) async throws -> PanelModel,
                 saved: @escaping (String, ModelBenchmarkResult) -> Void) {
        guard task == nil, !ModelBenchmark.isMeasuring, let path = model.weightsPath else { return }
        let id = model.id
        modelID = id; workerPID = model.workerPID; error = ""; comparing = true; check = .optimize
        phase = "Comparing backends…"
        let original = SplashPreference.read(id: id, controlRoot: root)
        task = Task { @MainActor in
            defer { comparing = false; phase = nil; task = nil }
            func probe(_ current: PanelModel) async throws -> ModelBenchmarkResult {
                let result = try await ModelBenchmark.optimize(model: current) { step in
                    self.phase = "\(current.isSplash ? "Splash" : "llama.cpp") · \(step)"
                }
                try Task.checkCancellation()
                try ModelBenchmarkResult.save(result, id: id, controlRoot: root)
                saved(id, result)
                return result
            }
            var temporary = false
            do {
                guard let artifact = Hub.benchmarkIdentity(path: path, mlx: false),
                      MeasuredStrategy.backendKey(artifact) != nil else { throw ChatFailure("Cannot verify model files.") }
                let first = try await probe(model)
                let other: SplashPreference = model.isSplash ? .llama : .splash
                try SplashPreference.write(other, id: id, controlRoot: root)
                temporary = true
                phase = "Switching to \(model.isSplash ? "llama.cpp" : "Splash")…"
                let secondModel = try await switchWorker(model, !model.isSplash)
                workerPID = secondModel.workerPID
                let second = try await probe(secondModel)
                guard Hub.benchmarkIdentity(path: path, mlx: false) == artifact else { throw ChatFailure("Model files changed during optimization.") }
                let switchBack = !MeasuredStrategy.faster(second, than: first)
                let winner = switchBack ? model : secondModel
                if switchBack {
                    phase = "Restoring faster backend…"
                    try SplashPreference.write(winner.isSplash ? .splash : .llama, id: id, controlRoot: root)
                    let restored = try await switchWorker(secondModel, winner.isSplash)
                    workerPID = restored.workerPID
                }
                try Task.checkCancellation()
                try SplashPreference.saveWinner(llama: !winner.isSplash, artifact: artifact, id: id, controlRoot: root)
                try SplashPreference.write(.automatic, id: id, controlRoot: root)
                temporary = false
                ModelActivity.shared.record("Auto: \(winner.isSplash ? "Splash" : "llama.cpp"). \(first.shortDecode) vs \(second.shortDecode).", model: model.name)
                saved(id, switchBack ? first : second)
            } catch {
                if temporary {
                    do { try SplashPreference.write(original, id: id, controlRoot: root) }
                    catch { self.error = error.localizedDescription; return }
                }
                self.error = Task.isCancelled ? "Comparison cancelled. Previous preference restored for the next start." : error.localizedDescription
            }
        }
    }

    func start(_ model: PanelModel, check: Check, controlRoot: URL, saved: @escaping (String, ModelBenchmarkResult) -> Void) {
        guard task == nil, model.endpointVerified else { return }
        modelID = model.id
        workerPID = model.workerPID
        error = ""
        guard !ModelBenchmark.isMeasuring else {
            error = "A benchmark is already running."
            return
        }
        self.check = check
        phase = ModelBenchmark.Phase.speed.rawValue
        task = Task { @MainActor in
            defer {
                if !Task.isCancelled {
                    phase = nil
                    task = nil
                }
            }
            do {
                try Task.checkCancellation()
                var result: ModelBenchmarkResult
                switch check {
                case .optimize:
                    result = try await ModelBenchmark.optimize(model: model) { next in
                        if !Task.isCancelled { self.phase = next }
                    }
                case .full:
                    result = try await ModelBenchmark.runSuite(model: model) { next in
                        if !Task.isCancelled { self.phase = next.rawValue }
                    }
                case .speed:
                    result = try await ModelBenchmark.run(model: model)
                }
                if let config = result.config, let previous = model.benchmark, previous.matches(config) {
                    if check == .speed { result.agentReadiness = previous.agentReadiness }
                    if check != .optimize { result.optimization = previous.optimization }
                }
                try Task.checkCancellation()
                try ModelBenchmarkResult.save(result, id: model.id, controlRoot: controlRoot)
                if check != .speed, let readiness = result.agentReadiness {
                    ModelActivity.shared.record("Benchmark: \(result.shortDecode) · \(readiness.rating) (\(readiness.passedCount)/\(readiness.totalCount)).", model: model.name)
                } else {
                    ModelActivity.shared.record("Measured local speed: \(result.shortDecode).", model: model.name)
                }
                saved(model.id, result)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private struct ModelBenchmarkRow: View {
    private final class Comparison: ObservableObject {
        @Published var expanded = false
        @Published var visible = false
    }
    @StateObject private var comparison = Comparison()
    let model: PanelModel
    let allModels: [PanelModel]
    @ObservedObject var measurement: BenchmarkMeasurement
    let run: () -> Void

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

    private var actionTitle: String {
        guard let result = model.benchmark else { return "Run" }
        return result.agentReadiness == nil ? "Run full check" : "Re-run"
    }

    private func disclosure(_ value: String?) -> some View {
        PreferenceDisclosure(title: "Benchmark", icon: "gauge.with.dots.needle.67percent",
                             expanded: comparison.expanded, value: value) {
            comparison.expanded.toggle()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if let result = model.benchmark {
                    ViewThatFits(in: .horizontal) {
                        disclosure(result.compactDecode)
                        disclosure(nil)
                    }
                } else {
                    Image(systemName: "gauge.with.dots.needle.67percent").frame(width: 20).foregroundStyle(.secondary)
                    Text("Benchmark").padding(.vertical, 8)
                    Spacer(minLength: 0)
                }
                if measurement.isRunning(for: model), measurement.check != .optimize {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { measurement.reset() }.controlSize(.small)
                } else if model.endpointVerified {
                    Button(actionTitle, action: run)
                        .controlSize(.small).fixedSize().disabled(measurement.phase != nil)
                        .help("Measure prompt and output speed, tool calls, code edits and strict JSON.")
                } else {
                    Text("Stopped").font(.caption).foregroundStyle(.secondary).help("Start the model to run again.")
                }
            }.font(.callout).frame(minHeight: 36).settingsRowHover()
            if measurement.isRunning(for: model), measurement.check != .optimize, let phase = measurement.phase {
                Text(phase).font(.caption).foregroundStyle(.secondary).padding(.leading, 28).padding(.bottom, 8)
            }
            if measurement.modelID == model.id, !measurement.error.isEmpty {
                Text(verbatim: measurement.error).font(.caption).foregroundStyle(.orange).padding(.leading, 28).padding(.bottom, 8)
            }
            if comparison.expanded, let result = model.benchmark {
                results(result).padding(.leading, 28).padding(.bottom, 10)
            }
        }
        .onChange(of: model.benchmark?.timestamp) { _, timestamp in
            if timestamp != nil && measurement.modelID == model.id && measurement.check == .full {
                comparison.expanded = true
            }
        }
    }

    private func results(_ result: ModelBenchmarkResult) -> some View {
        let measured = measuredModels(current: result)
        return VStack(alignment: .leading, spacing: 7) {
            FlowLayout(spacing: 12) {
                MetricTile(label: "Prompt", value: String(format: "%.0f tok/s", result.prefillTokPerSec)).fixedSize()
                MetricTile(label: "Output", value: String(format: "%.1f tok/s", result.decodeTokPerSec), tint: .accentColor).fixedSize()
                if let rss = result.rssGiB {
                    MetricTile(label: "Memory", value: String(format: "%.1f GiB", rss)).fixedSize()
                }
            }
            if let summary = result.configSummary { Text(summary).foregroundStyle(.secondary) }
            if let readiness = result.agentReadiness {
                FlowLayout(spacing: 8) {
                    Text("\(readiness.rating) · \(readiness.passedCount)/\(readiness.totalCount)").fontWeight(.semibold)
                    ForEach(readiness.checks, id: \.label) { check in
                        Label(check.label, systemImage: check.passed ? "checkmark.circle.fill" : "xmark.circle")
                            .foregroundStyle(check.passed ? Color.green : Color.secondary)
                            .accessibilityLabel("\(check.label): \(check.passed ? "Passed" : "Failed")")
                    }
                }
            } else {
                Text("Run full check to test tool calls, code edits and JSON output.").foregroundStyle(.secondary)
            }
            if let rank = rankLabel(for: measured) {
                Divider()
                Button { comparison.visible.toggle() } label: {
                    HStack {
                        Text(rank).multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        Text(comparison.visible ? "Hide" : "Compare").foregroundStyle(Color.accentColor)
                    }.contentShape(Rectangle()).padding(.vertical, 3)
                }.buttonStyle(.plain).accessibilityValue(comparison.visible ? "Expanded" : "Collapsed")
                if comparison.visible {
                    ForEach(measured, id: \.id) { entry in
                        Divider()
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(verbatim: entry.name).lineLimit(2).truncationMode(.middle)
                                    .fontWeight(entry.id == model.id ? .semibold : .regular)
                                Spacer(minLength: 4)
                                Text(entry.result.compactDecode).monospacedDigit().fixedSize()
                                    .accessibilityLabel(entry.result.shortDecode)
                            }
                            FlowLayout(spacing: 8) {
                                Text(String(format: "%.0f prompt tok/s", entry.result.prefillTokPerSec))
                                if let rss = entry.result.rssGiB { Text(String(format: "%.1f GiB", rss)) }
                                if let readiness = entry.result.agentReadiness {
                                    Text("\(readiness.rating) · \(readiness.passedCount)/\(readiness.totalCount)")
                                }
                            }.monospacedDigit().foregroundStyle(.secondary)
                            if let summary = entry.result.configSummary { Text(summary).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
        }.font(.caption)
    }
}

// Give the whole capsule a native tooltip region, including padding around icons.
private struct PillTooltip: NSViewRepresentable {
    let text: String
    init(_ text: String) { self.text = text }

    final class Region: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Region { Region() }
    func updateNSView(_ view: Region, context: Context) {
        if view.toolTip != text { view.toolTip = text }
    }
}

private struct ModelActionPill<Content: View>: View {
    private final class Hover: ObservableObject { @Published var active = false }
    @StateObject private var hover = Hover()
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(hover.active)
            .modelPill(highlighted: hover.active, interactive: true)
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
    @Published var message = ""
    @Published var loading = true
    @Published var backend = SplashPreference.automatic
    @Published var publisherSampling: String?
    @Published var splash: SplashSettings?
    @Published var splashFeedback = ""
    @Published var visionError = ""
    @Published var revision = 0

    func refresh() {
        profile = nil; splash = nil; loading = true; message = ""; revision += 1
    }

    @MainActor func load(_ model: PanelModel, controlRoot: URL) async {
        let id = model.id, request = revision
        defer { if !Task.isCancelled && revision == request { loading = false } }
        if model.isDraftHelper { message = "Choose this draft under Inference on a target model."; return }
        if model.needsSetup { message = "Install or locate this model to edit inference settings."; return }
        let expectedPath = model.weightsPath
        let (choice, nextProfile, info, settings, publisher, ok, text) = await Task.detached(priority: .utility) {
            let choice = SplashPreference.read(id: id, controlRoot: controlRoot)
            let (ok, text) = control("next-profile", LocalModel(id: id, name: id, logPath: ""))
            let profile = ok ? NextStartProfile(text, expectedPath: expectedPath) : nil
            let response = profile.map { _ in control("context-info", LocalModel(id: id, name: id, logPath: "")) }
            let info = response.flatMap { $0.0 ? ModelContextInfo.parse($0.1) : nil }
            var settings: SplashSettings?
            if let profile, profile.backend == .splash {
                let context = SplashContextPreference.read(id: id, controlRoot: controlRoot)
                let slots = ParallelSlotsPreference.saved(id: id, controlRoot: controlRoot)
                let detail = response?.1 ?? ""
                settings = SplashSettings(profile: profile, context: context, slots: slots, budgetGiB: info?.budgetGiB,
                                          budgetMessage: detail.hasPrefix("blocked ") ? String(detail.dropFirst(8)) : "Model memory budget unavailable.")
            }
            let publisher = profile.flatMap { _ in ModelBenchmarkResult.Config.publisherDefaults(id: id) }
            return (choice, profile, info, settings, publisher, ok, text)
        }.value
        guard !Task.isCancelled, revision == request else { return }
        backend = choice
        publisherSampling = publisher
        contextInfo = info
        splash = settings
        profile = nextProfile
        message = !ok && text.hasPrefix("blocked ") ? String(text.dropFirst(8)) : "Couldn’t verify the saved inference settings."
    }
}

private struct ModelBackendSettings<Content: View>: View {
    let model: PanelModel, controlRoot: URL
    let restartModel: (String) -> Void
    let changed: () -> Void
    let optimize: (() -> Void)?
    let comparing: Bool
    @ViewBuilder let content: (ModelLaunchPreview, SplashBackendEditor?) -> Content
    @StateObject private var preview = ModelLaunchPreview()
    @StateObject private var form = SplashBackendForm()

    var body: some View {
        let candidate = model.id.hasPrefix("hub-") && !model.isMLX && model.weightsPath.flatMap { SplashPackage.variant(for: URL(fileURLWithPath: $0)) } != nil
        let editor = candidate || preview.backend != .automatic
            ? SplashBackendEditor(model: model, controlRoot: controlRoot, preference: preview.backend,
                                  resolvedSplash: preview.profile?.backend == .splash, form: form, restartModel: restartModel,
                                  changed: { preview.refresh(); changed() }, optimize: optimize) : nil
        content(preview, editor)
            .task(id: preview.revision) { await preview.load(model, controlRoot: controlRoot) }
            .onChange(of: model.plannedContextTokens) { _, _ in preview.refresh() }
            // The last worker can publish its benchmark before Auto replaces the trial pin.
            .onChange(of: comparing) { _, active in if !active { preview.refresh() } }
            .onChange(of: model.workerPID) { _, _ in preview.refresh() }
    }
}

private struct InferenceRow<Control: View>: View {
    let title: String, icon: String
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title).font(.callout).layoutPriority(1)
            Spacer(minLength: 0)
            control().controlSize(.small).frame(minWidth: 80, maxWidth: 180, alignment: .trailing)
        }.padding(.vertical, 8).settingsRowHover()
    }
}

// Keep one batch inspection for this settings page across profile reloads
// (slot/context changes and worker restarts don't change the GGUF headers).
@MainActor
private final class SpeculationPreview: ObservableObject {
    struct Request: Equatable {
        let target: ModelProfileIdentity
        let candidates: [ModelProfileIdentity]

        init(model: PanelModel, allModels: [PanelModel]) {
            target = ModelProfileIdentity(model)
            candidates = allModels.compactMap {
                $0.id != model.id && !$0.needsSetup && !$0.isMLX ? ModelProfileIdentity($0) : nil
            }
        }
    }

    @Published var expanded = false
    @Published private var snapshot: (Request, SpeculationOptions?)?

    func inspected(_ request: Request) -> Bool { snapshot?.0 == request }

    func options(for request: Request) -> SpeculationOptions? {
        snapshot?.0 == request ? snapshot?.1 : nil
    }

    func inspect(_ request: Request) async {
        guard options(for: request) == nil else { return }
        snapshot = nil
        let result = await Task.detached(priority: .utility) { () -> SpeculationOptions? in
            let id = request.target.id
            let (ok, response) = control("speculation-options", LocalModel(id: id, name: id, logPath: ""),
                                         argument: request.candidates.map(\.id).joined(separator: " "))
            guard ok, var choices = try? JSONDecoder().decode(SpeculationOptions.self, from: Data(response.utf8)),
                  request.target.path == nil || request.target.path == choices.path else { return nil }
            for candidate in request.candidates {
                if let path = candidate.path, path != choices.drafts[candidate.id]?.path {
                    choices.drafts.removeValue(forKey: candidate.id)
                }
            }
            return choices
        }.value
        if !Task.isCancelled { snapshot = (request, result) }
    }
}

private struct ModelInferenceSettings: View {
    let model: PanelModel, allModels: [PanelModel], controlRoot: URL
    @ObservedObject var preview: ModelLaunchPreview
    let act: (PanelAction) -> Void
    let backendEditor: SplashBackendEditor?, applySettingsRestart: (String) -> Void, busy: Bool
    @StateObject private var speculation = SpeculationPreview()

    @ViewBuilder private func visionSettings(_ profile: NextStartProfile) -> some View {
        let installed = profile.projectorInstalled
        let enabled = profile.projectorPath != nil
        let splash = profile.backend == .splash
        let pending = model.endpointVerified && model.hasVision != enabled
        let pendingHelp = splash && enabled ? "Running text only. Vision needs 3 GiB more at startup." : "Restart to apply the saved setting."
        SettingsSwitchRow("Vision", icon: "eye", isOn: Binding(
            get: { enabled },
            set: { value in
                do {
                    try VisionPreference.write(value, id: model.id, controlRoot: controlRoot)
                    preview.visionError = ""
                    preview.refresh()
                    if PanelModel.registered(model.state) { applySettingsRestart(model.id) }
                } catch { preview.visionError = error.localizedDescription }
            }
        ), detail: installed ? (pending ? pendingHelp : nil) : "Requires a matching vision projector.")
        .disabled(!installed)
        .help(splash ? "Enable image input when 3 GiB is available. Turn off to start without the vision projector." : "Load the vision projector to accept images in chat and API requests.")
        if !preview.visionError.isEmpty {
            Text(verbatim: preview.visionError).font(.caption).foregroundStyle(.orange).padding(.leading, 28)
        }
        if !installed {
            Button("Find a projector…") {
                if let url = model.source?.url, Hub.repositoryID(from: url) != nil {
                    act(.addModelURL(url))
                } else {
                    act(.addModel)
                }
            }
            .buttonStyle(.link).font(.caption).padding(.leading, 28).padding(.bottom, 8)
            .help(splash ? "Select this build and include the vision projector with Splash acceleration in installation review." : "Select the same model and include its vision projector in installation review if offered.")
        } else if pending {
            Button("Restart model…") { act(.restart(model.id)) }
                .buttonStyle(.link).font(.caption).padding(.leading, 28).padding(.bottom, 8)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if preview.loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking settings…").font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 9)
            } else if model.needsSetup || model.isDraftHelper {
                Text(verbatim: preview.message).font(.caption).foregroundStyle(.secondary).padding(.vertical, 9)
            } else {
                if preview.profile == nil || (model.stopped && ["blocked", "switch", "trial", "start-anyway"].contains(model.decision)) {
                    Label(preview.profile == nil ? preview.message : model.caption, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).padding(.vertical, 8)
                }
                if let backendEditor {
                    backendEditor
                    Divider().padding(.leading, 28)
                }
                if let profile = preview.profile, profile.backend != .mlx {
                    visionSettings(profile)
                    Divider().padding(.leading, 28)
                }
                if let splash = preview.splash {
                    SplashContextEditor(model: model, controlRoot: controlRoot, settings: splash,
                                        applySettingsRestart: applySettingsRestart, saved: preview.refresh, feedback: $preview.splashFeedback)
                    Divider().padding(.leading, 28)
                    SplashSlotsEditor(model: model, controlRoot: controlRoot, settings: splash,
                                      applySettingsRestart: applySettingsRestart, saved: preview.refresh, feedback: $preview.splashFeedback)
                    Divider().padding(.leading, 28)
                } else if preview.backend != .splash && !(preview.backend == .automatic && preview.profile == nil && model.isSplash) {
                    let llama = preview.profile.map { $0.backend == .metal || $0.backend == .cpu } ?? !model.isMLX
                    ModelRuntimeEditors(model: model, controlRoot: controlRoot, applySettingsRestart: applySettingsRestart,
                                        info: preview.contextInfo, parallel: preview.profile?.slots ?? 1, saved: preview.refresh)
                    Divider().padding(.leading, 28)
                    if llama {
                        ModelPerformanceEditor(model: model, allModels: allModels, controlRoot: controlRoot,
                                               applySettingsRestart: applySettingsRestart, adjustable: preview.contextInfo?.allowsOverrides,
                                               profile: preview.profile, speculation: speculation, saved: preview.refresh)
                        Divider().padding(.leading, 28)
                        if model.capabilities.thinking != false || (model.submittedReasoningBudget ?? .runtimeDefault) != .runtimeDefault {
                            ModelReasoningEditor(model: model, controlRoot: controlRoot, applySettingsRestart: applySettingsRestart, saved: preview.refresh)
                            Divider().padding(.leading, 28)
                        }
                    }
                }
                if preview.profile != nil || preview.backend != .splash {
                    ModelSamplingEditor(model: model, controlRoot: controlRoot, publisher: preview.publisherSampling,
                                        applySettingsRestart: applySettingsRestart, saved: preview.refresh)
                }
            }
        }.disabled(busy)
            .onChange(of: model.workerPID) { _, _ in preview.splashFeedback = "" }
            .onChange(of: preview.backend) { _, _ in preview.splashFeedback = "" }
    }
}

private final class SplashBackendForm: ObservableObject {
    @Published var available: Bool?
    @Published var saving = false
    @Published var problem = ""
    @Published var unavailableReason = ""
    @Published var advice: String?

    static func availability(id: String) async -> (Bool, String) {
        await Task.detached(priority: .utility) {
            control("splash-available", LocalModel(id: id, name: id, logPath: ""))
        }.value
    }
}

private func contextLabel(_ model: PanelModel) -> String {
    model.endpointVerified && model.contextTokens != nil ? "Active context per chat" : "Planned context per chat"
}

private func contextHelp(_ tokens: Int) -> String {
    "Context window: \(tokens.formatted()) tokens per chat, shared by messages, attachments and replies."
}

private struct SettingsChipMenu<Items: View>: View {
    let title: String, label: String, help: String
    @ViewBuilder let items: () -> Items
    var body: some View {
        Menu(content: items) {
            ModelActionPill { _ in
                HStack(spacing: 3) {
                    Text(verbatim: title).monospacedDigit()
                    Image(systemName: "chevron.down").accessibilityHidden(true)
                }
            }
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .overlay { PillTooltip(help) }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(label): \(title)").accessibilityHint(help)
    }
}

private struct SplashBackendEditor: View {
    let model: PanelModel, controlRoot: URL, preference: SplashPreference
    let resolvedSplash: Bool
    @ObservedObject var form: SplashBackendForm
    let restartModel: (String) -> Void
    let changed: () -> Void

    let optimize: (() -> Void)?
    private func select(_ choice: SplashPreference) {
        if choice == .automatic, form.available == true, let optimize { optimize(); return }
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

    private var autoTitle: String {
        if form.available == nil { return "Auto" }
        return resolvedSplash ? "Auto · Splash" : "Auto · llama.cpp"
    }

    private var help: String {
        [form.unavailableReason.isEmpty ? "Auto compares both backends on this Mac. Changes may restart the model." : form.unavailableReason,
         form.advice, model.benchmark?.optimization?.summary].compactMap { $0 }.joined(separator: "\n")
    }

    @ViewBuilder private var options: some View {
        ForEach([SplashPreference.automatic, .llama, .splash], id: \.self) { choice in
            let title = choice == .automatic ? "Auto" : choice == .llama ? "llama.cpp" : "Splash"
            Button { select(choice) } label: {
                if choice == preference { Label(title, systemImage: "checkmark") } else { Text(title) }
            }.disabled(choice == .splash && form.available != true)
        }
    }

    func chip(title: String) -> some View {
        SettingsChipMenu(title: title, label: "Inference backend", help: help) {
            options
        }.disabled(form.saving || form.available == nil)
            .task(id: model.benchmark?.timestamp) {
                form.advice = nil
                guard let result = model.benchmark, result.optimization != nil else { return }
                let id = model.id, root = controlRoot
                let advice = await Task.detached(priority: .utility) {
                    MeasuredStrategy.advice(for: result, records: ModelBenchmarkResult.load(id: id, controlRoot: root))
                }.value
                if !Task.isCancelled { form.advice = advice }
            }
            .task(id: model.weightsPath) {
                let (ok, detail) = await SplashBackendForm.availability(id: model.id)
                if !Task.isCancelled {
                    form.available = ok
                    form.unavailableReason = !ok && detail.hasPrefix("blocked ") ? String(detail.dropFirst(8)) : ""
                }
            }
    }

    var body: some View {
        InferenceRow(title: "Backend", icon: "cpu") {
            Menu(preference == .automatic ? autoTitle : preference == .llama ? "llama.cpp" : "Splash") { options }
                .disabled(form.saving || form.available == nil)
        }
        .help(help)
        if !form.problem.isEmpty {
            Text(verbatim: form.problem).font(.caption).foregroundStyle(.orange).padding(.leading, 28).padding(.bottom, 8)
        }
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
        let vision = profile.projectorPath != nil
        let tokens = context ?? SplashContextPreference.automatic(budgetGiB: budgetGiB, lanes: slots ?? ParallelSlotsPreference.splashDefault, vision: vision)
        let lanes = slots ?? SplashContextPreference.automaticLanes(for: tokens, budgetGiB: budgetGiB, vision: vision)
        return (tokens, lanes, SplashContextPreference.reservationMiB(for: tokens, lanes: lanes, vision: vision))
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
    var chip: Int? = nil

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
            SettingsChipMenu(title: ContextPreference.formatTokens(chip), label: contextLabel(model),
                             help: contextHelp(chip) + "\nChange the Splash window. Changes restart a running model.") { choices }
                .disabled(settings.budgetGiB == nil)
        } else {
            InferenceRow(title: "Context window", icon: "arrow.left.and.right.text.vertical") {
                Menu {
                    choices
                } label: {
                    let size = ContextPreference.formatTokens(settings.profile.context)
                    Text(verbatim: settings.context == nil ? "Auto (\(size))" : size)
                }
                .accessibilityLabel("Configured context window")
                .disabled(settings.budgetGiB == nil)
            }.help("Splash uses BF16 KV and the prepared DFlash2 draft. Each option shows its memory reservation.")
            Group {
                if settings.budgetGiB == nil {
                    Text(verbatim: settings.budgetMessage)
                } else if !settings.fits(settings.profile.reservedMiB) {
                    Text("Saved context exceeds the memory budget. Choose a smaller window before starting.").foregroundStyle(.orange)
                }
                if !feedback.isEmpty { Text(verbatim: feedback) }
            }.font(.caption).foregroundStyle(.secondary).padding(.leading, 28).padding(.bottom, 8)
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
            try ParallelSlotsPreference.write(choice, id: model.id, controlRoot: controlRoot)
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
        InferenceRow(title: "Parallel slots", icon: "square.stack.3d.up") {
            Menu {
                Button(label(nil)) { apply(nil) }
                ForEach(ParallelSlotsPreference.options, id: \.self) { choice in Button(label(choice)) { apply(choice) } }
            } label: {
                let count = settings.profile.slots
                Text(verbatim: (settings.slots == nil ? "Auto · " : "") + "\(count) \(count == 1 ? "slot" : "slots")")
            }.accessibilityLabel("Splash parallel slots")
        }
        .help("Auto rotates up to \(SplashContextPreference.rotationResidents) streams in groups of \(SplashContextPreference.rotationLanes), or runs \(ParallelSlotsPreference.splashDefault) at a time when memory is tight. Fixed counts never rotate.")
    }
}

private struct ModelRuntimeEditors: View {
    private final class Recovery: ObservableObject {
        @Published var canReset = false
        @Published var problem = ""
    }
    @StateObject private var recovery = Recovery()
    let model: PanelModel, controlRoot: URL
    let applySettingsRestart: (String) -> Void
    let info: ModelContextInfo?, parallel: Int
    let saved: () -> Void

    var body: some View {
        if let info {
            ModelContextEditor(model: model, controlRoot: controlRoot, applyContextRestart: applySettingsRestart,
                               info: info, parallel: parallel, saved: saved)
        } else {
            InferenceRow(title: "Context window", icon: "arrow.left.and.right.text.vertical") {
                if recovery.canReset {
                    Button("Reset to Auto") {
                        do {
                            try ContextPreference.write(.auto, id: model.id, controlRoot: controlRoot)
                            saved()
                            if PanelModel.registered(model.state) { applySettingsRestart(model.id) }
                        } catch { recovery.problem = error.localizedDescription }
                    }
                } else {
                    Text("Unavailable").font(.caption).foregroundStyle(.secondary)
                }
            }.onAppear { recovery.canReset = ContextPreference.read(id: model.id, controlRoot: controlRoot) != .auto }
            if !recovery.problem.isEmpty {
                Text(verbatim: recovery.problem).font(.caption).foregroundStyle(.orange).padding(.leading, 28)
            }
        }
    }
}

private struct ModelPerformanceEditor: View {
    private final class Draft: ObservableObject {
        @Published var savedParallel = 0
        @Published var savedSlotCache = false
        @Published var savedDraft = ""
        @Published var savedSpec: SpeculativePreference = .auto
        @Published var feedback = ""
    }
    @StateObject private var draft = Draft()
    let model: PanelModel
    let allModels: [PanelModel]
    let controlRoot: URL
    let applySettingsRestart: (String) -> Void
    let adjustable: Bool?
    let profile: NextStartProfile?
    @ObservedObject var speculation: SpeculationPreview
    let saved: () -> Void

    private struct Candidate: Identifiable {
        let model: PanelModel, draft: SpeculationOptions.Draft
        var id: String { model.id }
        var label: String {
            let quant = model.quantTag.map { " · \($0)" } ?? ""
            return model.name + quant + " · " + SizeText.bytes(draft.bytes)
        }
    }

    private func candidates(_ choices: SpeculationOptions) -> [Candidate] {
        allModels.compactMap { model in
            choices.drafts[model.id].map { Candidate(model: model, draft: $0) }
        }.sorted { a, b in
            if a.draft.specialized != b.draft.specialized { return a.draft.specialized }
            if a.draft.bytes != b.draft.bytes { return a.draft.bytes < b.draft.bytes }
            return a.model.name.localizedCaseInsensitiveCompare(b.model.name) == .orderedAscending
        }
    }

    private func load() {
        draft.savedParallel = ParallelSlotsPreference.saved(id: model.id, controlRoot: controlRoot) ?? 0
        draft.savedSlotCache = SlotCachePreference.read(id: model.id, controlRoot: controlRoot)
        draft.savedDraft = DraftModelPreference.read(id: model.id, controlRoot: controlRoot) ?? ""
        draft.savedSpec = SpeculativePreference.read(id: model.id, controlRoot: controlRoot)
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
                try ParallelSlotsPreference.write(nextParallel == 0 ? nil : nextParallel, id: model.id, controlRoot: controlRoot)
                draft.savedParallel = nextParallel
            }
            if nextSlotCache != draft.savedSlotCache {
                try SlotCachePreference.write(nextSlotCache, id: model.id, controlRoot: controlRoot)
                draft.savedSlotCache = nextSlotCache
            }
            if nextDraft != draft.savedDraft {
                try DraftModelPreference.write(nextDraft.isEmpty ? nil : nextDraft, id: model.id, controlRoot: controlRoot)
                draft.savedDraft = nextDraft
            }
            if nextSpec != draft.savedSpec {
                try SpeculativePreference.write(nextSpec, id: model.id, controlRoot: controlRoot)
                draft.savedSpec = nextSpec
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
            InferenceRow(title: "Parallel slots", icon: "square.stack.3d.up") {
                if adjustable == true {
                    Picker("Parallel slots", selection: Binding(
                        get: { draft.savedParallel },
                        set: { apply(parallel: $0) }
                    )) {
                        Text(draft.savedParallel == 0 ? "Auto · \(profile?.slots ?? 1)" : "Automatic").tag(0)
                        ForEach(ParallelSlotsPreference.options, id: \.self) { n in
                            Text("\(n)").tag(n)
                        }
                    }.labelsHidden()
                } else { Text(adjustable == false ? "1 (fixed)" : "Not verified").font(.caption).foregroundStyle(.secondary) }
            }.help("Auto adds concurrency only when there is room without shrinking the context per chat. Choose 1 to reserve the worker for one request at a time.")
            Divider().padding(.leading, 28)
            PreferenceDisclosure(title: "Advanced decoding", icon: "slider.horizontal.3", expanded: speculation.expanded,
                                 value: profile?.speculation?.label) { speculation.expanded.toggle() }
                .font(.callout).settingsRowHover()
            if speculation.expanded {
                let request = SpeculationPreview.Request(model: model, allModels: allModels)
                advanced(request).padding(.leading, 28)
                    .task(id: request) {
                        if profile != nil { await speculation.inspect(request) }
                    }
            } else if profile == nil && (!draft.savedDraft.isEmpty || draft.savedSpec != .auto) {
                resetDecoding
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
    }

    private var resetDecoding: some View {
        Button("Reset speculative decoding") {
            apply(draftID: "", spec: .auto)
        }.buttonStyle(.link).font(.caption).padding(.leading, 28).padding(.bottom, 8)
    }

    private func advanced(_ request: SpeculationPreview.Request) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            SettingsSwitchRow("Warm KV cache across sleep", icon: "memorychip", isOn: Binding(
                get: { draft.savedSlotCache },
                set: { apply(slotCache: $0) }
            ))
            .disabled(Bundle.main.url(forResource: "llama-idle-cache", withExtension: nil) == nil)
            .help("Cached prompts stay in private temporary files during idle sleep. Stopping the worker discards them.")
            if profile != nil, let options = speculation.options(for: request) {
                if !options.drafts.isEmpty || !draft.savedDraft.isEmpty {
                    Divider().padding(.leading, 28)
                    InferenceRow(title: "Draft model", icon: "hare") {
                        Picker("Draft model", selection: Binding(
                            get: { draft.savedDraft },
                            set: { apply(draftID: $0, spec: options.mode(afterPairing: $0, current: draft.savedSpec)) }
                        )) {
                            Text("None").tag("")
                            if !draft.savedDraft.isEmpty && options.drafts[draft.savedDraft] == nil {
                                Text("Unavailable draft").tag(draft.savedDraft).disabled(true)
                            }
                            ForEach(candidates(options)) { candidate in
                                Text(verbatim: candidate.label).tag(candidate.id)
                            }
                        }.labelsHidden()
                    }.help("Selecting a compatible draft enables it. Target-only modes keep the pairing without loading it.")
                }
                Divider().padding(.leading, 28)
                let modes = options.modes(pairedWith: draft.savedDraft)
                InferenceRow(title: "Speculative decoding", icon: "bolt.horizontal") {
                    Picker("Speculative decoding", selection: Binding(
                        get: { draft.savedSpec },
                        set: { apply(spec: $0) }
                    )) {
                        if !modes.contains(draft.savedSpec) {
                            Text("Unavailable mode").tag(draft.savedSpec).disabled(true)
                        }
                        ForEach(modes) { mode in
                            if mode == .auto, draft.savedSpec == .auto, let method = profile?.speculation {
                                Text("Auto · \(method.label)").tag(mode)
                            } else { Text(mode.label).tag(mode) }
                        }
                    }.labelsHidden()
                }.help("Auto uses the paired draft, or compares supported target-only settings measured on this Mac. Without comparable results it uses model metadata.")
            } else if profile != nil && !speculation.inspected(request) {
                Text("Checking decoding options…").font(.caption).foregroundStyle(.secondary).padding(.leading, 28).padding(.bottom, 8)
            } else {
                if profile != nil {
                    Text("Couldn’t verify decoding options.").font(.caption).foregroundStyle(.secondary).padding(.leading, 28).padding(.bottom, 8)
                }
                if !draft.savedDraft.isEmpty || draft.savedSpec != .auto { resetDecoding }
            }
            if draft.savedParallel != 0 || !draft.savedSlotCache || !draft.savedDraft.isEmpty || draft.savedSpec != .auto {
                Button("Use performance defaults") {
                    apply(parallel: 0, slotCache: true, draftID: "", spec: .auto)
                }.buttonStyle(.link).font(.caption).padding(.leading, 28).padding(.bottom, 8)
            }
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
    var chip: Int? = nil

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
            draft.kvCache = info.estimate(for: .auto, parallel: parallel).cache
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
            draft.kvCache = tokens == 0 ? info.estimate(for: .auto, parallel: parallel).cache : kv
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
            SettingsChipMenu(title: ContextPreference.formatTokens(chip), label: contextLabel(model),
                             help: contextHelp(chip) + "\nChange the window. Changes restart a running model.") {
                Picker("Context window", selection: Binding(get: { draft.selectedTokens }, set: {
                    apply(tokens: $0, kv: draft.kvCache)
                })) {
                    Text("Auto (\(ContextPreference.formatTokens(info.estimate(for: .auto, parallel: parallel).tokens)))").tag(0)
                    ForEach(options, id: \.self) { tokens in
                        Text(optionTitle(tokens)).tag(tokens)
                    }
                }.pickerStyle(.inline)
            }
        } else {
        VStack(alignment: .leading, spacing: 0) {
            InferenceRow(title: "Context window", icon: "arrow.left.and.right.text.vertical") {
                if info.allowsOverrides {
                    Picker("Configured context window", selection: Binding(
                        get: { draft.customK == nil ? draft.selectedTokens : -1 },
                        set: { tokens in
                            if tokens == -1 {
                                draft.customK = String((draft.selectedTokens == 0 ? info.estimate(for: .auto, parallel: parallel).tokens : draft.selectedTokens) / 1024)
                                return
                            }
                            draft.customK = nil
                            apply(tokens: tokens, kv: draft.kvCache)
                        }
                    )) {
                        Text("Auto (\(ContextPreference.formatTokens(info.estimate(for: .auto, parallel: parallel).tokens)))").tag(0)
                        ForEach(options, id: \.self) { tokens in
                            Text(optionTitle(tokens)).tag(tokens)
                        }
                        if info.maxSelectableTokens >= ContextPreference.minTokens { Text("Custom…").tag(-1) }
                    }.labelsHidden()
                } else { Text("\(ContextPreference.formatTokens(info.defaultTokens)) (fixed)").font(.caption).foregroundStyle(.secondary) }
            }.help("Auto stays inside the trained window, up to 64K per chat, within this Mac’s model budget.")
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
                }.padding(.leading, 28).padding(.bottom, 6)
            }
            Group {
                let est = info.estimate(for: proposed, parallel: parallel)
                if draft.customK != nil || !est.fitsBudget {
                    Text(String(format: "~%.1f / %.1f GiB budget", est.totalGiB, info.budgetGiB))
                        .font(.caption).monospacedDigit().foregroundStyle(est.fitsBudget ? Color.secondary : Color.orange)
                        .padding(.leading, 28).padding(.bottom, 8)
                }
                if info.allowsOverrides && info.supportsQuantizedKV && draft.customK == nil {
                    Divider().padding(.leading, 28)
                    InferenceRow(title: "KV cache", icon: "memorychip") {
                        if draft.selectedTokens == 0 {
                            Text("Auto · \(est.cache.shortLabel)").font(.callout).foregroundStyle(.secondary)
                        } else {
                            Picker("KV cache", selection: Binding(
                                get: { draft.kvCache },
                                set: { kv in apply(tokens: draft.selectedTokens, kv: kv) }
                            )) {
                                ForEach(KVCacheQuantization.allCases, id: \.self) { mode in
                                    Text(mode.label).tag(mode)
                                }
                            }.labelsHidden()
                        }
                    }
                    .help("Auto favors F16 for short windows with room to spare and Q8 to fit longer contexts. Choose a fixed context to select precision manually. Q4 is never selected automatically.")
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
        }.controlSize(.small)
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
        VStack(alignment: .leading, spacing: 0) {
            InferenceRow(title: "Thinking budget", icon: "brain") {
                Picker("Thinking budget", selection: Binding(
                    get: { draft.selected },
                    set: { apply($0) }
                )) {
                    let options = ReasoningBudget.allOptions
                    ForEach(options.contains(draft.saved) ? options : options + [draft.saved], id: \.self) { option in
                        Text(option == .runtimeDefault && model.capabilities.thinking == true ? "Adaptive" : option.label).tag(option)
                    }
                }.labelsHidden()
            }.help("Adaptive lets native chat adjust thinking to the task when the template supports it. A fixed budget overrides that choice.")
            if !draft.feedback.isEmpty {
                Text(draft.feedback).font(.caption).foregroundStyle(.secondary).padding(.leading, 28).padding(.bottom, 8)
            }
        }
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
    let publisher: String?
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
            return SamplingPreset.presets.filter { $0 != .runtimeDefault || draft.saved == .runtimeDefault || publisher != nil }
        }()
        VStack(alignment: .leading, spacing: 0) {
            InferenceRow(title: "Sampling preset", icon: "dial.medium") {
                Picker("Sampling preset", selection: Binding(
                    get: { draft.selected },
                    set: { apply($0) }
                )) {
                    Text(publisher == nil ? "Auto · Runtime" : "Auto · Publisher").tag(nil as SamplingPreset?)
                    ForEach(options, id: \.self) { option in
                        Text(option.label).tag(Optional(option))
                    }
                }.labelsHidden()
            }.help(draft.selected?.summary ?? publisher.map { "Publisher defaults (temperature, top-p, min-p, repeat penalty): \($0)" } ?? "No verified publisher preset. Use the worker’s defaults.")
            if !draft.feedback.isEmpty {
                Text(draft.feedback).font(.caption).foregroundStyle(.secondary).padding(.leading, 28).padding(.bottom, 8)
            }
        }
            .onAppear(perform: load)
            .onChange(of: model.id) { _, _ in load() }
            .onChange(of: model.workerPID) { _, _ in
                if draft.feedback == "Applying and restarting…" { draft.feedback = "" }
            }
    }
}
