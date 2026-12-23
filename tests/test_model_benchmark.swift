import Darwin
import Foundation

@main
struct BenchmarkTests {
    static func checkReports() throws {
        let decoder = JSONDecoder()
        func report(_ text: String) throws -> ModelBenchmark.Report {
            try decoder.decode(ModelBenchmark.Report.self, from: Data(text.utf8))
        }
        let missing = try report(#"{"choices":[{"message":{"reasoning_content":"private"}}]}"#)
        precondition(missing.reasoningTokens == nil && missing.outputTokens == nil && missing.acceptance == nil)
        let malformed = try report(#"{"timings":{"draft_n":4,"draft_n_accepted":5,"reasoning_n":3,"predicted_n":2}}"#)
        precondition(malformed.acceptance == nil && malformed.reasoningTokens == nil)
        let zero = try report(#"{"timings":{"draft_n":10,"draft_n_accepted":0,"reasoning_n":0}}"#)
        precondition(zero.acceptance == 0 && zero.reasoningTokens == 0)
        let noDraft = try report(#"{"timings":{"draft_n":0,"draft_n_accepted":0}}"#)
        precondition(noDraft.acceptance == nil)

        var stream = ModelBenchmark.StreamReport()
        func consume(_ text: String, _ ms: Double) {
            stream.consume(Data(text.utf8), elapsedMS: ms, decoder: decoder)
        }
        consume(#"{"choices":[{"delta":{"role":"assistant","content":""}}]}"#, 5)
        consume(#"{"choices":[{"delta":{"reasoning_content":"private"}}]}"#, 12)
        precondition(stream.firstTextMS == nil)
        consume(#"{"choices":[{"delta":{"content":"hello"}}]}"#, 23)
        consume(#"{"choices":[{"delta":{"content":"!"}}]}"#, 30)
        consume(#"{"timings":{"prompt_n":2,"cache_n":38}}"#, 40)
        consume(#"{"usage":{"prompt_tokens":40}}"#, 41)
        precondition(stream.firstTextMS == 23 && stream.cachedTokens == 38 && stream.promptTokens == 40)
        consume(#"{"usage":{"prompt_tokens":40,"prompt_tokens_details":{"cached_tokens":41}}}"#, 42)
        precondition(stream.cachedTokens == nil)

        func tool(_ args: String) throws -> ModelBenchmarkResult.Optimization.ToolCall {
            let call: [String: Any] = ["type": "function", "id": "t", "function": ["name": "get_line_count", "arguments": args]]
            return ModelBenchmark.toolCall(try JSONSerialization.data(withJSONObject: ["choices": [["message": ["tool_calls": [call]]]]]))
        }
        let valid = try tool(#" {"path":"README.md"} "#)
        let broken = try tool(#"{"path":"README.md",}"#)
        let wrong = try tool(#"{"path":"not-README.md"}"#)
        precondition(valid == .native && broken == .repaired && wrong == .failed)
    }

    @MainActor static func main() async throws {
        try checkReports()
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--port"), let port = Int(args[i + 1]),
              let j = args.firstIndex(of: "--model") else { fatalError("Run via tests/test_model_benchmark.py") }
        let path = args[j + 1], root = URL(fileURLWithPath: path).deletingLastPathComponent()
        let model = PanelModel(id: "local", name: "Local", state: "ready", port: port, workerPID: Int(getpid()),
                               weightsPath: path, capabilities: ModelCapabilities(thinking: true))
        var stale = model
        stale.workerPID += 1
        do {
            _ = try await ModelBenchmark.optimize(model: stale) { _ in }
            fatalError("Accepted a stale worker PID")
        } catch is ModelBenchmark.Failure {}
        let speed = try await ModelBenchmark.run(model: model)
        precondition(speed.optimization == nil && speed.agentReadiness == nil && speed.decodeTokPerSec == 120)
        guard let config = speed.config else { fatalError("Missing speed attribution") }
        precondition(config.sampling == "0.60 0.95 0.01 1.00" && config.fingerprint?.isEmpty == false)
        var candidate = config
        candidate.fingerprint = "another-runtime"
        precondition(!speed.matches(candidate))
        candidate = config; candidate.reasoningBudget = 512
        precondition(!speed.matches(candidate))
        candidate = config; candidate.sampling = nil
        precondition(!speed.matches(candidate))
        var old = speed; old.config?.fingerprint = nil
        let legacy = try JSONDecoder().decode(ModelBenchmarkResult.self, from: JSONEncoder().encode(old))
        precondition(!legacy.matches(config) && !legacy.matches(legacy.config!))

        var phases = [String]()
        let result = try await ModelBenchmark.optimize(model: model) { phases.append($0) }
        guard let measurements = result.optimization else { fatalError("Missing optimization evidence") }
        precondition(!phases.isEmpty && !ModelBenchmark.isMeasuring && result.matches(config))
        precondition((measurements.peakRSSGiB ?? 0) > 0 && (measurements.ttftMS ?? 0) > 0)
        precondition(measurements.cachePromptTokens == 40 && measurements.cachedTokens == 38 && measurements.warmTTFTMS != nil)
        precondition(result.agentReadiness?.editAdherence == true && result.agentReadiness?.jsonAdherence == true)
        if config.parallelSlots == 2 {
            precondition(measurements.toolCall == .repaired && result.agentReadiness?.toolCallValid == true)
            precondition(measurements.speculativeAcceptance == 0.75)
            precondition(measurements.reasoningTokens == 7 && measurements.reasoningTotalTokens == 10)
            precondition((measurements.concurrentTokPerSec ?? 0) > 0 && (measurements.serialTokPerSec ?? 0) > 0)
            precondition(measurements.concurrencySpeedup != nil && measurements.summary.contains("75.0%"))
        } else {
            precondition(config.reasoningBudget == 0 && measurements.toolCall == .unavailable)
            precondition(measurements.reasoningTokens == nil && measurements.speculativeAcceptance == nil)
            precondition(measurements.concurrentTokPerSec == nil && measurements.concurrencySpeedup == nil)
        }
        try ModelBenchmarkResult.save(result, id: model.id, controlRoot: root)
        precondition(ModelBenchmarkResult.load(id: model.id, controlRoot: root).first == result)
        let file = try Data(contentsOf: ModelBenchmarkResult.fileURL(id: model.id, controlRoot: root)!)
        precondition(!String(decoding: file, as: UTF8.self).contains("private"))

        // Change the registry after preflight. The completed run must not be attributed.
        do {
            _ = try await ModelBenchmark.runSuite(model: model) { phase in
                if phase == .structuredJSON { FileManager.default.createFile(atPath: root.appendingPathComponent("changed").path, contents: nil) }
            }
            fatalError("Accepted a different worker at completion")
        } catch is ModelBenchmark.Failure {}
        precondition(!ModelBenchmark.isMeasuring)
    }
}
