import Combine
import Foundation

enum RuntimeRelease {
    enum Failure: String, Error, Codable {
        case offline, timeout, missing, malformed, unavailable

        var message: String {
            switch self {
            case .offline: return "Offline. Check again when connected."
            case .timeout: return "The update check timed out."
            case .missing: return "No stable build tag is published."
            case .malformed: return "The release didn’t contain a valid build tag."
            case .unavailable: return "Couldn’t check the upstream release."
            }
        }
    }

    static func build(_ text: String) -> Int? {
        let tag = text.trimmingCharacters(in: .whitespacesAndNewlines).utf8
        guard tag.first == 98 else { return nil } // b followed by a positive ASCII decimal
        let digits = tag.dropFirst()
        guard let first = digits.first, first != 48, digits.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(String(decoding: digits, as: UTF8.self))
    }

    static func bundledBuild(marker: String) -> Int? {
        let fields = marker.split(whereSeparator: \.isWhitespace)
        guard fields.count == 2 else { return nil }
        return build(String(fields[1]))
    }

    private static let pointer = URL(string: "https://github.com/ggml-org/llama.cpp/releases/latest/download/nightly-tag.txt")!

    // The stable release pointer redirects to the named asset, then to GitHub's asset CDN.
    static func permittedRedirect(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil else { return false }
        if url.host == "release-assets.githubusercontent.com" { return url.path.hasPrefix("/github-production-release-asset/") }
        let path = url.pathComponents
        return url.host == "github.com" && path.count == 7 && path[1...4] == ["ggml-org", "llama.cpp", "releases", "download"] && path.last == "nightly-tag.txt"
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url.map(RuntimeRelease.permittedRedirect) == true ? request : nil)
        }
    }

    static func validate(status: Int) throws {
        if status == 404 { throw Failure.missing }
        guard status == 200 else { throw Failure.unavailable }
    }

    static func fetch() async throws -> Int {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        config.httpAdditionalHeaders = ["User-Agent": "Roster-Runtime-Check"]
        let session = URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (stream, response) = try await session.bytes(from: pointer)
            guard let http = response as? HTTPURLResponse else { throw Failure.unavailable }
            try validate(status: http.statusCode)
            guard http.expectedContentLength <= 64 else { throw Failure.malformed }
            var data = [UInt8]()
            for try await byte in stream {
                guard data.count < 64 else { throw Failure.malformed }
                data.append(byte)
            }
            guard let build = build(String(decoding: data, as: UTF8.self)) else { throw Failure.malformed }
            return build
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost: throw Failure.offline
            case .timedOut: throw Failure.timeout
            default: throw Failure.unavailable
            }
        }
    }
}

enum AutoUpdates {
    static let key = "automaticallyCheckUpdates"

    static func enabled(in defaults: UserDefaults) -> Bool {
        if let saved = defaults.object(forKey: key) as? Bool { return saved }
        // A previous opt-out for either product must not silently become an opt-in.
        let enabled = ["automaticallyCheckRuntimeUpdates", "automaticallyCheckAppUpdates"]
            .allSatisfy { (defaults.object(forKey: $0) as? Bool) != false }
        defaults.set(enabled, forKey: key)
        return enabled
    }

    @MainActor static func set(_ enabled: Bool, in defaults: UserDefaults, runtime: RuntimeUpdates, app: AppUpdates) {
        defaults.set(enabled, forKey: key)
        runtime.scheduleAutomaticCheck()
        app.scheduleAutomaticCheck()
    }
}

private enum UpdateProduct {
    case runtime, app

    var resultKey: String { self == .runtime ? "runtimeUpdateResult" : "appUpdateResult" }

    func message(for failure: RuntimeRelease.Failure) -> String {
        switch (self, failure) {
        case (.app, .missing): return "No stable Roster release is published."
        case (.app, .malformed): return "The release didn’t contain a valid Roster version."
        default: return failure.message
        }
    }
}

@MainActor class ReleaseUpdates<Version: Comparable & Codable>: ObservableObject {
    private let product: UpdateProduct

    struct Result: Codable {
        var attempted: Date?
        var latest: Version?
        var verified: Date?
        var failure: RuntimeRelease.Failure?
        var alertedBuild: Version?
    }

