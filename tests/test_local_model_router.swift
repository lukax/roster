import Foundation

// Hosts only the production router, not the menu app or its model controller.
// test_local_model_router.py owns the worker listeners and the fixture's lifetime.
@main struct RouterHTTPFixture {
    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        let first = LocalModelRouter.Route(worker: .init(id: "fixture-a", port: Int(args[2])!, pid: 1),
                                           alias: "Writer", originalName: "Twin", reasoningBudget: .tokens(3))
        let second = LocalModelRouter.Route(worker: .init(id: "fixture-b", port: Int(args[3])!, pid: 2),
                                            alias: first.id, originalName: "Twin", reasoningBudget: .runtimeDefault)
        let unavailable = LocalModelRouter.Route(worker: .init(id: "fixture-loading", port: Int(args[4])!, pid: 3),
                                                 alias: "Loading", originalName: "Loading", reasoningBudget: .runtimeDefault)
        let router = LocalModelRouter()
        router.updateRoutes([first, second, unavailable])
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
        precondition((models[first.id]?["limit"] as? [String: Int])?["context"] == 14745)
        precondition((provider["options"] as? [String: String])?["baseURL"] == router.baseURLString)
        let config = router.snippet(for: first.worker, client: .openCode)!
        let ready = URL(fileURLWithPath: args[5])
        try OpenCodeSetup.preview(at: ready.deletingLastPathComponent().appendingPathComponent("opencode.json"),
                                  provider: provider).apply()
        let omp = router.snippet(for: first.worker, client: .omp)!
        try Data(omp.utf8).write(to: ready.deletingLastPathComponent().appendingPathComponent("models.yml"))
        try Data(config.utf8).write(to: ready, options: .atomic)

        for try await command in FileHandle.standardInput.bytes.lines {
            precondition(command == "retire-b", "Unexpected fixture command: \(command)")
            router.updateRoutes([first, unavailable])
        }
    }
}
