import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor private func exportChatMarkdown(_ chat: ChatSession, presentFilePanel: PresentFilePanel) {
    let picker = NSSavePanel()
    picker.title = "Export completed turns as Markdown"
    picker.nameFieldStringValue = "\(chat.modelName)-chat.md"
    let generation = chat.conversationID
    presentFilePanel(picker) {
        guard generation == chat.conversationID, chat.hasHistoryScope, let url = picker.url else { return }
        let text = chat.exportMarkdown()
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try Data(text.utf8).write(to: url, options: .atomic) }
            }.value
            guard chat.conversationID == generation else { return }
            switch result {
            case .success: chat.setHistoryFeedback("Exported Markdown to \(url.lastPathComponent).")
            case .failure(let error): chat.setHistoryFeedback("Couldn’t export Markdown: " + error.localizedDescription)
            }
        }
    }
}

struct ConversationHistoryActions: View {
    @ObservedObject var chat: ChatSession
    let review: (PanelNotice) -> Void
    let presentFilePanel: PresentFilePanel
    let openHistory: () -> Void

    private func confirm(_ title: String, _ detail: String, button: String, action: @escaping () -> Void) {
        let generation = chat.conversationID
        review(PanelNotice(title: title, detail: detail, button: button, action: {
            guard !chat.invalidated, chat.conversationID == generation else { return }
            action()
        }))
    }

    private func perform(_ action: ChatSession.HistoryAction) {
        let generation = chat.conversationID
        Task { @MainActor in
            guard chat.conversationID == generation else { return }
            await chat.manageHistory(action)
        }
    }

    var body: some View {
        Button {
            confirm("Start a new conversation?", "This clears the open chat and its draft, stops any reply, and disconnects browser access. Saved history is kept.", button: "New chat") { chat.clear() }
        } label: { Label("New chat…", systemImage: "square.and.pencil") }
        Button(action: openHistory) { Label("Chat history…", systemImage: "clock.arrow.circlepath") }
            .disabled(chat.managingHistory)
        Button { perform(.save) } label: { Label("Save snapshot", systemImage: "bookmark") }
            .disabled(!chat.hasCompletedTurns || !chat.hasHistoryScope || chat.managingHistory)
        Button { exportChatMarkdown(chat, presentFilePanel: presentFilePanel) } label: { Label("Export Markdown…", systemImage: "square.and.arrow.up") }
            .disabled(!chat.hasCompletedTurns || !chat.hasHistoryScope || chat.managingHistory)
        Divider()
    }
}

struct ChatHistoryView: View {
    private final class Filter: ObservableObject { @Published var text = "" }
    @StateObject private var filter = Filter()
    @ObservedObject var chat: ChatSession
    let review: (PanelNotice) -> Void
    let presentFilePanel: PresentFilePanel
    let onRestored: () -> Void

    private var cannotRestore: Bool { chat.status != nil || chat.importingAttachments || chat.browsing != nil || !chat.hasHistoryScope }

    private func confirm(_ title: String, _ detail: String, button: String, action: @escaping () -> Void) {
        let generation = chat.conversationID
        review(PanelNotice(title: title, detail: detail, button: button, action: {
            guard !chat.invalidated, chat.conversationID == generation else { return }
            action()
        }))
    }

    private func perform(_ action: ChatSession.HistoryAction) {
        let generation = chat.conversationID
        Task { @MainActor in
            guard chat.conversationID == generation else { return }
            if case let .restored(id) = await chat.manageHistory(action), chat.conversationID == id {
                onRestored()
            }
        }
    }

    private func restore(_ id: UUID?, title: String) {
        confirm("Restore \(title)?", "Replace the open transcript with these completed turns and disconnect any browser continuation. Your unsent draft and attachments stay in the composer.", button: "Restore") {
            perform(.restore(id))
        }
    }