    let installed: Version?
    var automatic: Bool { AutoUpdates.enabled(in: defaults) }
    @Published private(set) var result: Result
    @Published private(set) var currentCheck: Task<Void, Never>?
    var onAvailable: ((Version) -> Void)?
    var onVerified: ((Version?) -> Void)?
    private let defaults: UserDefaults
    private let now: () -> Date
    private let fetch: @MainActor () async throws -> Version
    private var timer: Timer?

    fileprivate init(product: UpdateProduct, installed: Version?, defaults: UserDefaults, now: @escaping () -> Date,
                     fetch: @escaping @MainActor () async throws -> Version) {
        self.product = product
        self.installed = installed
        self.defaults = defaults
        self.now = now
        self.fetch = fetch
        result = defaults.data(forKey: product.resultKey).flatMap { try? PropertyListDecoder().decode(Result.self, from: $0) } ?? Result()
    }

    var availableBuild: Version? {
        guard result.failure == nil, let latest = result.latest, let installed, latest > installed else { return nil }
        return latest
    }

    var status: String {
        if currentCheck != nil { return "Checking upstream…" }
        if let failure = result.failure { return product.message(for: failure) }
        guard let latest = result.latest else { return "Not checked yet." }
        guard let installed else { return product == .runtime ? "Installed build unknown." : "Installed app version unknown." }
        if installed == latest { return "Up to date at last check." }
        if installed < latest { return product == .runtime ? "A newer runtime is available." : "A newer version of Roster is available." }
        return product == .runtime ? "Installed build is ahead of stable." : "Installed app version is ahead of stable."
    }

    // Called at launch, when the setting changes and after each attempt. No view needs to be open.
    func scheduleAutomaticCheck() {
        timer?.invalidate()
        timer = nil
        guard automatic, currentCheck == nil else { return }
        if let last = result.attempted {
            let elapsed = now().timeIntervalSince(last)
            let day: TimeInterval = 24 * 60 * 60
            if (0..<day).contains(elapsed) {
                let delay = day - elapsed
                timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                    Task { @MainActor in self?.scheduleAutomaticCheck() }
                }
                timer?.tolerance = min(delay / 10, 300)
                return
            }
        }
        checkNow()
    }

    @discardableResult func checkNow() -> Task<Void, Never> {
        if let currentCheck { return currentCheck }
        result.attempted = now()
        persist()
        let task = Task {
            var announcement: Version?
            do {
                result.latest = try await fetch()
                result.verified = now()
                result.failure = nil
                onVerified?(availableBuild)
                if let build = availableBuild, result.alertedBuild != build, onAvailable != nil {
                    result.alertedBuild = build
                    announcement = build
                }
            } catch { result.failure = error as? RuntimeRelease.Failure ?? .unavailable }
            persist()
            if let announcement { onAvailable?(announcement) }
            currentCheck = nil
            scheduleAutomaticCheck()
        }
        currentCheck = task
        return task
    }

    private func persist() {
        if let data = try? PropertyListEncoder().encode(result) { defaults.set(data, forKey: product.resultKey) }
    }
}

final class RuntimeUpdates: ReleaseUpdates<Int> {
    static let shared = RuntimeUpdates()

    private convenience init() {
        let installed = Bundle.main.url(forResource: "runtime-kind", withExtension: nil)
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }.flatMap(RuntimeRelease.bundledBuild)
        self.init(installed: installed, defaults: .standard, now: Date.init, fetch: RuntimeRelease.fetch)
    }

    init(installed: Int?, defaults: UserDefaults, now: @escaping () -> Date, fetch: @escaping @MainActor () async throws -> Int) {
        super.init(product: .runtime, installed: installed, defaults: defaults, now: now, fetch: fetch)
    }
}

final class AppUpdates: ReleaseUpdates<AppVersion> {
    static let shared = AppUpdates()

    private convenience init() {
        let installed = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .flatMap(AppVersion.init(installed:))
        self.init(installed: installed, defaults: .standard, now: Date.init, fetch: AppRelease.fetch)
    }

    init(installed: AppVersion?, defaults: UserDefaults, now: @escaping () -> Date, fetch: @escaping @MainActor () async throws -> AppVersion) {
        super.init(product: .app, installed: installed, defaults: defaults, now: now, fetch: fetch)
    }
}
