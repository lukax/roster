import Foundation

@main struct ChatStreamCheck {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]!, isDirectory: true)
        let port = Int(CommandLine.arguments[1])!
        let chat = ChatSession(port: port, modelID: "model-a", modelName: "Stream check", mode: .workspace)
        try "fixture note".write(to: root.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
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
        precondition(chat.entries.last?.text == "Read the note." && chat.entries.filter { $0.kind == .access }.count == 1)
        precondition(chat.entries.filter { $0.kind == .assistant }.map(\.text) == ["First second.", "Read the note."])

        // The same persisted grant is available to a new workspace, never to a general session.
        let restored = ChatSession(port: port, modelID: "model-a", modelName: "Stream check", mode: .workspace)
        precondition(restored.folder?.name == root.lastPathComponent)
        restored.invalidate()
        let otherRoot = root.appendingPathComponent("other-scope")
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: false)
        let other = ChatSession(port: port, modelID: "model-b", modelName: "Stream check", mode: .workspace)
        precondition(other.folder == nil, "a different model inherited the persisted grant")
        try other.approveFolder(otherRoot)
        guard let limited = other.folder else { fatalError("missing isolated grant") }
        let outside = root.appendingPathComponent("note.txt")
        try FileManager.default.createSymbolicLink(at: otherRoot.appendingPathComponent("linked-file"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: otherRoot.appendingPathComponent("linked-dir"), withDestinationURL: root)
        try FileManager.default.linkItem(at: outside, to: otherRoot.appendingPathComponent("hard-link"))
        for path in ["../note.txt", outside.path, "linked-file", "linked-dir/note.txt", "hard-link"] {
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
        precondition(original == "Original" && untouched == "fixture note")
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
        precondition(WorkspaceFolder.savedPath(modelID: "model-b") == nil && WorkspaceFolder.savedPath(modelID: "model-a") == root.path)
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
        send("general-tool", to: general)
        try await waitFor("unsolicited tool rejection", in: general) { general.status == nil }
        precondition(general.entries.last?.kind == .assistant && general.entries.last?.text == "Unexpected tool result.",
                     "expected rejected file tools in general chat: \(general.entries.last?.text ?? "none")")
        precondition(!general.entries.contains { $0.kind == .access })
        send("general-followup", to: general)
        try await waitFor("general follow-up", in: general) { general.status == nil }
        precondition(general.entries.filter { $0.kind == .assistant }.map(\.text) == ["First second.", "Unexpected tool result.", "Still here."])

        send("truncated", to: chat)
        try await waitFor("truncated tool turn", in: chat) { chat.status == nil }
        precondition(chat.entries.last?.kind == .error && chat.entries.filter { $0.kind == .access }.count == 1)
        let expected = "Exact café text.\nSecond line.\n"
        for action in ["off", "deny", "approve", "cancel", "revoke"] {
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
            case "revoke": chat.revoke()
            default: chat.decideFile(id: file.id, allow: action == "approve")
            }
            chat.decideFile(id: file.id, allow: true) // Cannot replay a decision, including after revocation.
            try await waitFor("settled " + q, in: chat) { chat.status == nil }
            if action == "approve" {
                let bytes = try Data(contentsOf: target)
                precondition(bytes == Data(expected.utf8))
            } else { precondition(!FileManager.default.fileExists(atPath: target.path)) }
        }
        print("Verified approved creation only, exact bytes, no overwrite, no link traversal, no replay after decline/cancel/revoke.")
        print("Verified streaming, cancellation, and tool handling in workspace and folder-free general sessions.")
    }
}
