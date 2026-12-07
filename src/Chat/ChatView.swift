import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct NativeChatView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject var chat: ChatSession
    @FocusState private var composing: Bool
    @StateObject private var dropTarget = DropTarget()
    private var importing: Bool { dropTarget.receiving || chat.importingAttachments }
    private var canSend: Bool {
        !importing && !needsFolder && chat.status == nil &&
            (!chat.attachments.isEmpty || !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    private var workspace: Bool { chat.mode == .workspace }
    private var needsFolder: Bool { workspace && chat.folder == nil }

    var body: some View {
        Group {
            if workspace, let directory = chat.browsing {
                folderPicker(directory)
            } else if let file = chat.pendingFile, let folder = chat.folder {
                fileReview(file, in: folder)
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
        // On the normal path the popover itself supplies the material, including behind every turn.
        .background { if reduceTransparency { Color(nsColor: .windowBackgroundColor) } }
    }

    private var folderContext: some View {
        HStack(spacing: 10) {
            IconTile(symbol: needsFolder ? "folder.badge.questionmark" : "folder", color: .accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: chat.savedFolderPath ?? "Folder unavailable")
                    .font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(chat.savedFolderPath ?? "")
                Text(verbatim: (needsFolder ? "Access unavailable" : chat.allowsFileCreation ? "Review each new file" : "Read only") + " · " + chat.modelName)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2).help(chat.modelName)
            }
            Spacer(minLength: 5)
            Menu("Access") {
                if !needsFolder {
                    Toggle("Allow new file requests", isOn: Binding(get: { chat.allowsFileCreation }, set: chat.setFileCreation))
                    Divider()
                }
                Button("Change Folder…", action: chat.chooseFolder)
                Button("Remove Access", role: .destructive, action: chat.revoke)
            }.fixedSize().accessibilityLabel("Workspace folder access").help("Change folder or manage access")
        }
        .frame(maxWidth: 664).padding(.horizontal, 20).padding(.vertical, 10)
    }

    private var welcome: some View {
        GeometryReader { area in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(workspace ? "Workspace" : "Local conversation", systemImage: workspace ? "folder" : "bubble.left.and.bubble.right")
                            .font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                        Text(verbatim: workspace ? chat.folder.map { "Explore \($0.name)" } ?? "Ask about a folder" : "Start a conversation")
                            .font(.title2.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        Text(verbatim: workspace
                             ? (needsFolder ? "Choose one folder for \(chat.modelName) to read when you send a message. The model can’t change your existing files." : "Ask for an overview or point the model to a specific file. Reads appear in the conversation.")
                             : "Ask a question or bring text to work on. \(chat.modelName) runs on this Mac and has no access to your folders.")
                            .font(.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if workspace && !needsFolder && chat.draft.isEmpty && chat.attachments.isEmpty {
                        HStack(spacing: 8) {
                            starter("Folder overview", draft: "Give me an overview of this folder.")
                            starter("Find a file", draft: "Help me find the file that ")
                        }
                    }
                }
                .frame(maxWidth: 490, alignment: .leading).padding(24)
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
                        NativeChatRow(entry: entry, modelName: chat.modelName) { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .frame(maxWidth: 620, alignment: .leading).padding(.horizontal, 22).padding(.top, 22)
                .frame(maxWidth: .infinity)
            }
            .scrollContentBackground(.hidden)
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: chat.entries.last?.id) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: chat.status != nil) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    private func send() {
        guard canSend else { return }
        chat.send()
        composing = true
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
        let generation = chat.conversationID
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
                        guard !chat.invalidated, generation == chat.conversationID, !text.isEmpty else { continue }
                        if !chat.draft.isEmpty && !chat.draft.hasSuffix("\n") { chat.draft += "\n\n" }
                        chat.draft += text
                    case let .error(message): errors.append(message)
                    }
                }
            }
            guard !chat.invalidated, generation == chat.conversationID else { return }
            await chat.importAttachments(urls)
            guard !chat.invalidated, generation == chat.conversationID, !errors.isEmpty else { return }
            if let error = chat.attachmentError { errors.insert(error, at: 0) }
            chat.attachmentError = errors.joined(separator: "\n")
        }
        return true
    }

    private func attachmentChip(_ file: ChatAttachment) -> some View {
        let image = if case .image = file.content { true } else { false }
        let type = image ? "Image" : (file.name as NSString).pathExtension.lowercased() == "pdf" ? "PDF" : "Text"
        return HStack(spacing: 5) {
            Image(systemName: image ? "photo" : "doc.text").accessibilityHidden(true)
            Text(verbatim: "\(type): \(file.name)").lineLimit(1).truncationMode(.middle)
            Button {
                chat.attachments.removeAll { $0.id == file.id }
                composing = true
            } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).accessibilityLabel("Remove \(file.name)").help("Remove \(file.name)")
        }
        .font(.caption).padding(.horizontal, 8).padding(.vertical, 4).pillSurface()
        .help("\(type): \(file.name)")
    }

    // Slash commands run client-side in the composer; type `/` for the completion
    // chip. Keep this list small — each entry is also a suggestion.
    private static let commands: [(name: String, hint: String)] = [
        ("/new", "Clear this conversation"),
        ("/capabilities", "Show this model's advertised capabilities"),
        ("/research", "Answer from cited public https sources"),
    ]

    private static func commandCompletion(for draft: String) -> (name: String, hint: String)? {
        let token = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.hasPrefix("/"), !token.contains(" ") else { return nil }
        return commands.first { $0.name.hasPrefix(token) && $0.name != token }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let command = Self.commandCompletion(for: chat.draft) {
                Button {
                    chat.draft = command.name
                    composing = true
                } label: {
                    HStack(spacing: 6) {
                        Text(command.name).font(.callout.weight(.semibold)).foregroundStyle(Color.accentColor)
                        Text(command.hint).font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .pillSurface()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Complete command \(command.name): \(command.hint)")
            }
            if !chat.attachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(chat.attachments) { file in attachmentChip(file).frame(maxWidth: 220) }
                    }
                }.fixedSize(horizontal: false, vertical: true).accessibilityLabel("Pending attachments")
            }
            if importing {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Importing dropped items…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error = chat.attachmentError {
                Text(verbatim: error).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    .accessibilityLabel("Attachment error: \(error)").help(error)
            }
            TextField(needsFolder ? "Choose a folder before sending" : workspace ? "Ask about this folder…" : "Write a message…", text: $chat.draft, axis: .vertical)
                .font(.body).lineLimit(1...5).textFieldStyle(.plain).focused($composing).disabled(needsFolder)
                .accessibilityLabel("Message").onSubmit(send)
                .task(id: needsFolder) {
                    guard !needsFolder else { return }
                    await Task.yield()
                    if !Task.isCancelled { composing = true }
                }
            HStack(alignment: .center, spacing: 8) {
                if let status = chat.status {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(verbatim: status).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle).help(status)
                    Spacer(minLength: 0)
                    Button { chat.cancel(); composing = true } label: { Label("Stop", systemImage: "stop.fill") }
                        .buttonStyle(.bordered).fixedSize().accessibilityLabel("Stop response")
                } else if needsFolder {
                    Button(action: chat.chooseFolder) { Label("Choose Folder…", systemImage: "folder.badge.plus") }
                        .buttonStyle(.borderedProminent)
                } else {
                    ViewThatFits(in: .horizontal) {
                        Text(dropTarget.over ? "Drop to add to your draft" : "Drop files, images or text · / for commands")
                        Text(dropTarget.over ? "Drop to add to draft" : "/ for commands")
                    }.font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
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
            if reduceTransparency { shape.fill(Color(nsColor: .controlBackgroundColor)) }
            else { shape.fill(.regularMaterial) }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(composing || dropTarget.over ? Color.accentColor.opacity(0.65) : Color(nsColor: .separatorColor), lineWidth: 1)
                .allowsHitTesting(false)
        }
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

    private func fileReview(_ file: ProposedFile, in folder: WorkspaceFolder) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            reviewHeading(symbol: "doc.badge.plus", eyebrow: "Approval required", title: "Create this file?")
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ChatEyebrow(text: "Destination")
                    Text(verbatim: URL(fileURLWithPath: folder.path).appendingPathComponent(file.name).path)
                        .font(.callout.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(alignment: .firstTextBaseline) {
                        ChatEyebrow(text: "Exact contents")
                        Spacer()
                        Text(verbatim: "\(file.content.utf8.count) UTF-8 bytes").font(.caption).foregroundStyle(.secondary)
                    }.padding(.top, 6)
                    Group {
                        if file.content.isEmpty {
                            Text("Empty file").font(.body.italic()).foregroundStyle(.secondary)
                        } else {
                            Text(verbatim: file.content).font(.body.monospaced()).lineLimit(nil)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading).rowSurface()
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            Text("Nothing has been written. Approval creates only this file, with the text above. Existing files are never replaced.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Decline") { chat.decideFile(id: file.id, allow: false) }.keyboardShortcut(.cancelAction)
                    .accessibilityHint("Continue without creating this file")
                Spacer()
                Button("Create File") { chat.decideFile(id: file.id, allow: true) }.buttonStyle(.borderedProminent)
                    .accessibilityHint("Approve creation of \(file.name) once")
            }
        }.frame(maxWidth: 664).padding(18).frame(maxWidth: .infinity)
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
    let port: Int

    var body: some View {
        LabeledContent("Reported by server", value: report.value)
            .task(id: port) {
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
    @StateObject private var hover = HoverState()
    var body: some View {
        Button { browse(url) } label: {
            HStack(spacing: 10) {
                Image(systemName: "folder").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                Text(verbatim: url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }.padding(.vertical, 8).padding(.horizontal, 8).contentShape(Rectangle())
                .background(hover.over ? Color.accentColor.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }.buttonStyle(.plain)
            .accessibilityHint("Browse this folder without granting access")
            .help("Browse \(url.path)")
            .onHover { hover.over = $0 }
    }
}

private struct ChatEyebrow: View {
    let text: String
    var body: some View {
        Text(verbatim: text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    }
}

private struct NativeChatRow: View {
    @ObservedObject var entry: ChatEntry
    let modelName: String
    let scroll: () -> Void

    @ViewBuilder var body: some View {
        switch entry.kind {
        case .user:
            HStack(spacing: 0) {
                Spacer(minLength: 32)
                VStack(alignment: .trailing, spacing: 5) {
                    ChatEyebrow(text: "You")
                    Text(verbatim: entry.text).font(.body).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 12).padding(.vertical, 8)
                        .rowSurface()
                }.frame(maxWidth: 480, alignment: .trailing)
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: "cpu").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                    Text(verbatim: modelName).fontWeight(.semibold).foregroundStyle(.secondary)
                }.font(.caption)
                if let storage = entry.liveText {
                    LiveAssistantText(storage: storage, revision: entry.revision)
                } else if let blocks = entry.blocks {
                    ChatMarkdownView(blocks: blocks)
                } else {
                    Text(verbatim: entry.text).font(.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
                .onChange(of: entry.revision) { _, _ in scroll() }
        case .access, .error, .notice:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: entry.kind == .error ? "exclamationmark.triangle" : entry.kind == .access ? "doc.text.magnifyingglass" : "info.circle")
                    .foregroundStyle(entry.kind == .error ? Color.orange : Color.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    if entry.kind == .error {
                        Text("Error").font(.caption.weight(.semibold))
                    }
                    Text(verbatim: entry.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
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
