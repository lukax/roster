import Foundation

// Hosts only the production router, not the menu app or its model controller.
// test_local_model_router.py owns the worker listeners and the fixture's lifetime.
@main struct RouterHTTPFixture {
    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        let first = LocalModelRouter.Route(worker: .init(id: "fixture-a", port: Int(args[2])!, pid: 1),
                                           alias: "Writer", originalName: "Twin", reasoningBudget: .tokens(3))
        let second = LocalModelRouter.Route(worker: .init(id: "fixture-b", port: Int(args[3])!, pid: 2),
                                            alias: first.id, originalName: "Twin", reasoningBudget: nil)
        let unavailable = LocalModelRouter.Route(worker: .init(id: "fixture-loading", port: Int(args[4])!, pid: 3),
                                                 alias: "Loading", originalName: "Loading", reasoningBudget: .runtimeDefault)
        var overrides: [CloudUpstream: URL] = [:]
        if args.count > 6, let anthropicPort = Int(args[6]), anthropicPort > 0 {
            overrides[.anthropic] = URL(string: "http://127.0.0.1:\(anthropicPort)")!
        }
        let router = LocalModelRouter(startupTimeout: .seconds(3), upstreamOverrides: overrides)
        router.setAutopilotMode(.localOnly)
        router.resetLedger()
        router.updateRoutes([first, second, unavailable])
        router.updateRoleAliases(["roster/code": first.id])
        router.sync(enabled: true, port: UInt16(args[1])!)
        defer { router.stop() }

        // Do not announce someone else's listener or hand a client a stale config.
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !router.running || router.context(for: first.worker) == nil || router.context(for: second.worker) == nil {
            if let error = router.lastError { fatalError("Fixture router could not listen: \(error)") }
            precondition(ContinuousClock.now < deadline, "Fixture worker discovery timed out")
            try await Task.sleep(for: .milliseconds(20))
        }
        let provider = router.openCodeProvider()!
        let models = provider["models"] as! [String: [String: Any]]
        precondition(Set(models.keys) == [first.id, second.id], "Only verified workers should be offered")
        precondition(models[first.id]?["name"] as? String == "Writer")
        precondition((models[first.id]?["modalities"] as? [String: [String]])?["input"] == ["text", "image"])
        precondition(models[second.id]?["attachment"] == nil && models[second.id]?["tool_call"] as? Bool == false)
        let plain = router.snippet(for: second.worker, client: .omp)!
        precondition(!plain.contains("enable_thinking") && !plain.contains("image"))
        precondition((models[first.id]?["limit"] as? [String: Int])?["context"] == 14745)
        precondition((provider["options"] as? [String: String])?["baseURL"] == router.baseURLString)
        let config = router.snippet(for: first.worker, client: .openCode)!
        let ready = URL(fileURLWithPath: args[5])
        try OpenCodeSetup.preview(at: ready.deletingLastPathComponent().appendingPathComponent("opencode.json"),
                                  provider: provider).apply()
        let omp = router.snippet(for: first.worker, client: .omp)!
        try Data(omp.utf8).write(to: ready.deletingLastPathComponent().appendingPathComponent("models.yml"))
        try Data(config.utf8).write(to: ready, options: .atomic)

        var events: [String] = []
        func record(_ event: String) throws {
            events.append(event)
            try Data(events.joined(separator: "\n").utf8).write(
                to: ready.deletingLastPathComponent().appendingPathComponent("start-events"), options: .atomic)
        }
        var releaseCold = false
        for try await command in FileHandle.standardInput.bytes.lines {
            switch command {
            case "mode-local": router.setAutopilotMode(.localOnly)
            case "mode-shield": router.setAutopilotMode(.shield)
            case "mode-local-first": router.setAutopilotMode(.localFirst)
            case "assign-fast": router.updateRoleAliases(["roster/code": first.id, "roster/fast": second.id])
            case "assign-deep": router.updateRoleAliases(["roster/code": first.id, "roster/fast": second.id, "roster/deep": second.id])
            case "adaptive", "text-only":
                let third = LocalModelRouter.Route(worker: .init(id: "fixture-c", port: Int(args[7])!, pid: 4),
                                                   alias: "Third", originalName: "Third", reasoningBudget: .runtimeDefault)
                let adaptive = command == "adaptive"
                router.updateRoleAliases([:])
                router.updateRoutes(adaptive ? [third, second, first] : [second])
                // Plans deliberately disagree with the running workers. Live evidence wins.
                var models: [LocalModelRouter.Installed] = [
                    .init(id: second.id, name: second.alias, context: 65536, hasVision: true,
                          decodeTokPerSec: 100, toolCallValid: true, prefillTokPerSec: 250),
                    .init(id: "blocked", name: "Blocked", context: 65536, isSplash: true, hasVision: true,
                          decodeTokPerSec: 200, startPlan: "blocked", toolCallValid: true)
                ]
                if adaptive {
                    models.append(.init(id: first.id, name: first.alias, context: 4096,
                                        decodeTokPerSec: 20, toolCallValid: true, prefillTokPerSec: 400))
                    models.append(.init(id: third.id, name: third.alias, context: 4096,
                                        decodeTokPerSec: 60, toolCallValid: false, prefillTokPerSec: 1200))
                }
                router.updateInstalled(models) { id in preconditionFailure("Unexpected automatic start: \(id)") }
            case "reset-adaptive":
                router.updateInstalled([]) { id in preconditionFailure("Unexpected launch: \(id)") }
                router.updateRoutes([first, second, unavailable])
            case "retire-b":
                router.updateRoutes([first, unavailable])
                precondition(router.stats(for: second.id)?.lastDecodeTokPerSec == nil,
                             "A retired worker's speed must not rank a future start.")
            case "release-b": releaseCold = true
            case "install":
                router.updateRoleAliases(["roster/code": first.id, "roster/fast": second.id])
                router.updateInstalled([
                    .init(id: first.id, name: first.alias, context: 4096),
                    .init(id: second.id, name: "Cold Writer", context: 4096, isSplash: true, hasVision: true, startPlan: "start"),
                    .init(id: "denied", name: first.alias, context: 2048, startPlan: "blocked"),
                    .init(id: "abandoned", name: "Abandoned", context: 2048),
                    .init(id: "no-worker", name: "No worker", context: 2048),
                ]) { [weak router] id in
                    try record("start \(id)")
                    switch id {
                    case second.id:
                        while !releaseCold { try await Task.sleep(for: .milliseconds(10)) }
                        var splash = second
                        splash.isSplash = true
                        router?.updateRoutes([first, splash, unavailable])
                    case "denied":
                        throw NSError(domain: "Fixture", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "Insufficient memory for fixture"])
                    case "abandoned":
                        do { try await Task.sleep(for: .seconds(60)) }
                        catch { try record("cancelled \(id)"); throw error }
                    case "no-worker": break  // Launch returned, but no verified endpoint appears.
                    default: preconditionFailure("Unexpected launch: \(id)")
                    }
                }
                let catalog = router.openCodeProvider()!["models"] as! [String: [String: Any]]
                precondition(Set(catalog.keys) == [first.id, second.id, "denied", "abandoned", "no-worker"])
                precondition(catalog[second.id]?["name"] as? String == "Cold Writer")
                precondition((catalog[second.id]?["limit"] as? [String: Int])?["context"] == 4096)
                precondition((catalog[first.id]?["limit"] as? [String: Int])?["context"] == 14745)
            default: preconditionFailure("Unexpected fixture command: \(command)")
            }
        }
    }
}
