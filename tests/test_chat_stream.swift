import AppKit
import Combine
import PDFKit

@main struct ChatStreamCheck {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]!, isDirectory: true)
        let port = Int(CommandLine.arguments[1])!
        let shared = root.appendingPathComponent("Models/shared", isDirectory: true)
        let storeRoot = root.appendingPathComponent("history-fixture", isDirectory: true)
        let store = ChatHistory(root: storeRoot)
        func session(_ mode: ChatSession.Mode, id: String = "model-a") -> ChatSession {
            ChatSession(port: port, modelID: id, modelName: "Stream check", mode: mode, history: store)
        }
        let legacy = storeRoot.appendingPathComponent("history")
        let legacyJournal = legacy.appendingPathComponent("model-a.jsonl")
        let legacySnapshots = legacy.appendingPathComponent("model-a")
        try FileManager.default.createDirectory(at: legacySnapshots, withIntermediateDirectories: true)
        try Data(#"{"question":"private legacy question","answer":"private Workspace reply"}"#.utf8).write(to: legacyJournal)
        let legacySnapshot = #"{"id":"deadbeef","title":"private legacy snapshot","updatedAt":0,"entries":[{"question":"private","answer":"private"}]}"#
        try Data(legacySnapshot.utf8).write(to: legacySnapshots.appendingPathComponent("deadbeef.json"))
        // macOS may retain command-line app preferences across isolated test homes.
        let fixtureKeys = ["WorkspaceFolderGrant.model-a", "WorkspaceFolderGrant.model-b", "WorkspaceFolderAccessEnabled"]
        for key in fixtureKeys { UserDefaults.standard.removeObject(forKey: key) }
        defer { for key in fixtureKeys { UserDefaults.standard.removeObject(forKey: key) } }
        let generalFirst = session(.general)
        let configured = WorkspaceFolder.configuredPath(modelID: "model-a")
        precondition(generalFirst.folder == nil && configured == shared.path,
                     "Expected \(shared.path), configured \(configured ?? "none"), access \(WorkspaceFolder.accessEnabled)")
        precondition(!FileManager.default.fileExists(atPath: shared.path))
        WorkspaceFolder.accessEnabled = false
        let disabled = session(.workspace)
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
        let chat = session(.workspace)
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
        precondition(chat.blocksUpdateRestart, "A partial reply must not be interrupted")
        let firstID = chat.entries.last!.id
        try release("stream")
        try await waitFor("answer", in: chat) { chat.status == nil }
        precondition(chat.entries.last?.text == "First second." && chat.entries.last?.id == firstID && chat.entries.count == 2)
        precondition(!chat.blocksUpdateRestart, "A finished transcript is idle")
        send("cancel", to: chat)
        try await waitFor("partial before cancellation", in: chat) { chat.entries.last?.text == "First " }
        chat.cancel(); try release("cancel")
        send("tool", to: chat)
        try await waitFor("tool result", in: chat) { chat.status == nil }
        precondition(chat.entries.last?.text == "Read the Swift source." && chat.entries.filter { $0.kind == .access }.count == 1)
        precondition(chat.entries.filter { $0.kind == .assistant }.map(\.text) == ["First second.", "Read the Swift source."])
        await chat.manageHistory(.save)
        guard let workspaceSnapshot = chat.savedSessions.first, workspaceSnapshot.turnCount == 2 else {
            fatalError("Workspace snapshot included a canceled turn, or failed: \(chat.historyFeedback ?? "")")
        }

        // The same persisted grant is available to a new workspace, never to a general session.
        let restored = session(.workspace)
        precondition(restored.folder?.name == root.lastPathComponent)
        await restored.refreshSavedSessions()
        precondition(restored.savedSessions == [workspaceSnapshot])
        await restored.manageHistory(.restore(workspaceSnapshot.id))
        precondition(restored.entries.last?.text == "Read the Swift source." && restored.entries.last?.blocks != nil)
        restored.invalidate()

        func parallelContract(_ tag: String) -> String {
            """
            Use integer arithmetic.

            def doubled(n: int) -> int: # \(tag): return twice the input.
            def squared(n: int) -> int: # Return the square.
            """
        }
        for scenario in ["success", "failure"] {
            let workers = session(.workspace)
            precondition(workers.folder?.path == root.path)
            let tag = "chat-parallel-" + scenario
            var visibleAnswers: [String] = []
            let observation = workers.$entries.sink { entries in
                if let entry = entries.last, entry.kind == .assistant { visibleAnswers.append(entry.text) }
            }
            defer { observation.cancel() }
            send("/parallel\n\n" + parallelContract(tag) + "  \n", to: workers)
            // The server finishes squared only while doubled is in flight. Don't
            // let doubled finish until the transcript has been observed here.
            let secondDone = root.appendingPathComponent(tag + "-second-done").path
            try await waitFor(tag + " concurrent workers", in: workers) {
                FileManager.default.fileExists(atPath: secondDone) || workers.status == nil
            }
            precondition(workers.status != nil && visibleAnswers.isEmpty, "\(workers.entries.map(\.text))")
            try release(tag + "-release-first")
            try await waitFor(tag + " settled", in: workers) { workers.status == nil }
            if scenario == "success" {
                guard let answer = workers.entries.last, answer.kind == .assistant else { fatalError("Missing parallel preview") }
                precondition(visibleAnswers == [answer.text])
                let fences = answer.text.components(separatedBy: "```")
                precondition(fences.count == 3 && fences[1].split(separator: "\n") == [
                    "python", "def doubled(n: int) -> int:", "    return n * 2",
                    "def squared(n: int) -> int:", "    return n * n"
                ], answer.text)
            } else {
                precondition(visibleAnswers.isEmpty && workers.entries.last?.kind == .error)
                precondition(!workers.entries.contains { $0.text.contains("return n *") })
            }
        }
        let invalidParallel = session(.workspace)
        send("/parallel\ndef alone(n: int) -> int: # chat-parallel-invalid: return the input.", to: invalidParallel)
        try await waitFor("invalid parallel contract", in: invalidParallel) { invalidParallel.status == nil }
        precondition(invalidParallel.entries.last?.kind == .error || invalidParallel.entries.last?.kind == .notice)
        let generalParallel = session(.general)
        send("/parallel\n" + parallelContract("chat-parallel-general"), to: generalParallel)
        try await waitFor("general parallel refusal", in: generalParallel) { generalParallel.status == nil }
        precondition(generalParallel.entries.last?.kind == .error || generalParallel.entries.last?.kind == .notice)
        precondition(generalParallel.entries.last?.text.localizedCaseInsensitiveContains("workspace") == true)

        let otherRoot = root.appendingPathComponent("other-scope")
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: false)
        let other = session(.workspace, id: "model-b")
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
        let paused = session(.workspace)
        precondition(paused.folder == nil && chat.folder == nil && WorkspaceFolder.configuredPath(modelID: "model-a") == nil)
        precondition((try? saved.read("Example.swift")) == nil && (try? saved.list(".")) == nil)
        do { try saved.createNewTextFile(name: "blocked.md", content: "blocked"); fatalError("created while disabled") } catch {}
        do { try paused.approveFolder(shared); fatalError("changed saved grant while disabled") } catch {}
        paused.invalidate()
        WorkspaceFolder.accessEnabled = true
        let resumed = session(.workspace)
        let resumedSource = try resumed.folder?.read("Example.swift")
        precondition(resumed.folder?.path == root.path && !resumed.allowsFileCreation && resumedSource == source)
        resumed.invalidate()
        let reopened = session(.workspace, id: "model-b")
        precondition(reopened.folder == nil, "revocation must survive reopening Workspace")
        try reopened.approveFolder(shared)
        precondition(reopened.folder?.path == shared.path)
        print("Verified separate grants for models with the same name; parent paths, absolute paths, symlinks and hard links denied.")
        let general = session(.general)
        await general.refreshSavedSessions()
        await general.manageHistory(.restore(nil))
        precondition(general.savedSessions.isEmpty && general.entries.isEmpty, "Unscoped or Workspace history leaked to general chat")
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
        let media = session(.general, id: "media")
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
        precondition(media.blocksUpdateRestart, "Unsent attachments must survive an idle update")
        precondition(media.sendMessage("attachments-browser-before-send"))
        try await waitFor("browser reply without pending files", in: media) { media.status == nil }
        precondition(media.attachments.count == 2 && media.entries.last?.text == "Media fixture reply.")
        send("attachments-vision", to: media)
        try await waitFor("image and PDF reply", in: media) { media.status == nil }
        precondition(media.attachments.isEmpty && media.entries.last?.text == "Media fixture reply.", "\(media.entries.map(\.text))")
        send("attachments-followup", to: media)
        try await waitFor("visual follow-up", in: media) { media.status == nil }
        await media.manageHistory(.save)
        guard let mediaSnapshot = media.savedSessions.first else { fatalError("Missing attachment snapshot") }
        await media.manageHistory(.restore(mediaSnapshot.id))
        send("attachments-restored", to: media)
        try await waitFor("restored attachment follow-up", in: media) { media.status == nil }
        media.clear()
        try release("text-only")
        await media.importAttachments([imageURL])
        media.send() // Attachment-only message on a text-only server.
        try await waitFor("image OCR reply", in: media) { media.status == nil }
        precondition(media.attachments.isEmpty && media.entries.contains { $0.kind == .notice && $0.text.contains("extracted text") })
        print("Verified scanned PDF import, image attachment, text-only OCR, follow-up and native draft isolation.")

        general.clear()
        for index in 0..<12 {
            precondition(general.sendMessage("history-\(index)"))
            try await waitFor("history turn \(index)", in: general) { general.status == nil }
        }
        general.draft = "unsent private note"
        precondition(general.blocksUpdateRestart, "An unsent native draft must survive an idle update")
        await general.importAttachments([outside])
        let attachmentIDs = general.attachments.map(\.id)
        precondition(!attachmentIDs.isEmpty && general.sendMessage("history-stream"))
        try await waitFor("partial history turn", in: general) { general.entries.last?.text == "First " }
        await general.manageHistory(.save)
        guard let snapshot = general.savedSessions.first, snapshot.title == "history-0", snapshot.turnCount == 12 else {
            fatalError("Snapshot lost completed turns or included a partial reply: \(general.historyFeedback ?? "")")
        }
        let markdown = general.exportMarkdown()
        precondition(markdown.contains("history-0") && markdown.contains("**history-11**") && !markdown.contains("history-stream"))
        precondition(!markdown.contains(general.draft) && !markdown.contains(outside.lastPathComponent))
        var browserTime = ContinuousClock.now
        let browser = SharedWebChat(now: { browserTime })
        let oldURL = try await browser.url(for: general)
        func browserState(_ url: URL, since: String? = nil) async throws -> (Int, String) {
            let query = since.map { "?since=" + $0 } ?? ""
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(url.port!)/state" + query)!)
            req.setValue("Bearer " + url.fragment!, forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: req)
            return ((response as! HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
        }
        let (code, visible) = try await browserState(oldURL)
        precondition(code == 200 && visible.contains("history-11") && !visible.contains(general.historyFeedback!)
                     && !visible.contains(general.draft) && !visible.contains(outside.lastPathComponent))
        guard let json = try JSONSerialization.jsonObject(with: Data(visible.utf8)) as? [String: Any],
              let revision = json["revision"] as? String else { fatalError("Missing browser revision") }
        browserTime += .seconds(3600)
        precondition(!browser.blocksUpdateRestart, "A stale browser grant cannot veto updates indefinitely")
        browser.suspendedForUpdate = true
        let (suspended, _) = try await browserState(oldURL)
        precondition(suspended == 503 && !browser.blocksUpdateRestart, "Do not admit browser work during update handoff")
        browser.suspendedForUpdate = false
        let (unchanged, _) = try await browserState(oldURL, since: revision)
        precondition(unchanged == 204 && browser.blocksUpdateRestart, "A polling browser is active even without transcript changes")
        try release("history-stream")
        try await waitFor("complete history stream", in: general) { general.status == nil }
        precondition(general.entries.count == 26 && Set(general.entries.map(\.id)).count == 26)
        await general.manageHistory(.restore(snapshot.id))
        let (expired, _) = try await browserState(oldURL)
        precondition(expired == 410 && general.entries.count == 24 && general.entries.first?.text == "history-0"
                     && general.entries.last?.blocks != nil && general.attachments.map(\.id) == attachmentIDs
                     && general.draft == "unsent private note")
        precondition(!browser.blocksUpdateRestart, "A retired conversation no longer has a live browser")
        await general.manageHistory(.delete(snapshot.id))
        let savedGeneral = session(.general)
        await savedGeneral.refreshSavedSessions()
        await savedGeneral.manageHistory(.restore(nil))
        precondition(savedGeneral.savedSessions.isEmpty && savedGeneral.entries.last?.text == "First second."
                     && !savedGeneral.entries.contains { $0.text == "Read the Swift source." })
        let replacedURL = try await browser.url(for: savedGeneral)
        savedGeneral.invalidate()
        await savedGeneral.manageHistory(.restore(nil))
        let (replaced, _) = try await browserState(replacedURL)
        precondition(replaced == 410 && savedGeneral.entries.isEmpty)
        do { _ = try await browser.url(for: chat); fatalError("Shared Workspace with browser") } catch {}

        // A non-directory parent makes saving fail without relying on chmod or the current user's privileges.
        let failed = ChatSession(port: port, modelID: "failure", modelName: "Storage error", mode: .general,
                                 history: ChatHistory(root: outside))
        precondition(failed.sendMessage("history-failure"))
        try await waitFor("unwritable history", in: failed) { failed.status == nil }
        await failed.manageHistory(.save)
        precondition(failed.historyFeedback?.contains("Couldn’t save snapshot") == true && failed.entries.count == 2)

        send("truncated", to: chat)
        try await waitFor("truncated tool turn", in: chat) { chat.status == nil }
        precondition(chat.entries.last?.kind == .error && chat.entries.filter { $0.kind == .access }.count == 1)
        let expected = "Exact café text.\nSecond line.\n"
        for action in ["off", "deny", "approve", "cancel", "disable", "revoke"] {
            let q = "write-" + action, target = root.appendingPathComponent(q + ".txt")
            let notes = root.appendingPathComponent(q + ".md")
            if action != "off" { chat.setFileCreation(true) }
            send(q, to: chat)
            try await waitFor(q, in: chat) { chat.pendingReview != nil || chat.status == nil }
            precondition(!FileManager.default.fileExists(atPath: target.path) && !FileManager.default.fileExists(atPath: notes.path))
            if action == "off" { precondition(chat.pendingReview == nil); continue }
            guard let review = chat.pendingReview, review.files.map(\.name) == [target.lastPathComponent, notes.lastPathComponent],
                  review.files.map(\.content) == [expected, "# Notes\n"] else { fatalError("wrong review") }
            precondition(chat.blocksUpdateRestart, "Waiting for file approval is an unfinished turn")
            chat.decideFiles(id: UUID(), allow: true)
            precondition(chat.pendingReview?.id == review.id && !FileManager.default.fileExists(atPath: target.path))
            switch action {
            case "cancel": chat.stopInteraction()
            case "disable":
                WorkspaceFolder.accessEnabled = false
                chat.decideFiles(id: review.id, allow: true)
            case "revoke": chat.revoke()
            default: chat.decideFiles(id: review.id, allow: action == "approve")
            }
            chat.decideFiles(id: review.id, allow: true) // Cannot replay a decision, including after revocation.
            if action == "approve" {
                try await waitFor("changed batch", in: chat) { chat.pendingReview != nil || chat.status == nil }
                let later = root.appendingPathComponent("later.md")
                guard let next = chat.pendingReview, next.id != review.id,
                      next.files.map(\.name) == [target.lastPathComponent, later.lastPathComponent],
                      next.files.allSatisfy({ $0.content == "Changed proposal" }) else { fatalError("missing second review") }
                chat.decideFiles(id: review.id, allow: true)
                precondition(chat.pendingReview?.id == next.id && !FileManager.default.fileExists(atPath: later.path))
                chat.decideFiles(id: next.id, allow: true)
                let added = try Data(contentsOf: later), markdown = try Data(contentsOf: notes)
                precondition(added == Data("Changed proposal".utf8) && markdown == Data("# Notes\n".utf8))
            }
            try await waitFor("settled " + q, in: chat) { chat.status == nil }
            if action == "disable" { WorkspaceFolder.accessEnabled = true }
            if action == "approve" {
                let bytes = try Data(contentsOf: target)
                precondition(bytes == Data(expected.utf8))
            } else { precondition(!FileManager.default.fileExists(atPath: target.path)) }
        }
        // A new approval for the identical path is still a new permission. The old grant is not recoverable here.
        try chat.approveFolder(root)
        await chat.refreshSavedSessions()
        await chat.manageHistory(.restore(nil))
        precondition(chat.savedSessions.isEmpty && chat.entries.isEmpty)
        await chat.manageHistory(.restore(workspaceSnapshot.id))
        precondition(chat.entries.isEmpty && chat.historyFeedback?.contains("Couldn’t restore") == true)

        await general.manageHistory(.save)
        let oldScope = ChatHistory.Scope.workspace(saved.grantID)
        let retainedWorkspace = try await store.sessions("model-a", oldScope)
        precondition(!retainedWorkspace.isEmpty)
        await general.manageHistory(.clear)
        let oldTurns = try await store.recent("model-a", oldScope)
        let oldSnapshots = try await store.sessions("model-a", oldScope)
        let generalTurns = try await store.recent("model-a", .general)
        let generalSnapshots = try await store.sessions("model-a", .general)
        let otherModel = try await store.recent("media", .general)
        precondition(oldTurns.isEmpty && oldSnapshots.isEmpty && generalTurns.isEmpty && generalSnapshots.isEmpty
                     && !otherModel.isEmpty && !FileManager.default.fileExists(atPath: legacyJournal.path)
                     && !FileManager.default.fileExists(atPath: legacySnapshots.path))
        precondition(general.entries.count == 24 && general.draft == "unsent private note" && general.attachments.map(\.id) == attachmentIDs)

        // Context reload snapshot: preserves completed turns, draft, and attachments across worker restart
        // while minting a fresh conversationID and enforcing mode + Workspace grant isolation.
        let generalSnap = general.snapshotForReload()
        precondition(generalSnap != nil && generalSnap!.hasContent && generalSnap!.turns.count >= 1)
        let reloadedGeneral = session(.general)
        precondition(reloadedGeneral.conversationID != general.conversationID)
        reloadedGeneral.restoreReloadSnapshot(generalSnap!, notice: "Model restarted with updated context window.")
        precondition(reloadedGeneral.hasCompletedTurns && reloadedGeneral.draft == "unsent private note"
                     && reloadedGeneral.attachments.map(\.id) == attachmentIDs
                     && reloadedGeneral.entries.last?.kind == .notice
                     && reloadedGeneral.entries.last?.text == "Model restarted with updated context window.")
        reloadedGeneral.invalidate()

        chat.draft = "workspace unsent draft"
        chat.setFileCreation(true)
        let wsSnap = chat.snapshotForReload()
        precondition(wsSnap != nil && wsSnap!.mode == .workspace && wsSnap!.grantID == chat.folder?.grantID && wsSnap!.allowsFileCreation)
        let wrongMode = session(.general)
        wrongMode.restoreReloadSnapshot(wsSnap!, notice: "Should not apply")
        precondition(wrongMode.entries.isEmpty && wrongMode.draft.isEmpty)
        wrongMode.invalidate()
        let reloadedWS = session(.workspace)
        reloadedWS.restoreReloadSnapshot(wsSnap!, notice: "Model restarted with updated context window.")
        precondition(reloadedWS.draft == "workspace unsent draft" && reloadedWS.allowsFileCreation)
        reloadedWS.invalidate()
        let otherWS = session(.workspace, id: "model-b")
        otherWS.restoreReloadSnapshot(wsSnap!, notice: "Should not apply")
        precondition(otherWS.draft.isEmpty && !otherWS.allowsFileCreation)
        otherWS.invalidate()

        print("Verified scoped history, complete snapshots, Markdown export, browser expiry, deletion, and draft isolation.")
        print("Verified approved creation only, exact bytes, no overwrite, no link traversal, no replay after decline/cancel/revoke.")
        print("Verified streaming, cancellation, and tool handling in workspace and folder-free general sessions, plus research over denied sources.")
    }
}
