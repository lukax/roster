import Darwin
import Foundation

// Standalone: compile alongside workers/splash-worker/EngineLink.swift; no model, engine or bridge.
// A thread plays the engine on the far ends of a real link the way the native transport does:
// stdin made non-blocking, each frame one blocking write to stdout, any refused write fatal.
@main struct SplashLinkTests {
    static func frame(_ kind: UInt16, _ fill: (inout Data) -> Void) -> Data {
        var body = Data(); fill(&body)
        var frame = SplashWire.header(kind, body.count); frame.append(body); return frame
    }
    static func start(_ id: UInt64) -> Data {
        frame(0x101) { $0.integer(id); $0.append(Data(count: 19)) }
    }
    static func tokens(_ id: UInt64, offset: Int) -> Data {
        frame(0x102) { $0.integer(id); $0.integer(UInt32(offset)); $0.integer(UInt32(1)); $0.integer(UInt32(7)); $0.integer(UInt64(offset)) }
    }
    static func done(_ id: UInt64) -> Data {
        frame(0x104) { $0.integer(id); $0.append(Data(count: 54)) }
    }
    static func failure(_ kind: UInt8, _ id: UInt64) -> Data {
        frame(0x105) { $0.integer(kind); $0.integer(UInt8(0)); $0.integer(UInt32(0)); $0.integer(id); $0.append(Data(count: 13)) }
    }

