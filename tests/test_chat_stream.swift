import Foundation

@main struct ChatStreamCheck {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]!, isDirectory: true)
        let chat = WorkspaceChat(port: Int(CommandLine.arguments[1])!, modelName: "Stream check")
        try "fixture note".write(to: root.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
        try chat.approveFolder(root)
        defer { chat.revoke() }

        func send(_ question: String) { chat.draft = question; chat.send() }
        func waitFor(_ label: String, _ done: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while !done() {
                if ContinuousClock.now > deadline { fatalError("Timed out: \(label); \(chat.entries.map(\.text))") }
                try await Task.sleep(for: .milliseconds(3))
            }
        }
        func release(_ label: String) throws { try Data().write(to: root.appendingPathComponent(label)) }
        if CommandLine.arguments.contains("--live") {
            let start = ContinuousClock.now
            send("Without using tools, count from one to twenty in English words. Reply with only the list.")
            try await waitFor("first live answer") { chat.entries.last?.kind == .assistant || chat.status == nil }
            guard let first = chat.entries.last, first.kind == .assistant else { fatalError("No answer: \(chat.entries.last?.text ?? "")") }
            let preview = start.duration(to: .now), chars = first.text.count
            try await waitFor("complete live answer") { chat.status == nil }
            guard let final = chat.entries.last, final.id == first.id, final.text.count >= chars else { fatalError("Lost answer") }
            print("Live workspace: first visible \(chars) characters at \(preview); complete \(final.text.count) characters at \(start.duration(to: .now)).")
            return
        }
        send("stream")
        try await waitFor("first visible chunk before completion") { chat.entries.last?.text == "First " && chat.status != nil }
        let firstID = chat.entries.last!.id
        try release("stream")
        try await waitFor("answer") { chat.status == nil }
        precondition(chat.entries.last?.text == "First second." && chat.entries.last?.id == firstID && chat.entries.count == 2)
        send("cancel")
        try await waitFor("partial before cancellation") { chat.entries.last?.text == "First " }
        chat.cancel(); try release("cancel")
        send("tool")
        try await waitFor("tool result") { chat.status == nil }
        precondition(chat.entries.last?.text == "Read the note." && chat.entries.filter { $0.kind == .access }.count == 1)
        precondition(chat.entries.filter { $0.kind == .assistant }.map(\.text) == ["First second.", "Read the note."])
        send("truncated")
        try await waitFor("truncated tool turn") { chat.status == nil }
        precondition(chat.entries.last?.kind == .error && chat.entries.filter { $0.kind == .access }.count == 1)
        print("Verified early visible text, stable final bubble, cancellation, fragmented tool calls, and no file access on a truncated stream.")
    }
}
