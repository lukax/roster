import Darwin
import Foundation

enum SplashEngineError: LocalizedError {
    case invalid(String), transport(String), cancelled

    var errorDescription: String? {
        switch self {
        case let .invalid(message), let .transport(message): return message
        case .cancelled: return "Splash request cancelled."
        }
    }
    static var frame: Self { .transport("Invalid response from the bundled Splash engine.") }
}

extension Data {
    mutating func integer<T: FixedWidthInteger>(_ value: T) {
        var n = value.littleEndian
        Swift.withUnsafeBytes(of: &n) { append(contentsOf: $0) }
    }
    func field<T: FixedWidthInteger>(_ type: T.Type, _ offset: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
    func u32(_ i: Int) -> Int { Int(field(UInt32.self, i)) }
    func u64(_ i: Int) -> UInt64 { field(UInt64.self, i) }
}

/// The worker's ends of the engine's two one-way channels: one feeds its stdin, one drains its
/// stdout. They are separate sockets because the engine makes its stdin non-blocking, and that flag
/// belongs to the open file, not the descriptor: one socket duplicated to both made its stdout
/// non-blocking too, and the engine exits on the first write a full buffer refuses.
/// Lifecycle methods may run concurrently with a transfer. Never close/reuse a descriptor while
/// another thread can be in poll/read/write; shutdown wakes it, deinit closes it.
final class SplashLink: @unchecked Sendable {
    private let input: Int32, output: Int32

    private init(input: Int32, output: Int32) { self.input = input; self.output = output }

    /// A link and the engine's ends of it, which the caller closes once the child holds them.
    static func open() throws -> (link: SplashLink, engineInput: Int32, engineOutput: Int32) {
        var toEngine: [Int32] = [-1, -1], fromEngine: [Int32] = [-1, -1]
        var failed = socketpair(AF_UNIX, SOCK_STREAM, 0, &toEngine) < 0 || socketpair(AF_UNIX, SOCK_STREAM, 0, &fromEngine) < 0
        var enabled: Int32 = 1
        for fd in toEngine + fromEngine where !failed { failed = fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 }
        failed = failed || fcntl(toEngine[0], F_SETFL, O_NONBLOCK) < 0 || fcntl(fromEngine[0], F_SETFL, O_NONBLOCK) < 0 ||
            setsockopt(toEngine[0], SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) < 0
        guard !failed else {
            let error = errno
            for fd in toEngine + fromEngine where fd >= 0 { close(fd) }
            throw SplashEngineError.transport("Could not open the Splash engine channels (\(error)).")
        }
        return (SplashLink(input: toEngine[0], output: fromEngine[0]), toEngine[1], fromEngine[1])
    }

    deinit { close(input); close(output) }

    /// Ends both directions: the engine reads EOF, its normal shutdown, and a blocked transfer here fails.
    func shutdown() { _ = Darwin.shutdown(input, SHUT_RDWR); _ = Darwin.shutdown(output, SHUT_RDWR) }

    static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) * 1e-9 }

    private func transfer(_ buffer: UnsafeMutableRawBufferPointer, writing: Bool, until: Double) throws {
        let fd = writing ? input : output
        var transferred = 0
        while transferred < buffer.count {
            guard Self.now < until else { throw SplashEngineError.transport("Splash engine timed out.") }
            let next = buffer.baseAddress!.advanced(by: transferred), remaining = buffer.count - transferred
            let count = writing ? Darwin.write(fd, next, remaining) : Darwin.read(fd, next, remaining)
            if count > 0 { transferred += count; continue }
            if count < 0, errno == EINTR { continue }
            guard count < 0, errno == EAGAIN || errno == EWOULDBLOCK else {
                throw SplashEngineError.transport("Lost the bundled Splash engine connection.")
            }
            // Sleep until the socket is ready or the deadline; a reader with no deadline sleeps until
            // there is something to read. `shutdown` and the engine's exit both wake it.
            let wait = until.isInfinite ? -1 : Int32(min(max((until - Self.now) * 1000, 1), 60_000))
            var event = pollfd(fd: fd, events: Int16(writing ? POLLOUT : POLLIN), revents: 0)
            if poll(&event, 1, wait) < 0, errno != EINTR { throw SplashEngineError.transport("Splash socket wait failed.") }
        }
    }

    func read(count: Int, until: Double) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { try transfer($0, writing: false, until: until) }
        return data
    }
    /// A frame is written whole or the link is unusable: the caller stops the engine when this throws.
    func write(_ data: Data, until: Double) throws {
        try data.withUnsafeBytes { try transfer(UnsafeMutableRawBufferPointer(mutating: $0), writing: true, until: until) }
    }
}