    /// The engine's writeAll: resume a short write, fail on any error, EAGAIN included.
    static func engineWrite(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = write(fd, raw.baseAddress! + sent, raw.count - sent)
                if n > 0 { sent += n } else if !(n < 0 && errno == EINTR) { return false }
            }
            return true
        }
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock(); private var count = 0
        func raise() { lock.withLock { count += 1 } }
        var raised: Int { lock.withLock { count } }
    }

    static func background(_ work: @escaping @Sendable () -> Void) -> DispatchSemaphore {
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread { work(); finished.signal() }
        return finished
    }

    static func collect(_ inbox: SplashInbox, _ id: UInt64, _ count: Int) throws -> [SplashInbox.Frame] {
        var frames = [SplashInbox.Frame]()
        let end = SplashLink.now + 30
        while frames.count < count {
            precondition(SplashLink.now < end, "Request \(id) received \(frames.count) of \(count) frames")
            frames += try inbox.take(id, wait: 1)
        }
        return frames
    }

    static func expect(_ ok: Bool, _ message: @autoclosure () -> String = "Check failed", line: UInt = #line) {
        precondition(ok, message(), line: line)
    }

    static func fails(_ work: () throws -> Void) -> String? {
        do { try work(); return nil } catch { return error.localizedDescription }
    }

    static func main() throws {
        signal(SIGPIPE, SIG_IGN)
        let ends = try SplashLink.open(), link = ends.link, stdin = ends.engineInput, stdout = ends.engineOutput
        expect(fcntl(stdin, F_SETFL, fcntl(stdin, F_GETFL) | O_NONBLOCK) == 0)
        // The root of the engine's death: its non-blocking stdin must leave its stdout blocking.
        expect(fcntl(stdout, F_GETFL) & O_NONBLOCK == 0, "The engine's stdout shares its stdin's file status flags")

        // A request whose client has stalled (nobody takes its frames) while the engine decodes far
        // more than any socket buffer holds: every engine write succeeds and another request is served.
        let failed = Flag(), inbox = SplashInbox(link) { failed.raise() }
        expect(try inbox.open() == 1 && inbox.open() == 2)
        // Only the cache misses are requested, and each reply carries its own span index.
        let asks = frame(0x10b) {
            $0.integer(UInt64(2)); $0.integer(UInt32(2)); $0.integer(UInt32(1)); $0.integer(UInt32(3))
        }
        expect(engineWrite(stdout, asks))
        let ask = try collect(inbox, 2, 1)[0]
        expect(ask.kind == 0x10b)
        var replies = [Int]()
        try SplashWire.respondToPixels(ask.body, imageCount: 4) { Data(repeating: UInt8($0), count: 3072) } send: { h, rgb in
            expect(h.count == 28 && h.field(UInt16.self, 6) == 8 && h.u64(8) == 3084 && h.u64(16) == 2)
            expect(h.u32(24) == Int(rgb[0]))
            replies.append(h.u32(24))
        }
        expect(replies == [1, 3])
        replies.removeAll()
        try SplashWire.respondToPixels(ask.body, imageCount: 4) { $0 == 1 ? Data(count: 3072) : nil } send: { h, _ in
            replies.append(h.u32(24))
        }
        expect(replies == [1], "A cancelled request sent more images")
        for last: UInt8 in [0, 1, 4] {
            var invalid = ask.body; invalid[16] = last
            expect(fails {
                try SplashWire.respondToPixels(invalid, imageCount: 4, pixels: { _ in fatalError("Invalid pixel request") },
                                               send: { _, _ in fatalError("Invalid pixel reply") })
            } == SplashEngineError.frame.localizedDescription)
        }
        let flood = 50_000
        let wrote = Flag()
        let engine = background {
            var ok = engineWrite(stdout, start(1))
            for i in 0..<flood where ok { ok = engineWrite(stdout, tokens(1, offset: i)) }
            for part in [start(2), tokens(2, offset: 0), done(2)] where ok { ok = engineWrite(stdout, part) }
            if ok { wrote.raise() }
        }
        expect(try collect(inbox, 2, 3).map(\.kind) == [0x101, 0x102, 0x104], "The second request did not complete beside a stalled one")
        expect(engine.wait(timeout: .now() + 30) == .success && wrote.raised == 1, "An engine write was refused or blocked")
        let stalled = try collect(inbox, 1, flood + 1)
        expect(stalled.count == flood + 1 && stalled[0].kind == 0x101)
        for (i, frame) in stalled.dropFirst().enumerated() {
            expect(frame.kind == 0x102 && frame.body.u64(0) == 1 && frame.body.u32(8) == i, "Frames left their order")
        }
        expect(try inbox.take(1, wait: 0.05).isEmpty && inbox.silence < 30)

        // A request error ends that request alone.
        expect(engineWrite(stdout, failure(1, 2)) && engineWrite(stdout, tokens(1, offset: flood)))
        expect(try collect(inbox, 2, 1)[0].kind == 0x105 && collect(inbox, 1, 1)[0].body.u32(8) == flood)
        inbox.close(2)
        expect(failed.raised == 0)

        // Request frames travel whole however slowly the engine reads; a reader that has stopped is a timeout.
        var request = Data(count: 4 << 20)
        request.withUnsafeMutableBytes { raw in for i in stride(from: 0, to: raw.count, by: 4093) { raw[i] = UInt8(truncatingIfNeeded: i) } }
        let expected = request
        let read = Flag()
        let reader = background {
            var received = Data(), chunk = [UInt8](repeating: 0, count: 3001)
            while received.count < expected.count {
                let n = Darwin.read(stdin, &chunk, chunk.count)
                if n > 0 { received.append(contentsOf: chunk[..<n]) }
                else if n < 0, errno == EAGAIN { usleep(200) } else if !(n < 0 && errno == EINTR) { return }
            }
            if received == expected { read.raise() }
        }
        try link.write(request, until: SplashLink.now + 30)
        expect(reader.wait(timeout: .now() + 30) == .success && read.raised == 1, "A request frame arrived damaged")
        expect(fails { try link.write(request, until: SplashLink.now + 0.3) } == "Splash engine timed out.")

        // A frame no request owns means the stream cannot be trusted: every request fails, once.
        expect(try inbox.open() == 3)
        expect(engineWrite(stdout, tokens(9, offset: 0)))
        expect(fails { _ = try collect(inbox, 3, 1) } == SplashEngineError.frame.localizedDescription)
        expect(fails { _ = try inbox.take(1, wait: 1) } != nil && fails { _ = try inbox.open() } != nil)
        usleep(50_000); expect(failed.raised == 1)
        close(stdin); close(stdout)

        // Cancellation: the wait for the engine's acknowledgement starts once CANCEL is written,
        // however long that write waited behind another request's frame; CANCEL goes out once; and
        // an engine still serving another request is not declared unresponsive.
        var cancel = SplashCancel(), writes = 0
        expect(!cancel.unanswered(silence: 60, patience: 0.2))
        cancel.send { usleep(400_000); writes += 1 }
        expect(!cancel.unanswered(silence: 60, patience: 0.2), "The acknowledgement wait ran while CANCEL waited to be written")
        cancel.send { writes += 1 }
        expect(writes == 1, "CANCEL was sent twice")
        usleep(250_000)
        expect(!cancel.unanswered(silence: 0.1, patience: 0.2), "An engine serving another request was declared unresponsive")
        expect(cancel.unanswered(silence: 0.3, patience: 0.2))

        // An engine that reports itself unhealthy, one that exits, and a stop from this side: each is
        // noticed at once. Until then the reader of an idle engine sleeps, with no clock to look at.
        for end in 0..<3 {
            let ends = try SplashLink.open(), failed = Flag(), inbox = SplashInbox(ends.link) { failed.raise() }
            expect(try inbox.open() == 1)
            expect(try inbox.take(1, wait: 0.05).isEmpty)
            if end == 0 {
                let before = wakeups()
                usleep(1_000_000)
                expect(wakeups() - before <= 4, "An idle reader woke the process \(wakeups() - before) times in a second")
            }
            let began = SplashLink.now
            switch end {
            case 0: expect(engineWrite(ends.engineOutput, failure(2, 1)))
            case 1: close(ends.engineInput); close(ends.engineOutput)
            default: ends.link.shutdown()
            }
            let message = fails { _ = try collect(inbox, 1, 1) }
            expect(SplashLink.now - began < 0.5, "The reader noticed after \(SplashLink.now - began) s")
            expect(message == (end == 0 ? "The native Splash engine reported an unhealthy session." : "Lost the bundled Splash engine connection."), message ?? "no failure")
            usleep(50_000); expect(failed.raised == 1)
            if end != 1 { close(ends.engineInput); close(ends.engineOutput) }
        }
        print("Splash engine link: stalled reader, routing, whole frames, cancellation, idle sleep and failures passed")
    }

    /// How often a timer or an interrupt has woken this process, as Activity Monitor counts idle wake-ups.
    static func wakeups() -> UInt64 {
        var info = rusage_info_v2()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0) }
        }
        precondition(status == 0, "proc_pid_rusage failed")
        return info.ri_interrupt_wkups + info.ri_pkg_idle_wkups
    }
}
