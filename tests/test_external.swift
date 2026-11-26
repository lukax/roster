import Foundation

// swiftc ExternalTransfer.swift tests/test_external.swift -o /tmp/test-external && /tmp/test-external
@main struct ExternalTransferTest {
    struct Failure: Error { let message: String; init(_ message: String) { self.message = message } }

    static func main() throws {
        let fm = FileManager.default
        let model = fm.temporaryDirectory.appendingPathComponent("external test \(UUID())")
        let cache = model.appendingPathComponent(".cache/huggingface/download/subdir")
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: model) }
        let partial = cache.appendingPathComponent("test.incomplete")
        try Data().write(to: partial)
        func state() -> ExternalTransfer.State? { ExternalTransfer.state(modelDirectory: model, partialFiles: [partial]) }
        func pause(_ value: Bool) throws { try ExternalTransfer.setPaused(value, modelDirectory: model, partialFiles: [partial]) }
        func refused() throws {
            guard state() == nil else { throw Failure("Unverified writer was advertised") }
            do { try pause(true) } catch { return }
            throw Failure("Unverified writer accepted a pause request")
        }
        func expect(_ wanted: ExternalTransfer.State) throws {
            for _ in 0..<40 {
                if state() == wanted { return }
                Thread.sleep(forTimeInterval: 0.025)
            }
            throw Failure("Expected writer state: \(wanted)")
        }
        func withHolder(_ directoryArgument: String, _ mode: String, _ body: () throws -> Void) throws {
            // The supervisor never opens the partial; closing its input kills/reaps its own
            // unreaped child. Even a failing test cannot leave the fixture writer suspended.
            let script = """
            import os, signal, sys
            child = os.fork()
            if child == 0:
                with open(sys.argv[2], sys.argv[3]) as file:
                    print('1', end='', flush=True)
                    while True: signal.pause()
            os.close(sys.stdout.fileno())
            try:
                sys.stdin.buffer.read()
            finally:
                os.kill(child, signal.SIGKILL)
                os.waitpid(child, 0)
            """
            let process = Process(), control = Pipe(), ready = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-c", script, directoryArgument, partial.path, mode]
            process.standardInput = control; process.standardOutput = ready
            try process.run()
            defer { control.fileHandleForWriting.closeFile(); process.waitUntilExit() }
            guard ready.fileHandleForReading.readData(ofLength: 1) == Data("1".utf8) else { throw Failure("Fixture writer did not start") }
            try body()
        }

        try refused()
        try withHolder(model.path + "-lookalike", "ab", refused)
        try withHolder(model.path, "rb", refused)
        try withHolder(model.path, "ab") {
            try expect(.running)
            try withHolder(model.path, "ab", refused)
            try pause(true); try expect(.paused); try pause(true)
            try pause(false); try expect(.running); try pause(false)
            // The writer still holds the old inode; a stale path is not proof of ownership.
            try fm.moveItem(at: partial, to: cache.appendingPathComponent("renamed"))
            try Data().write(to: partial)
            try refused()
        }
        try refused()
        print("External writer control passed")
    }
}
