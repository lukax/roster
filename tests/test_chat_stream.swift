import AppKit
import PDFKit

@main struct ChatStreamCheck {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]!, isDirectory: true)
        let port = Int(CommandLine.arguments[1])!
        let shared = root.appendingPathComponent("Models/shared", isDirectory: true)
        // macOS may retain command-line app preferences across isolated test homes.
        let fixtureKeys = ["WorkspaceFolderGrant.model-a", "WorkspaceFolderGrant.model-b", "WorkspaceFolderAccessEnabled"]
        for key in fixtureKeys { UserDefaults.standard.removeObject(forKey: key) }
        defer { for key in fixtureKeys { UserDefaults.standard.removeObject(forKey: key) } }
        let generalFirst = ChatSession(port: port, modelID: "model-a", modelName: "Stream check", mode: .general)
        let configured = WorkspaceFolder.configuredPath(modelID: "model-a")
        precondition(generalFirst.folder == nil && configured == shared.path,
                     "Expected \(shared.path), configured \(configured ?? "none"), access \(WorkspaceFolder.accessEnabled)")
        precondition(!FileManager.default.fileExists(atPath: shared.path))
        WorkspaceFolder.accessEnabled = false
        let disabled = ChatSession(port: port, modelID: "model-a", modelName: "Stream check", mode: .workspace)
        disabled.setFileCreation(true)
        disabled.chooseFolder()
        precondition(disabled.folder == nil && disabled.browsing == nil && !disabled.allowsFileCreation)
        precondition(!disabled.sendMessage("Read my files"))
        precondition(WorkspaceFolder.configuredPath(modelID: "model-a") == nil)
        do { _ = try WorkspaceFolder.grantDefault(modelID: "model-a"); fatalError("provisioned while disabled") } catch {}
        do { try disabled.approveFolder(root); fatalError("granted while disabled") } catch {}
        precondition(!FileManager.default.fileExists(atPath: shared.deletingLastPathComponent().path))
        disabled.invalidate()
        WorkspaceFolder.accessEnabled = true
        // A symlink in the default path must not create directories outside it.
        let repos = shared.deletingLastPathComponent()
        try FileManager.default.createSymbolicLink(at: repos, withDestinationURL: root)
        precondition((try? WorkspaceFolder.restore(modelID: "linked")) == nil)
        precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("shared").path))
        try FileManager.default.removeItem(at: repos)
        let chat = ChatSession(port: port, modelID: "model-a", modelName: "Stream check", mode: .workspace)
        precondition(chat.folder?.path == shared.path && !chat.allowsFileCreation)
        try "for both models".write(to: shared.appendingPathComponent("shared.txt"), atomically: true, encoding: .utf8)
        let source = "let greeting = \"Café\""
        try source.write(to: root.appendingPathComponent("Example.swift"), atomically: true, encoding: .utf8)
        try chat.approveFolder(root)
        defer { chat.revoke() }

        func send(_ question: String, to session: ChatSession) { session.draft = question; session.send() }
        func waitFor(_ label: String, in session: ChatSession, _ done: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while !done() {
                if ContinuousClock.now > deadline { fatalError("Timed out: \(label); \(session.entries.map(\.text))") }
                try await Task.sleep(for: .milliseconds(3))
            }
        }
        func release(_ label: String) throws { try Data().write(to: root.appendingPathComponent(label)) }
        if CommandLine.arguments.contains("--live") {
            let start = ContinuousClock.now
            send("Without using tools, count from one to twenty in English words. Reply with only the list.", to: chat)
            try await waitFor("first live answer", in: chat) { chat.entries.last?.kind == .assistant || chat.status == nil }
            guard let first = chat.entries.last, first.kind == .assistant else { fatalError("No answer: \(chat.entries.last?.text ?? "")") }
            let preview = start.duration(to: .now), chars = first.text.count
            try await waitFor("complete live answer", in: chat) { chat.status == nil }
            guard let final = chat.entries.last, final.id == first.id, final.text.count >= chars else { fatalError("Lost answer") }
            print("Live workspace: first visible \(chars) characters at \(preview); complete \(final.text.count) characters at \(start.duration(to: .now)).")
            return
        }
        send("stream", to: chat)
        try await waitFor("first visible chunk before completion", in: chat) { chat.entries.last?.text == "First " && chat.status != nil }
        let firstID = chat.entries.last!.id
        try release("stream")
        try await waitFor("answer", in: chat) { chat.status == nil }
        precondition(chat.entries.last?.text == "First second." && chat.entries.last?.id == firstID && chat.entries.count == 2)
        send("cancel", to: chat)
        try await waitFor("partial before cancellation", in: chat) { chat.entries.last?.text == "First " }
        chat.cancel(); try release("cancel")
        send("tool", to: chat)
        try await waitFor("tool result", in: chat) { chat.status == nil }
        precondition(chat.entries.last?.text == "Read the Swift source." && chat.entries.filter { $0.kind == .access }.count == 1)
        precondition(chat.entries.filter { $0.kind == .assistant }.map(\.text) == ["First second.", "Read the Swift source."])

        // The same persisted grant is available to a new workspace, never to a general session.
        let restored = ChatSession(port: port, modelID: "model-a", modelName: "Stream check", mode: .workspace)
        precondition(restored.folder?.name == root.lastPathComponent)
        restored.invalidate()
        let otherRoot = root.appendingPathComponent("other-scope")
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: false)
        let other = ChatSession(port: port, modelID: "model-b", modelName: "Stream check", mode: .workspace)
        let common = try other.folder?.read("shared.txt")
        precondition(other.folder?.path == shared.path && common == "for both models" && !other.allowsFileCreation)
        try other.approveFolder(otherRoot)
        guard let limited = other.folder else { fatalError("missing isolated grant") }
        let outside = root.appendingPathComponent("Example.swift")
        try FileManager.default.createSymbolicLink(at: otherRoot.appendingPathComponent("linked-file"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: otherRoot.appendingPathComponent("linked-dir"), withDestinationURL: root)
        try FileManager.default.linkItem(at: outside, to: otherRoot.appendingPathComponent("hard-link"))
        for path in ["../Example.swift", outside.path, "linked-file", "linked-dir/Example.swift", "hard-link"] {
            precondition((try? limited.read(path)) == nil, "unexpected outside read: \(path)")
        }
        for path in ["..", root.path, "linked-dir"] {
            precondition((try? limited.list(path)) == nil, "unexpected outside listing: \(path)")
        }
        try FileManager.default.removeItem(at: otherRoot.appendingPathComponent("hard-link"))
        try FileManager.default.createSymbolicLink(at: otherRoot.appendingPathComponent("link.txt"), withDestinationURL: outside)
        for path in ["../escaped.txt", outside.path, "linked-dir/escape.txt", "link.txt", ".hidden.txt", "run.sh"] {
            do { try limited.createNewTextFile(name: path, content: "not allowed"); fatalError("created unsafe file: \(path)") } catch {}
        }
        try limited.createNewTextFile(name: "notes.md", content: "Original")
        do { try limited.createNewTextFile(name: "notes.md", content: "Overwrite"); fatalError("overwrote an existing file") } catch {}
        let original = try limited.read("notes.md"), untouched = try String(contentsOf: outside, encoding: .utf8)
        precondition(original == "Original" && untouched == source)
        for content in [String(repeating: "é", count: 4097), "hidden\u{0000}byte", "unsafe\u{202e}preview"] {
            do { try limited.createNewTextFile(name: "invalid.txt", content: content); fatalError("invalid text accepted") } catch {}
        }
        let moved = root.appendingPathComponent("moved-scope")
        try FileManager.default.moveItem(at: otherRoot, to: moved)
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: false)
        do { try limited.createNewTextFile(name: "stale.txt", content: "wrong folder"); fatalError("wrote through moved grant") } catch {}
        precondition(!FileManager.default.fileExists(atPath: moved.appendingPathComponent("stale.txt").path)
                     && !FileManager.default.fileExists(atPath: otherRoot.appendingPathComponent("stale.txt").path))
        other.revoke()
        precondition(WorkspaceFolder.configuredPath(modelID: "model-b") == nil && WorkspaceFolder.configuredPath(modelID: "model-a") == root.path)
        let saved = chat.folder!
        WorkspaceFolder.accessEnabled = false
        let paused = ChatSession(port: port, modelID: "model-a", modelName: "Stream check", mode: .workspace)
        precondition(paused.folder == nil && chat.folder == nil && WorkspaceFolder.configuredPath(modelID: "model-a") == nil)
        precondition((try? saved.read("Example.swift")) == nil && (try? saved.list(".")) == nil)
        do { try saved.createNewTextFile(name: "blocked.md", content: "blocked"); fatalError("created while disabled") } catch {}
        do { try paused.approveFolder(shared); fatalError("changed saved grant while disabled") } catch {}
        paused.invalidate()
        WorkspaceFolder.accessEnabled = true
        let resumed = ChatSession(port: port, modelID: "model-a", modelName: "Stream check", mode: .workspace)
        let resumedSource = try resumed.folder?.read("Example.swift")
        precondition(resumed.folder?.path == root.path && !resumed.allowsFileCreation && resumedSource == source)
        resumed.invalidate()
        let reopened = ChatSession(port: port, modelID: "model-b", modelName: "Stream check", mode: .workspace)
        precondition(reopened.folder == nil, "revocation must survive reopening Workspace")
        try reopened.approveFolder(shared)
        precondition(reopened.folder?.path == shared.path)
        print("Verified separate grants for models with the same name; parent paths, absolute paths, symlinks and hard links denied.")
        let general = ChatSession(port: port, modelID: "model-a", modelName: "Stream check", mode: .general)
        precondition(general.folder == nil && general.entries.isEmpty)
        general.setFileCreation(true); precondition(!general.allowsFileCreation)
        general.chooseFolder()
        general.browse(root)
        precondition(general.browsing == nil && general.directories.isEmpty)
        try? general.approveFolder(root)
        precondition(general.folder == nil)

        send("general-stream", to: general)
        try await waitFor("decoder metrics before visible output", in: general) {
            general.status?.contains("37 tokens") == true && general.status?.contains("58.2 tok/s") == true
        }
        precondition(general.entries.last?.kind == .user)
        try release("observed-timings")
        try await waitFor("general first chunk", in: general) { general.entries.last?.text == "First " && general.status != nil }
        let generalID = general.entries.last!.id
        try release("general-stream")
        try await waitFor("general completion", in: general) { general.status == nil }
        precondition(general.entries.last?.id == generalID && general.entries.last?.text == "First second.")

        send("general-cancel", to: general)
        try await waitFor("general partial before cancellation", in: general) { general.entries.last?.text == "First " }
        general.cancel(); try release("general-cancel")
        WorkspaceFolder.accessEnabled = false
        send("general-tool", to: general)
        try await waitFor("unsolicited tool rejection", in: general) { general.status == nil }
        precondition(general.entries.last?.kind == .assistant && general.entries.last?.text == "Unexpected tool result.",
                     "expected rejected file tools in general chat: \(general.entries.last?.text ?? "none")")
        precondition(!general.entries.contains { $0.kind == .access })
        WorkspaceFolder.accessEnabled = true
        send("general-followup", to: general)
        try await waitFor("general follow-up", in: general) { general.status == nil }
        precondition(general.entries.filter { $0.kind == .assistant }.map(\.text) == ["First second.", "Unexpected tool result.", "Still here."])
        // /research plans URLs, fetches them through FetchGate and answers from
        // the excerpts. Both proposed addresses are denied locally, so the model
        // sees "unavailable" instead of page text and the transcript says why.
        let deniedBefore = general.entries.filter { $0.kind == .error }.count
        send("/research research widgets", to: general)
        try await waitFor("research answer", in: general) { general.status == nil }
        precondition(general.entries.last?.kind == .assistant && general.entries.last?.text == "No source was reachable. [1]",
                     "research did not synthesize: \(general.entries.map(\.text))")
        precondition(general.entries.filter { $0.kind == .error }.count == deniedBefore + 2,
                     "expected exactly two denied candidate fetches")
        precondition(general.entries.filter { $0.kind == .access }.isEmpty)

        // Import real files, then check what actually crosses the session's loopback API.
        let media = ChatSession(port: port, modelID: "media", modelName: "Media fixture", mode: .general)
        let imageURL = root.appendingPathComponent("diagram.png")
        let picture = NSImage(size: NSSize(width: 500, height: 100), flipped: false) { bounds in
            NSColor.white.setFill(); NSBezierPath(rect: bounds).fill()
            ("Invoice total 47" as NSString).draw(at: NSPoint(x: 20, y: 25), withAttributes: [
                .font: NSFont.systemFont(ofSize: 38), .foregroundColor: NSColor.black])
            return true
        }
        let png = NSBitmapImageRep(data: picture.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        try png.write(to: imageURL)
        let pdfURL = root.appendingPathComponent("invoice.pdf")
        let pdf = PDFDocument()
        pdf.insert(PDFPage(image: picture)!, at: 0) // Scanned PDF: no embedded text.
        precondition(pdf.write(to: pdfURL))
        await media.importAttachments([pdfURL, imageURL])
        precondition(media.attachments.count == 2, media.attachmentError ?? "missing imported attachments")
        precondition(media.sendMessage("attachments-browser-before-send"))
        try await waitFor("browser reply without pending files", in: media) { media.status == nil }
        precondition(media.attachments.count == 2 && media.entries.last?.text == "Media fixture reply.")
        send("attachments-vision", to: media)
        try await waitFor("image and PDF reply", in: media) { media.status == nil }
        precondition(media.attachments.isEmpty && media.entries.last?.text == "Media fixture reply.", "\(media.entries.map(\.text))")
        send("attachments-followup", to: media)
        try await waitFor("visual follow-up", in: media) { media.status == nil }
        media.clear()
        try release("text-only")
        await media.importAttachments([imageURL])
        media.send() // Attachment-only message on a text-only server.
        try await waitFor("image OCR reply", in: media) { media.status == nil }
        precondition(media.attachments.isEmpty && media.entries.contains { $0.kind == .notice && $0.text.contains("extracted text") })
        print("Verified scanned PDF import, image attachment, text-only OCR, follow-up and native draft isolation.")

        send("truncated", to: chat)
        try await waitFor("truncated tool turn", in: chat) { chat.status == nil }
        precondition(chat.entries.last?.kind == .error && chat.entries.filter { $0.kind == .access }.count == 1)
        let expected = "Exact café text.\nSecond line.\n"
        for action in ["off", "deny", "approve", "cancel", "disable", "revoke"] {
            let q = "write-" + action, target = root.appendingPathComponent(q + ".txt")
            if action != "off" { chat.setFileCreation(true) }
            send(q, to: chat)
            try await waitFor(q, in: chat) { chat.pendingFile != nil || chat.status == nil }
            precondition(!FileManager.default.fileExists(atPath: target.path))
            if action == "off" { precondition(chat.pendingFile == nil); continue }
            guard let file = chat.pendingFile, file.name == target.lastPathComponent, file.content == expected else { fatalError("wrong review") }
            chat.decideFile(id: UUID(), allow: true)
            precondition(chat.pendingFile?.id == file.id && !FileManager.default.fileExists(atPath: target.path))
            switch action {
            case "cancel": chat.stopInteraction()
            case "disable":
                WorkspaceFolder.accessEnabled = false
                chat.decideFile(id: file.id, allow: true)
            case "revoke": chat.revoke()
            default: chat.decideFile(id: file.id, allow: action == "approve")
            }
            chat.decideFile(id: file.id, allow: true) // Cannot replay a decision, including after revocation.
            try await waitFor("settled " + q, in: chat) { chat.status == nil }
            if action == "disable" { WorkspaceFolder.accessEnabled = true }
            if action == "approve" {
                let bytes = try Data(contentsOf: target)
                precondition(bytes == Data(expected.utf8))
            } else { precondition(!FileManager.default.fileExists(atPath: target.path)) }
        }
        print("Verified approved creation only, exact bytes, no overwrite, no link traversal, no replay after decline/cancel/revoke.")
        print("Verified streaming, cancellation, and tool handling in workspace and folder-free general sessions, plus research over denied sources.")
    }
}