    var body: some View {
        let term = filter.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = term.isEmpty ? chat.savedSessions : chat.savedSessions.filter {
            $0.title.localizedCaseInsensitiveContains(term)
        }
        VStack(alignment: .leading, spacing: 10) {
            PanelSearchField(text: $filter.text)
            HStack(spacing: 6) {
                Button { perform(.save) } label: { Label("Save snapshot", systemImage: "bookmark") }
                    .disabled(!chat.hasCompletedTurns || !chat.hasHistoryScope || chat.managingHistory)
                Button { restore(nil, title: "recent turns") } label: { Label("Restore recent…", systemImage: "arrow.uturn.backward") }
                    .disabled(cannotRestore || chat.managingHistory)
                Spacer(minLength: 4)
                Menu {
                    Button { exportChatMarkdown(chat, presentFilePanel: presentFilePanel) } label: {
                        Label("Export Markdown…", systemImage: "square.and.arrow.up")
                    }.disabled(!chat.hasCompletedTurns || !chat.hasHistoryScope || chat.managingHistory)
                    Divider()
                    Button(role: .destructive) {
                        confirm("Clear all saved history for \(chat.modelName)?", "Delete recent turns and all snapshots for this model, including every Workspace and older unscoped history. Open chats and drafts are kept.", button: "Clear history") {
                            perform(.clear)
                        }
                    } label: { Label("Clear all saved history…", systemImage: "trash") }
                        .disabled(chat.managingHistory)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .frame(width: 26, height: 24).contentShape(Rectangle())
                .hoverSurface(cornerRadius: 6)
                .help("Export or clear history")
                .accessibilityLabel("More history actions")
            }.buttonStyle(.bordered).controlSize(.small)

            if let feedback = chat.historyFeedback {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: feedback).font(.caption).textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button { chat.setHistoryFeedback(nil) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).accessibilityLabel("Dismiss history message")
                }.padding(.horizontal, 10).padding(.vertical, 6).rowSurface()
            }

            if chat.savedSessions.isEmpty {
                PanelEmptyState(symbol: "clock.arrow.circlepath", title: "No saved snapshots",
                                detail: "Save a snapshot of your conversation to revisit or branch from it later.") {
                    if chat.hasCompletedTurns && chat.hasHistoryScope {
                        Button("Save current chat") { perform(.save) }
                            .buttonStyle(.bordered).controlSize(.small).disabled(chat.managingHistory)
                    }
                }.rowSurface()
                Spacer(minLength: 0)
            } else if visible.isEmpty {
                PanelEmptyState(symbol: "magnifyingglass", title: "No matching snapshots") {
                    Button("Clear search") { filter.text = "" }
                        .buttonStyle(.bordered).controlSize(.small)
                }.rowSurface()
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(visible) { snapshot in
                            HStack(spacing: 10) {
                                IconTile(symbol: "bubble.left.and.text.bubble.right", color: .accentColor, size: 30, corner: 7)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: snapshot.title).font(.callout.weight(.medium)).lineLimit(2)
                                    Text("\(snapshot.turnCount) \(snapshot.turnCount == 1 ? "turn" : "turns") · \(snapshot.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 6)
                                Button("Restore") { restore(snapshot.id, title: "“\(snapshot.title)”") }
                                    .buttonStyle(.bordered).controlSize(.small)
                                    .disabled(cannotRestore || chat.managingHistory)
                                Button(role: .destructive) {
                                    confirm("Delete this snapshot?", "“\(snapshot.title)” · \(snapshot.turnCount) completed turns. The open chat and recent turns are kept.", button: "Delete snapshot") {
                                        perform(.delete(snapshot.id))
                                    }
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundStyle(.secondary)
                                        .frame(width: 24, height: 24).contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless).hoverSurface(cornerRadius: 6)
                                .disabled(chat.managingHistory)
                                .help("Delete snapshot")
                                .accessibilityLabel("Delete \(snapshot.title)")
                            }
                            .padding(10).hoverSurface(cornerRadius: 10).rowSurface()
                        }
                    }
                }
            }
        }
        .panelColumn().padding(14).frame(maxHeight: .infinity, alignment: .top)
        .task(id: chat.conversationID) { await chat.refreshSavedSessions() }
    }
}