/// SPLH v20 with the high bit marking Roster's elapsed-microseconds field on TOKENS.
/// The wire count, not emitted Strings or callback count, measures the decode.
enum SplashWire {
    static let version: UInt16 = 0x8000 | 20
    static let magic: UInt32 = 0x484c5053 // SPLH
    static let maxImages = 1024
    // A pixel frame writes the original RGB buffer under the same lock, not a second copy.
    static func header(_ kind: UInt16, _ size: Int, trailingBytes: Int = 0) -> Data {
        var data = Data(capacity: size + 16)
        data.integer(magic); data.integer(version); data.integer(kind); data.integer(UInt64(size + trailingBytes))
        return data
    }
    // The engine may ask for a subset on each resume. Validate all indices before replying;
    // a cancellation between images ends the reply without ever splitting a frame.
    static func respondToPixels(_ body: Data, imageCount: Int, pixels: (Int) throws -> Data?,
                                send: (Data, Data) throws -> Void) throws {
        guard body.count >= 16 else { throw SplashEngineError.frame }
        let count = body.u32(8)
        guard count > 0, count <= imageCount, body.count == 12 + 4 * count else { throw SplashEngineError.frame }
        var previous = -1
        for i in 0..<count {
            let index = body.u32(12 + 4 * i)
            guard index > previous, index < imageCount else { throw SplashEngineError.frame }
            previous = index
        }
        for i in 0..<count {
            let index = body.u32(12 + 4 * i)
            guard let rgb = try pixels(index) else { return }
            var header = Self.header(8, 12, trailingBytes: rgb.count)
            header.integer(body.u64(0)); header.integer(UInt32(index))
            try send(header, rgb)
        }
    }
    static func receive(_ link: SplashLink, until: Double) throws -> (kind: UInt16, body: Data) {
        let h = try link.read(count: 16, until: until)
        guard h.field(UInt32.self, 0) == magic, h.field(UInt16.self, 4) == version else {
            throw SplashEngineError.transport("Incompatible bundled Splash protocol (requires Roster SPLH v20).")
        }
        let kind = h.field(UInt16.self, 6), size = h.u64(8)
        let limit: ClosedRange<UInt64>
        switch kind {
        case 0x100: limit = 25...(21 + 4 * 1024) // READY and bounded stop token list
        case 0x101: limit = 27...27              // START
        case 0x102: limit = 28...(24 + 4 * 4096) // TOKENS, native max batch 4096
        case 0x104: limit = 62...62              // DONE, generation has no option logits
        case 0x105: limit = 27...(27 + 2 * 1024 * 1024) // ERROR
        case 0x108: limit = 20...20              // PROMPT_PROGRESS
        case 0x109: limit = 26...(26 + 1024 * 1024) // START_FAILED
        case 0x10a: limit = 8...8                // WARMING
        case 0x10b: limit = 16...UInt64(12 + 4 * maxImages) // PIXELS_REQUEST
        default: throw SplashEngineError.frame
        }
        guard limit.contains(size) else { throw SplashEngineError.frame }
        return (kind, try link.read(count: Int(size), until: until))
    }
}

/// The only reader of a ready engine's output. It takes each frame as the engine writes it and
/// files it under its request, so the engine never waits on a client: a request whose client has
/// stalled holds only its own frames, at most its output tokens, while the engine and every other
/// request go on. Any frame it cannot file ends the engine for all of them.
final class SplashInbox: @unchecked Sendable {
    typealias Frame = (kind: UInt16, body: Data)
    private let condition = NSCondition()
    private var pending = [UInt64: [Frame]](), nextID: UInt64 = 1, failure: Error?, heard = SplashLink.now
    private let link: SplashLink

    /// `onFailure` runs once on the reader thread, after every waiting request has been told.
    init(_ link: SplashLink, onFailure: @escaping @Sendable () -> Void) {
        self.link = link
        Thread.detachNewThread { [self] in
            do {
                while true { try file(SplashWire.receive(link, until: .infinity)) }
            } catch {
                condition.lock(); failure = error; condition.broadcast(); condition.unlock()
                onFailure()
            }
        }
    }

    private func file(_ frame: Frame) throws {
        let id: UInt64
        switch frame.kind {
        case 0x101, 0x102, 0x104, 0x108, 0x10b: id = frame.body.u64(0)
        case 0x105:
            let b = frame.body
            guard b.count == 27 + b.u32(19) + b.u32(23), b[1] <= 1 else { throw SplashEngineError.frame }
            // Only a request error leaves the stream usable.
            guard b[0] == 1 else { throw SplashEngineError.transport("The native Splash engine reported an unhealthy session.") }
            id = b.u64(6)
        default: throw SplashEngineError.frame
        }
        condition.lock(); defer { condition.unlock() }
        guard pending[id] != nil else { throw SplashEngineError.frame }
        pending[id]!.append(frame); heard = SplashLink.now
        condition.broadcast()
    }

    /// Seconds since the engine last sent any request a frame.
    var silence: Double { condition.withLock { SplashLink.now - heard } }

    /// A new request's id, whose frames are kept from now until `close`.
    func open() throws -> UInt64 {
        try condition.withLock {
            if let failure { throw failure }
            defer { nextID += 1 }
            pending[nextID] = []; heard = SplashLink.now
            return nextID
        }
    }
    func close(_ id: UInt64) { condition.withLock { pending[id] = nil } }

    /// The request's frames since the last call, in order; none after `wait` seconds without one.
    func take(_ id: UInt64, wait: Double) throws -> [Frame] {
        condition.lock(); defer { condition.unlock() }
        let end = Date(timeIntervalSinceNow: wait)
        while true {
            if let frames = pending[id], !frames.isEmpty { pending[id] = []; return frames }
            if let failure { throw failure }
            guard condition.wait(until: end) else { return [] }
        }
    }
}

/// One request's cancellation. CANCEL goes to the engine once, and the wait for its acknowledgement
/// starts when CANCEL has been written, not while that write waited behind another request's frame.
/// It is unanswered only once the engine has also been silent on every lane for as long: an engine
/// still serving another request is not stopped for this one.
struct SplashCancel {
    static let patience = 5.0
    private(set) var sent: Double?

    mutating func send(_ write: () throws -> Void) rethrows {
        guard sent == nil else { return }
        try write(); sent = SplashLink.now
    }
    /// `silence`: seconds since the engine last sent any request a frame.
    func unanswered(silence: Double, patience: Double = SplashCancel.patience) -> Bool {
        guard let sent else { return false }
        return SplashLink.now - sent >= patience && silence >= patience
    }
}