struct NativeChatView: View {
    @ObservedObject var chat: ChatSession
    let presentFilePanel: PresentFilePanel
    let modelChips: AnyView?
    let setTool: (ModelToolAccess, Bool) -> Void
    @FocusState private var composing: Bool
    @StateObject private var dropTarget = DropTarget()
    @StateObject private var transcriptScroll = TranscriptScroll()
    private var importing: Bool { dropTarget.receiving || chat.importingAttachments }
    private var canSend: Bool {
        !importing && !needsFolder && chat.status == nil &&
            (!chat.attachments.isEmpty || !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    private var workspace: Bool { chat.mode == .workspace }
    private var needsFolder: Bool { workspace && chat.folder == nil }
    private var canRead: Bool { workspace && !needsFolder && chat.supportsTools && ModelToolAccess.readEnabled(chat.modelID) }

    var body: some View {
        Group {
            if workspace, let directory = chat.browsing {
                folderPicker(directory)
            } else if let review = chat.pendingReview, let folder = chat.folder {
                fileReview(review, in: folder)
            } else {
                // Center the column when the expanded panel is wider than the
                // conversation: compact widths fill edge to edge either way.
                VStack(alignment: .center, spacing: 0) {
                    if workspace && chat.hasSavedGrant {
                        folderContext
                        Divider()
                    }
                    if chat.entries.isEmpty && chat.status == nil {
                        welcome
                    } else {
                        transcript
                    }
                    composer
                }
            }
        }
        .task(id: chat.conversationID) { await chat.refreshSavedSessions() }
    }

    private var folderContext: some View {
        let displayPath = chat.savedFolderPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "Folder unavailable"
        let folderName = chat.savedFolderPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Folder unavailable"
        let modeText = needsFolder ? "Access unavailable" : !chat.supportsTools ? "No file tools" : !canRead ? "Reading off" : chat.allowsFileCreation ? "Review each new file" : "Read only"
        let modeTint: Color = needsFolder ? .orange : chat.allowsFileCreation ? .accentColor : .secondary
        return HStack(spacing: 10) {
            IconTile(symbol: needsFolder ? "folder.badge.questionmark" : "folder", color: .accentColor, size: 30, corner: 7)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: folderName)
                        .font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled).help(chat.savedFolderPath ?? "")
                    Text(verbatim: modeText)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(modeTint)
                        .padding(.horizontal, 6).padding(.vertical, 1.5)
                        .tintedPill(modeTint)
                }
                HStack(spacing: 5) {
                    Text(verbatim: displayPath)
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .help(displayPath)
                    Text("·").font(.caption2).foregroundStyle(.tertiary)
                    Text(verbatim: chat.modelName)
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(chat.modelName)
                }
            }
            Spacer(minLength: 5)
            Menu("Access") {
                if !needsFolder {
                    Toggle("Fetch public URLs", isOn: Binding(get: { ModelToolAccess.fetchEnabled(chat.modelID) }, set: { setTool(.fetch, $0) }))
                    Toggle("Read Workspace files", isOn: Binding(get: { canRead }, set: { setTool(.read, $0) }))
                        .disabled(!chat.supportsTools)
                    Toggle("Request a new file", isOn: Binding(get: { chat.allowsFileCreation }, set: { setTool(.fileRequests, $0) }))
                        .disabled(!canRead)
                    Divider()
                    if let path = chat.savedFolderPath {
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                        }
                    }
                    Divider()
                }
                Button("Change Folder…", action: chat.chooseFolder)
                Button("Remove Access", role: .destructive, action: chat.revoke)
            }.controlSize(.small).fixedSize().accessibilityLabel("Workspace folder access").help("Change folder or manage access")
        }
        .frame(maxWidth: 664).padding(.horizontal, 20).padding(.vertical, 9)
    }

    private var welcome: some View {
        GeometryReader { area in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    IconTile(symbol: workspace ? "folder" : "bubble.left.and.bubble.right", color: .accentColor, size: 42, corner: 10)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: workspace ? chat.folder.map { "Explore \($0.name)" } ?? "Ask about a folder" : "Start a conversation")
                            .font(.title2.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        Text(verbatim: workspace
                             ? (needsFolder ? "Choose a folder to use in Workspace." : !chat.supportsTools ? "This model’s chat template doesn’t support file tools. You can still attach files." : canRead ? "Ask for an overview or point the model to a specific file. Reads appear in the conversation." : "File reading is off. Use Access to allow this model to read Workspace files.")
                             : "Ask a question or bring text to work on. \(chat.modelName) runs on this Mac and has no access to your folders.")
                            .font(.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    modelChips?.padding(.top, 2)
                    Text("⌘N New chat · ⇧⌘H History · / Slash commands")
                        .font(.caption2).foregroundStyle(.tertiary).padding(.top, 2)
                    if canRead && chat.draft.isEmpty && chat.attachments.isEmpty {
                        HStack(spacing: 8) {
                            starter("Folder overview", draft: "Give me an overview of this folder.")
                            starter("Find a file", draft: "Help me find the file that ")
                        }
                    }
                }
                .frame(maxWidth: 500, alignment: .leading).padding(26)
                .frame(maxWidth: .infinity, minHeight: area.size.height, alignment: .center)
            }.scrollContentBackground(.hidden)
        }
    }

    private func starter(_ title: String, draft: String) -> some View {
        Button { chat.draft = draft; composing = true } label: {
            HStack(spacing: 5) {
                Text(verbatim: title)
                Image(systemName: "arrow.down.left").imageScale(.small).accessibilityHidden(true)
            }
        }.buttonStyle(.bordered)
            .accessibilityHint("Inserts a prompt into your draft without sending it")
            .help("Use this prompt as a starting point")
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(chat.entries) { entry in
                        NativeChatRow(entry: entry, modelName: chat.modelName)
                    }
                    Color.clear.frame(height: 13).id("bottom")
                }
                .frame(maxWidth: 620, alignment: .leading).padding(.horizontal, 22).padding(.top, 20)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: TranscriptScroll.Position.self) { geometry in
                    TranscriptScroll.Position(height: geometry.size.height, visible: geometry.bounds(of: .scrollView) ?? .zero)
                } action: { position in
                    transcriptScroll.update(position, proxy: proxy)
                }
            }
            .scrollContentBackground(.hidden)
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 14)
                }
            }
            .overlay(alignment: .bottom) {
                if !transcriptScroll.following {
                    Button { transcriptScroll.jump(proxy) } label: {
                        Label("Jump to latest", systemImage: "arrow.down")
                    }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    .help("Jump to latest (⌥⌘↓)")
                    .accessibilityHint("Scrolls to the latest message and follows new replies")
                    .padding(.bottom, 8)
                }
            }
            .onAppear {
                if transcriptScroll.following { transcriptScroll.jump(proxy) }
            }
            .onChange(of: chat.status != nil) { _, started in
                if started { transcriptScroll.jump(proxy) }
            }
        }
    }

    private func send() {
        guard canSend else { return }
        chat.send()
        composing = true
    }

    private func attachFiles() {
        guard !importing, !needsFolder, chat.status == nil else { return }
        let remaining = ChatSession.maxAttachments - chat.attachments.count
        guard remaining > 0 else {
            chat.attachmentError = "Attach up to \(ChatSession.maxAttachments) files per message."
            return
        }
        let picker = NSOpenPanel()
        picker.title = "Attach files"
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true
        let generation = chat.composerID
        presentFilePanel(picker) {
            guard !chat.invalidated, chat.composerID == generation, !picker.urls.isEmpty else { return }
            let selected = picker.urls
            composing = true
            Task { @MainActor in
                guard chat.composerID == generation else { return }
                await chat.importAttachments(selected)
            }
        }
    }

    private enum DroppedItem: Sendable {
        case file(URL, temporaryDirectory: URL?)
        case text(String)
        case error(String)
    }

    // NSItemProvider deletes its file representation when the callback returns.
    // Keep only a bounded local snapshot in our own private directory until import finishes.
    private nonisolated static func stageImage(_ source: URL, type: UTType, suggestedName: String?) throws -> DroppedItem {
        let name = ((suggestedName ?? "Dropped image") as NSString).lastPathComponent
        let ext = [type.preferredFilenameExtension, source.pathExtension, (name as NSString).pathExtension]
            .compactMap { $0?.lowercased() }.first { ChatAttachment.imageExtensions.contains($0) }
        guard let ext, !name.isEmpty, ![".", "..", "/"].contains(name), !name.utf8.contains(0) else {
            throw ChatFailure("This image representation cannot be attached.")
        }
        let bytes = try ChatAttachment.imageBytes(at: source)
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let filename = (name as NSString).pathExtension.lowercased() == ext ? name : "\(name).\(ext)"
        let url = directory.appendingPathComponent(filename, isDirectory: false)
        do {
            try bytes.write(to: url, options: .withoutOverwriting)
            return .file(url, temporaryDirectory: directory)
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    // Start every provider request inside the drop gesture. Each provider contributes
    // once, even if Finder advertises both a file URL and an image or text preview.
    private nonisolated static func loadDrop(_ provider: NSItemProvider) -> AsyncStream<DroppedItem> {
        AsyncStream { stream in
            @Sendable func finish(_ item: DroppedItem) { stream.yield(item); stream.finish() }
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                    let url = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    guard let url, url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? "") else {
                        finish(.error("Only local files can be attached.")); return
                    }
                    finish(.file(url, temporaryDirectory: nil))
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                let type = provider.registeredTypeIdentifiers.compactMap { UTType($0) }.first {
                    $0.conforms(to: .image) && ChatAttachment.imageExtensions.contains($0.preferredFilenameExtension ?? "")
                } ?? .image
                let name = provider.suggestedName
                provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                    guard let url else { finish(.error("Couldn't receive the dropped image.")); return }
                    do { finish(try stageImage(url, type: type, suggestedName: name)) }
                    catch { finish(.error(error.localizedDescription)) }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                provider.loadObject(ofClass: NSString.self) { item, _ in
                    if let text = item as? String { finish(.text(text)) }
                    else { finish(.error("Couldn't receive the dropped text.")) }
                }
            } else {
                finish(.error("This item cannot be attached."))
            }
        }
    }

    private func receiveDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty, !chat.invalidated, !importing else { return false }
        let fileCount = providers.reduce(into: 0) { count, provider in
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) ||
                provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) { count += 1 }
        }
        guard fileCount <= ChatSession.maxAttachments - chat.attachments.count else {
            chat.attachmentError = "Attach up to \(ChatSession.maxAttachments) files per message."
            return true
        }
        dropTarget.receiving = true
        chat.attachmentError = nil
        composing = true
        let generation = chat.composerID
        let streams = providers.map(Self.loadDrop)
        Task { @MainActor in
            var urls: [URL] = [], temporaryDirectories: [URL] = [], errors: [String] = []
            defer {
                for directory in temporaryDirectories { try? FileManager.default.removeItem(at: directory) }
                dropTarget.receiving = false
            }
            for stream in streams {
                for await item in stream {
                    switch item {
                    case let .file(url, directory):
                        urls.append(url)
                        if let directory { temporaryDirectories.append(directory) }
                    case let .text(text):
                        guard !chat.invalidated, generation == chat.composerID, !text.isEmpty else { continue }
                        if !chat.draft.isEmpty && !chat.draft.hasSuffix("\n") { chat.draft += "\n\n" }
                        chat.draft += text
                    case let .error(message): errors.append(message)
                    }
                }
            }
            guard !chat.invalidated, generation == chat.composerID else { return }
            await chat.importAttachments(urls)
            guard !chat.invalidated, generation == chat.composerID, !errors.isEmpty else { return }
            if let error = chat.attachmentError { errors.insert(error, at: 0) }
            chat.attachmentError = errors.joined(separator: "\n")
        }
        return true
    }

    private func attachmentChip(_ file: ChatAttachment) -> some View {
        let image = if case .image = file.content { true } else { false }
        let type = image ? "Image" : (file.name as NSString).pathExtension.lowercased() == "pdf" ? "PDF" : "Text"
        return HStack(spacing: 5) {
            Image(systemName: image ? "photo" : "doc.text")
                .foregroundStyle(image ? Color.accentColor : Color.secondary)
                .accessibilityHidden(true)
            Text(verbatim: "\(type): \(file.name)").lineLimit(1).truncationMode(.middle)
            Button {
                chat.attachments.removeAll { $0.id == file.id }
                composing = true
            } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.plain).accessibilityLabel("Remove \(file.name)").help("Remove \(file.name)")
        }
        .font(.caption).padding(.horizontal, 8).padding(.vertical, 4).pillSurface()
        .help("\(type): \(file.name)")
    }

    // Slash commands run client-side in the composer; type `/` for the completion
    // chip. Keep this list small — each entry is also a suggestion.
    private static let commands: [(name: String, symbol: String, hint: String)] = [
        ("/new", "square.and.pencil", "Clear this conversation"),
        ("/capabilities", "cpu", "Show this model's advertised capabilities"),
        ("/research", "globe", "Answer from cited public https sources"),
        ("/parallel", "square.split.2x2", "Draft independent Python functions together"),
    ]

    private func commandCompletions(for draft: String) -> [(name: String, symbol: String, hint: String)] {
        let token = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.hasPrefix("/"), !token.contains(" ") else { return [] }
        return Self.commands.filter {
            ($0.name != "/research" || ModelToolAccess.fetchEnabled(chat.modelID)) &&
            ($0.name != "/parallel" || chat.supportsParallelDrafts) && $0.name.hasPrefix(token) && $0.name != token
        }
    }

    private func commandCompletionsView(_ completions: [(name: String, symbol: String, hint: String)]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(completions, id: \.name) { command in
                Button {
                    chat.draft = command.name == "/parallel" ? """
                    /parallel
                    def encode_runs(values: list[int]) -> list[tuple[int, int]]: # Encode adjacent equal values as (value, count).
                    def decode_runs(runs: list[tuple[int, int]]) -> list[int]: # Expand the runs back into values.
                    """ : command.name
                    composing = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: command.symbol)
                            .font(.caption).foregroundStyle(Color.accentColor)
                            .frame(width: 16).accessibilityHidden(true)
                        Text(command.name).font(.callout.monospaced().weight(.semibold)).foregroundStyle(.primary)
                        Text(command.hint).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .contentShape(Rectangle())
                    .hoverSurface(cornerRadius: 6)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Complete command \(command.name): \(command.hint)")
            }
        }.padding(4).rowSurface()
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let feedback = chat.historyFeedback {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: feedback).font(.caption).textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button { chat.setHistoryFeedback(nil) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).accessibilityLabel("Dismiss history message")
                }
            }
            let completions = commandCompletions(for: chat.draft)
            if !completions.isEmpty {
                commandCompletionsView(completions)
            }
            if !chat.attachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(chat.attachments) { file in attachmentChip(file).frame(maxWidth: 220) }
                    }
                }.scrollIndicators(.hidden).fixedSize(horizontal: false, vertical: true).accessibilityLabel("Pending attachments")
            }
            if importing {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Importing dropped items…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error = chat.attachmentError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).lineLimit(2)
                    .accessibilityLabel("Attachment error: \(error)").help(error)
            }
            TextField(needsFolder ? "Choose a folder before sending" : workspace ? "Ask about this folder…" : "Write a message…", text: $chat.draft, axis: .vertical)
                .font(.body).lineLimit(1...5).textFieldStyle(.plain).focused($composing).disabled(needsFolder)
                .accessibilityLabel("Message").onSubmit(send)
                .task(id: needsFolder) {
                    guard !needsFolder else { return }
                    await Task.yield()
                    // Focusing a TextField that already holds a restored draft selects
                    // all of it, so the next keystroke would discard the draft.
                    if !Task.isCancelled, chat.draft.isEmpty { composing = true }
                }
            HStack(alignment: .center, spacing: 8) {
                if let status = chat.status {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(verbatim: status).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                        .lineLimit(2).truncationMode(.middle).help(status)
                    Spacer(minLength: 0)
                    CompactContextMeter(port: chat.port)
                    Button { chat.cancel(); composing = true } label: { Label("Stop", systemImage: "stop.fill") }
                        .buttonStyle(.bordered).fixedSize().accessibilityLabel("Stop response")
                } else if needsFolder {
                    Button(action: chat.chooseFolder) { Label("Choose Folder…", systemImage: "folder.badge.plus") }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(action: attachFiles) {
                        Image(systemName: "paperclip")
                            .frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .hoverSurface(cornerRadius: 6)
                    .disabled(importing || chat.attachments.count >= ChatSession.maxAttachments)
                    .help("Attach files or images")
                    .accessibilityLabel("Attach files")
                    ViewThatFits(in: .horizontal) {
                        Text(dropTarget.over ? "Drop to add to your draft" : "Drop files, images or text · / for commands")
                        Text(dropTarget.over ? "Drop to add to draft" : "/ for commands")
                    }.font(.caption).foregroundStyle(dropTarget.over ? Color.accentColor : Color.secondary)
                    Spacer(minLength: 0)
                    CompactContextMeter(port: chat.port)
                    Button(action: send) { Label("Send", systemImage: "arrow.up") }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command).fixedSize()
                        .disabled(!canSend)
                        .accessibilityLabel("Send message")
                        .help("Send message (⌘Return)")
                }
            }
        }
        .padding(.horizontal, 13).padding(.vertical, 10)
        .background {
            let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
            shape.fill(Color(nsColor: .controlBackgroundColor))
            if dropTarget.over { shape.fill(Color.accentColor.opacity(0.05)) }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(composing || dropTarget.over ? Color.accentColor.opacity(0.65) : Color(nsColor: .separatorColor), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.06), radius: 8, y: 2)
        .frame(maxWidth: 664).padding(.horizontal, 14).padding(.top, 6).padding(.bottom, 14)
        .help("Drop files, text, or images here to attach; ⌘Return sends")
        .onDrop(of: [.fileURL, .image, .plainText], isTargeted: $dropTarget.over, perform: receiveDrop)
    }

    private func folderPicker(_ directory: URL) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            reviewHeading(symbol: "folder.badge.plus", eyebrow: "Workspace access", title: "Choose a folder")
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    ChatEyebrow(text: "Current folder")
                    Text(verbatim: directory.path).font(.callout.monospaced()).lineLimit(2).truncationMode(.middle)
                        .textSelection(.enabled).help(directory.path)
                }
                Spacer(minLength: 0)
                Button { chat.browse(directory.deletingLastPathComponent()) } label: {
                    Label("Up", systemImage: "arrow.up")
                }.fixedSize().disabled(directory.path == "/").accessibilityLabel("Parent folder").help("Go to parent folder")
            }.padding(10).rowSurface()
            ScrollView {
                LazyVStack(spacing: 0) {
                    if let error = chat.browseError {
                        Label {
                            Text(verbatim: error).textSelection(.enabled)
                        } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    }
                    ForEach(chat.directories, id: \.self) { url in
                        FolderNavRow(url: url) { chat.browse($0) }
                    }
                    if chat.loadingFolders {
                        HStack { ProgressView().controlSize(.small); Text("Loading folders…") }
                            .foregroundStyle(.secondary).padding(8)
                    } else if chat.browseError == nil && chat.directories.isEmpty {
                        Text("No subfolders. You can still choose the current folder.")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    }
                }
            }
            Divider()
            Text(chat.hasSavedGrant ? "Allowing access replaces the shared folder and clears this conversation." : "Browsing doesn’t grant access. Allow the model to read the current folder when you send a message.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Cancel") { chat.finishBrowsing(grant: false) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Allow Read Access") { chat.finishBrowsing(grant: true) }
                    .buttonStyle(.borderedProminent).accessibilityHint("Grants access to \(directory.path)")
            }
        }.frame(maxWidth: 664).padding(18).frame(maxWidth: .infinity)
    }

    private func fileReview(_ review: FileReview, in folder: WorkspaceFolder) -> some View {
        let single = review.files.count == 1
        return VStack(alignment: .leading, spacing: 12) {
            reviewHeading(symbol: "doc.badge.plus", eyebrow: "Approval required", title: single ? "Create this file?" : "Create these \(review.files.count) files?")
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(review.files.indices, id: \.self) { index in
                        if index > 0 { Divider().padding(.vertical, 4) }
                        filePreview(review.files[index], in: folder)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            Text("Nothing has been written. Approval applies only to the destinations and contents shown. Existing files are never replaced.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(single ? "Decline" : "Decline All") { chat.decideFiles(id: review.id, allow: false) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(single ? "Create File" : "Approve All Shown") { chat.decideFiles(id: review.id, allow: true) }.buttonStyle(.borderedProminent)
            }
        }.frame(maxWidth: 664).padding(18).frame(maxWidth: .infinity)
    }

    @ViewBuilder private func filePreview(_ file: ProposedFile, in folder: WorkspaceFolder) -> some View {
        ChatEyebrow(text: "Destination")
        HStack(alignment: .top, spacing: 9) {
            IconTile(symbol: "doc.text", color: .accentColor, size: 28, corner: 7)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: file.name).font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: URL(fileURLWithPath: folder.path).appendingPathComponent(file.name).path)
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                    .textSelection(.enabled).lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }.padding(9).frame(maxWidth: .infinity, alignment: .leading).rowSurface()
        HStack(alignment: .firstTextBaseline) {
            ChatEyebrow(text: "Exact contents")
            Spacer()
            Text(verbatim: "\(file.content.utf8.count) UTF-8 bytes").font(.caption).foregroundStyle(.secondary)
        }.padding(.top, 6)
        Group {
            if file.content.isEmpty {
                Text("Empty file").font(.body.italic()).foregroundStyle(.secondary)
            } else {
                Text(verbatim: file.content).font(.body.monospaced()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading).codeWellSurface()
    }

    private func reviewHeading(symbol: String, eyebrow: String, title: String) -> some View {
        HStack(spacing: 12) {
            IconTile(symbol: symbol, color: .accentColor, size: 38, corner: 9).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                ChatEyebrow(text: eyebrow)
                Text(verbatim: title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(verbatim: chat.modelName).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(chat.modelName)
            }
        }
    }
}

struct ReportedCapabilities: View {
    private final class Report: ObservableObject { @Published var value = "Reading…" }
    @StateObject private var report = Report()
    let port: Int, workerPID: Int

    var body: some View {
        LabeledContent("Reported by server", value: report.value)
            .task(id: [port, workerPID]) {
                report.value = "Reading…"
                let caps = try? await LocalChatAPI(port: port).capabilities()
                guard !Task.isCancelled else { return }
                report.value = caps.map { $0.isEmpty ? "None advertised" : $0.joined(separator: ", ") } ?? "Unavailable"
            }
    }
}

private final class HoverState: ObservableObject {
    @Published var over = false
}

private final class DropTarget: ObservableObject {
    @Published var over = false
    @Published var receiving = false
}

private struct FolderNavRow: View {
    let url: URL
    let browse: (URL) -> Void
    var body: some View {
        Button { browse(url) } label: {
            HStack(spacing: 10) {
                Image(systemName: "folder").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                Text(verbatim: url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }.padding(.vertical, 8).padding(.horizontal, 8).contentShape(Rectangle())
                .hoverSurface()
        }.buttonStyle(.plain)
            .accessibilityHint("Browse this folder without granting access")
            .help("Browse \(url.path)")
    }
}

private struct CopyReplyButton: View {
    private final class CopyState: ObservableObject { @Published var copied = false }
    @StateObject private var state = CopyState()
    let text: String

    var body: some View {
        Button {
            guard !state.copied else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            state.copied = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                state.copied = false
            }
        } label: {
            Image(systemName: state.copied ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(state.copied ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .help(state.copied ? "Copied" : "Copy reply")
        .accessibilityLabel(state.copied ? "Copied reply" : "Copy reply")
    }
}

private struct ChatEyebrow: View {
    let text: String
    var body: some View {
        Text(verbatim: text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    }
}

@MainActor private final class TranscriptScroll: ObservableObject {
    struct Position: Equatable {
        let height: CGFloat
        let visible: CGRect
    }

    @Published private(set) var following = true
    private var previous: Position?

    func jump(_ proxy: ScrollViewProxy) {
        if !following { following = true }
        proxy.scrollTo("bottom", anchor: .bottom)
    }

    func update(_ position: Position, proxy: ScrollViewProxy) {
        // A detached or relayouting scroll view has no meaningful bottom.
        guard position.height > 0, !position.visible.isEmpty else { return }
        let old = previous
        previous = position
        let remaining = position.height - position.visible.maxY
        let resized = old?.visible.size != position.visible.size
        // Growing the last row moves the bottom, not the reader. Only an
        // upward scroll away from the bottom should disengage following.
        if remaining <= 24 {
            if !following { following = true }
        } else if following, !resized, let old, position.visible.minY < old.visible.minY {
            following = false
        }
        if following, remaining > 1, resized || old?.height != position.height {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }
}

private struct NativeChatRow: View {
    @ObservedObject var entry: ChatEntry
    let modelName: String
    @StateObject private var hover = HoverState()

    @ViewBuilder var body: some View {
        switch entry.kind {
        case .user:
            HStack(spacing: 0) {
                Spacer(minLength: 36)
                Text(verbatim: entry.text).font(.body).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 13).padding(.vertical, 9)
                    .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                    .frame(maxWidth: 480, alignment: .trailing)
                    .accessibilityLabel("You: \(entry.text)")
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").foregroundStyle(.tertiary).accessibilityHidden(true)
                    Text(verbatim: modelName).fontWeight(.medium).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if entry.liveText == nil && !entry.text.isEmpty {
                        CopyReplyButton(text: entry.text)
                            .opacity(hover.over ? 1 : 0)
                            .animation(.easeOut(duration: 0.14), value: hover.over)
                    }
                }.font(.caption)
                if let storage = entry.liveText {
                    LiveAssistantText(storage: storage, revision: entry.revision)
                } else if let blocks = entry.blocks {
                    ChatMarkdownView(blocks: blocks)
                } else {
                    Text(verbatim: entry.text).font(.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
                .onHover { hover.over = $0 }
                .onDisappear { hover.over = false }
        case .access:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .foregroundStyle(.secondary).accessibilityHidden(true)
                Text(verbatim: entry.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }.font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .rowSurface()
        case .error:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Error").font(.caption.weight(.semibold)).foregroundStyle(.orange)
                    Text(verbatim: entry.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }.font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.30), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        case .notice:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary).accessibilityHidden(true)
                Text(verbatim: entry.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }.font(.callout).foregroundStyle(.secondary)
        }
    }
}

// Share the append-only TextKit storage while producing. Replacing a SwiftUI
// Text with the entire prefix every frame would copy and re-layout it repeatedly.
private struct LiveAssistantText: NSViewRepresentable {
    let storage: NSTextStorage
    let revision: Int

    func makeNSView(context: Context) -> NSTextView {
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(containerSize: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        let view = NSTextView(frame: .zero, textContainer: container)
        view.textContainerInset = .zero
        view.drawsBackground = false
        view.isEditable = false
        view.isSelectable = true
        container.widthTracksTextView = false
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        view.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, let layout = nsView.layoutManager,
              let container = nsView.textContainer else { return nil }
        if container.containerSize.width != width {
            container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
    }

    static func dismantleNSView(_ nsView: NSTextView, coordinator: ()) {
        if let layout = nsView.layoutManager { layout.textStorage?.removeLayoutManager(layout) }
    }
}
