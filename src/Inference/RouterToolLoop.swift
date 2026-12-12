import Foundation

// Look only at the trailing completed rounds in the incoming request. No session keys,
// model state, or tool output survive the check. Unknown or incomplete histories pass through.
//
// A long run of repeated rounds locks a small model into repeating them; measured on a
// 150K-token omp history, it repeated 8/8 times. A corrective note appended to the forwarded
// request (never stored by the client) let it move on in about half of attempts, so the
// router nudges every request in a run and refuses only once the run keeps growing.
// Runs may cycle (read A, read B, read C, read A, …), not just repeat one call.
enum RouterToolLoop {
    private typealias Object = [String: Any]
    static let maxPeriod = 4
    /// Full cycles before the note is added, and before the request is refused.
    static let nudgeCycles = 3, blockCycles = 6
    /// Never refuse fewer rounds than this, whatever the period.
    static let blockRounds = 12
    /// Calls whose arguments drift (a growing line range, a counter, one more appended
    /// check) while each output repeats or only extends the previous one: a looser
    /// signal, so it takes longer runs.
    static let nudgeSameOutput = 4, blockSameOutput = 16
    /// Few distinct calls across a window of rounds: bursts that each stop short of a run.
    static let nudgeWindow = 12, nudgeDistinct = 4, blockWindow = 24, blockDistinct = 6
    /// Rotations of a few variants with an occasional new call keep the distinct count up but
    /// still revisit: rounds in which any call repeats a call and result already seen earlier in
    /// the window (a repeat paired with one new call in the same reply still counts). Healthy work
    /// never exceeded 5 of 24 (1,889 rounds of an omp session plus 17 healthy and edit-and-retest
    /// histories), while 26 recorded loops sat at 11–14 for dozens of rounds; 10 of 24 refused
    /// 22 of those 26, half of them by round 16.
    static let nudgeRevisits = 6, blockRevisits = 10
    /// Tools that change files, by the names agent harnesses use. Shell and eval stay ambiguous.
    static func mutates(_ tool: String) -> Bool {
        let name = tool.lowercased()
        return ["edit", "write", "multi_edit", "multiedit", "apply_patch", "ast_edit", "notebook_edit"].contains(name) ||
            ["str_replace", "create", "write_", "edit_"].contains { name.hasPrefix($0) } || name.hasSuffix("_edit")
    }
    // Labels clients and models attach for display. A loop that only renumbers
    // a title ("check v122" → "v123") still repeats the same operation.
    private static let descriptiveKeys: Set<String> = ["i", "intent", "title", "description", "label"]

    struct Run: Equatable {
        var period: Int, rounds: Int, sameOutputOnly = false, distinct = 0, revisits = 0
        /// The most repeated call in the run (tool and arguments, shortened) and how often it ran.
        var example = "", times = 0
        /// Which check fired, for logs and the `X-Roster-Loop` header.
        var header: String {
            let kind = revisits > 0 ? "revisit" : distinct > 0 ? "window" : sameOutputOnly ? "output" : period > 1 ? "cycle" : "run"
            return "kind=\(kind); rounds=\(rounds); period=\(period)" + (distinct > 0 ? "; distinct=\(distinct)" : "") +
                (revisits > 0 ? "; revisits=\(revisits)" : "")
        }
        /// The refusal: the model does not end a looping turn by itself, so say what repeated and how to go on.
        var refusal: String {
            "Stopped after \(rounds) tool rounds that kept repeating calls whose results could not change (\(header)). " +
                "Most repeated: \(example) ×\(times). Send a new message to continue the session."
        }
    }
    enum Verdict: Equatable { case pass, nudge(Run), block(Run) }

    private struct Output: Hashable { var name: String, text: String }
    private struct Round: Hashable {
        var calls: [Data] = [], outputs: [Output] = [], summaries: [String] = [], mutates = false
        /// Same tools, each output equal to or a continuation of `older`'s. Empty outputs
        /// (a series of silent writes) say nothing about a loop.
        func extends(_ older: Round) -> Bool {
            outputs.count == older.outputs.count &&
                zip(outputs, older.outputs).allSatisfy { $0.name == $1.name && !$1.text.isEmpty && $0.text.hasPrefix($1.text) }
        }
    }

    static func note(_ run: Run) -> String {
        let what = run.revisits > 0 ? "calls whose results you already had in \(run.revisits) of them"
            : run.distinct > 0 ? "only \(run.distinct) different calls and got results you already had"
            : run.sameOutputOnly ? "the same tools, and each output repeated or only extended the last"
            : run.period == 1 ? "the same calls and got the same results" : "the same cycle of \(run.period) calls and got the same results"
        let example = run.example.isEmpty ? "" : " Most repeated: \(run.example) ×\(run.times)."
        return "<system-reminder>\nThe last \(run.rounds) tool rounds repeated \(what).\(example) Those results are final; " +
            "running the calls again cannot change them. Do not repeat them. Act on the results now: make the next change, " +
            "or run a different check that advances the task.\n</system-reminder>"
    }

    /// A tool result's visible text: plain strings, text parts, and nested lists of them.
    private static func text(of value: Any) -> String {
        switch value {
        case let string as String: return string
        case let list as [Any]: return list.map(text(of:)).joined(separator: "\n")
        case let object as Object: return (object["text"] as? String) ?? object["content"].map(text(of:)) ?? ""
        default: return String(describing: value)
        }
    }

    static func verdict(path: String, payload: [String: Any]) -> Verdict {
        let rounds = signatures(path: path, payload: payload, limit: max(maxPeriod * blockCycles, blockSameOutput))
        let sigs = rounds.map(\.calls)
        /// Names the most repeated single call among the run's rounds.
        func described(_ run: Run) -> Run {
            var run = run, counts: [Data: Int] = [:], names: [Data: String] = [:]
            for round in rounds.prefix(run.rounds) {
                for (call, summary) in zip(round.calls, round.summaries) { counts[call, default: 0] += 1; names[call] = summary }
            }
            if let top = counts.max(by: { $0.value < $1.value }) { run.example = names[top.key] ?? ""; run.times = top.value }
            if run.sameOutputOnly { run.example = rounds[0].summaries.first ?? ""; run.times = run.rounds }
            return run
        }
        /// Rounds among the newest `window` in which some call repeats one from an older round there.
        /// A round that changes files (an edit or write tool) starts over: rerunning the same check,
        /// lint and test after each edit is how healthy work looks.
        func revisits(_ window: Int) -> Int {
            var seen = Set<Data>(), count = 0
            for round in rounds.prefix(window).reversed() {
                if round.mutates { seen.removeAll(); continue }
                if round.calls.contains(where: seen.contains) { count += 1 }
                seen.formUnion(round.calls)
            }
            return count
        }
        // Every refusal rule is checked before any nudge: a short run in front must not hide a long loop.
        var nudge: Run?
        var best: Run?
        for period in 1...maxPeriod where sigs.count >= period * nudgeCycles {
            // A cycle visits distinct rounds; a period-2 run of one repeated call is a period-1 run.
            guard period == 1 || Set(sigs[0..<period]).count == period else { continue }
            var length = period
            while length < sigs.count, sigs[length] == sigs[length - period] { length += 1 }
            guard length >= period * nudgeCycles else { continue }
            if best.map({ length > $0.rounds }) ?? true { best = Run(period: period, rounds: length) }
        }
        if let best {
            if best.rounds >= max(blockRounds, best.period * blockCycles) { return .block(described(best)) }
            nudge = best
        }
        var same = 1
        while same < rounds.count, rounds[same - 1].extends(rounds[same]) { same += 1 }
        if !rounds.isEmpty, same >= nudgeSameOutput {
            let run = Run(period: 1, rounds: same, sameOutputOnly: true)
            if same >= blockSameOutput { return .block(described(run)) }
            nudge = nudge ?? run
        }
        if sigs.count >= blockWindow {
            let distinct = Set(sigs[0..<blockWindow]).count
            if distinct <= blockDistinct { return .block(described(Run(period: 1, rounds: blockWindow, distinct: distinct))) }
            let repeated = revisits(blockWindow)
            if repeated >= blockRevisits { return .block(described(Run(period: 1, rounds: blockWindow, revisits: repeated))) }
        }
        if let nudge { return .nudge(described(nudge)) }
        // Bursts that each stop short of a run (A A B A A C A A D …) still revisit a few calls.
        if sigs.count >= nudgeWindow {
            let distinct = Set(sigs[0..<nudgeWindow]).count
            if distinct <= nudgeDistinct { return .nudge(described(Run(period: 1, rounds: nudgeWindow, distinct: distinct))) }
            let repeated = revisits(nudgeWindow)
            if repeated >= nudgeRevisits { return .nudge(described(Run(period: 1, rounds: nudgeWindow, revisits: repeated))) }
        }
        return .pass
    }

    /// One signature per trailing completed round, newest first, up to `limit`.
    /// Stops at the first round it can't read (a user turn, an unmatched result, `wait`/`poll`).
    private static func signatures(path: String, payload: [String: Any], limit: Int) -> [Round] {
        let key: String
        switch path {
        case "/v1/chat/completions", "/v1/messages": key = "messages"
        case "/v1/responses": key = "input"
        default: return []
        }
        guard let history = payload[key] as? [Any], history.count >= nudgeCycles * 2 else { return [] }
        var cursor = history.count
        func last() -> Object? { cursor > 0 ? history[cursor - 1] as? Object : nil }
        var rounds: [Round] = []
        for _ in 0..<limit {
            if let tail = last(), isLoopNotice(tail) { cursor -= 1 }
            var results: [String: Any] = [:], signatures = Round()
            func result(_ id: Any?, _ value: Any?) -> Bool {
                guard let id = id as? String, !id.isEmpty, let value, results[id] == nil else { return false }
                results[id] = value
                return true
            }
            func call(_ id: Any?, _ name: Any?, _ arguments: Any?) -> Bool {
                guard let name = name as? String, !name.isEmpty, name != "wait", name != "poll",
                      let id = id as? String, let output = results.removeValue(forKey: id), let arguments else { return false }
                var args: Object
                if let obj = arguments as? Object { args = obj }
                else if let text = arguments as? String, let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Object { args = obj }
                else { return false }
                for key in descriptiveKeys { args.removeValue(forKey: key) }
                guard let signature = try? JSONSerialization.data(withJSONObject: [name, args, output] as [Any], options: .sortedKeys) else { return false }
                signatures.calls.append(signature)
                // A rejected edit (stale anchor, no match) changed nothing; it must not reset the count.
                if mutates(name), text(of: output).prefix(200).range(of: #"rejected|error|failed|not found|stale"#, options: [.regularExpression, .caseInsensitive]) == nil {
                    signatures.mutates = true
                }
                signatures.outputs.append(Output(name: name, text: text(of: output)))
                let json = (try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys, .withoutEscapingSlashes]))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? ""
                signatures.summaries.append("\(name) \(json.count > 120 ? String(json.prefix(119)) + "…" : json)")
                return true
            }
            switch path {
            case "/v1/chat/completions":
                while let item = last(), item["role"] as? String == "tool" {
                    guard result(item["tool_call_id"], item["content"]) else { return rounds }; cursor -= 1
                }
                guard let item = last(), item["role"] as? String == "assistant", let calls = item["tool_calls"] as? [Object] else { return rounds }
                for c in calls {
                    guard c["type"] as? String == "function", let fn = c["function"] as? Object,
                          call(c["id"], fn["name"], fn["arguments"]) else { return rounds }
                }
                cursor -= 1
            case "/v1/messages":
                guard let user = last(), user["role"] as? String == "user", let blocks = user["content"] as? [Object] else { return rounds }
                for b in blocks {
                    guard b["type"] as? String == "tool_result", let content = b["content"],
                          result(b["tool_use_id"], [b["is_error"] ?? false, content]) else { return rounds }
                }
                cursor -= 1
                guard let item = last(), item["role"] as? String == "assistant", let uses = item["content"] as? [Object] else { return rounds }
                for use in uses where use["type"] as? String == "tool_use" {
                    guard call(use["id"], use["name"], use["input"]) else { return rounds }
                }
                cursor -= 1
            default: // Responses API: a batch of function calls followed by their outputs.
                while let item = last(), item["type"] as? String == "function_call_output" {
                    guard result(item["call_id"], item["output"]) else { return rounds }; cursor -= 1
                }
                while let item = last(), item["type"] as? String == "function_call" {
                    guard call(item["call_id"], item["name"], item["arguments"]) else { return rounds }; cursor -= 1
                }
                while let item = last(), item["type"] as? String == "reasoning" || item["role"] as? String == "assistant" { cursor -= 1 }
            }
            guard !signatures.calls.isEmpty, results.isEmpty else { return rounds }
            rounds.append(signatures)
        }
        return rounds
    }

    /// The request with `note` after the last tool results, in the request's own shape. Measured
    /// at a captured 150K-token loop (n=10 per arm): without the note 8–10/10 replies repeated;
    /// with it 1–2/10. Thinking on top saved at most one more in ten at ~37× the time, so the
    /// request's own thinking settings are left as they are.
    static func nudged(path: String, payload: [String: Any], run: Run) -> [String: Any] {
        var payload = payload
        let text = note(run)
        switch path {
        case "/v1/messages":
            // Keep user/assistant alternation: extend the user turn that carries the results.
            guard var history = payload["messages"] as? [Any], var user = history.last as? Object,
                  let blocks = user["content"] as? [Any] else { return payload }
            user["content"] = blocks + [["type": "text", "text": text]]
            history[history.count - 1] = user
            payload["messages"] = history
        case "/v1/responses":
            guard let input = payload["input"] as? [Any] else { return payload }
            payload["input"] = input + [["role": "user", "content": text]]
        default:
            guard let messages = payload["messages"] as? [Any] else { return payload }
            payload["messages"] = messages + [["role": "user", "content": text]]
        }
        return payload
    }

    // omp serializes its own corrective notice as a user message. Never skip a mixed
    // message (e.g. a notice followed by a human instruction), or other user text.
    private static func isLoopNotice(_ message: Object) -> Bool {
        guard message["role"] as? String == "user" else { return false }
        let text: String
        if let value = message["content"] as? String { text = value }
        else if let parts = message["content"] as? [Object], parts.count == 1,
                let kind = parts[0]["type"] as? String, ["text", "input_text"].contains(kind),
                let value = parts[0]["text"] as? String { text = value }
        else { return false }
        return text.hasPrefix("<system-interrupt reason=\"tool_call_loop_detected\">\n") && text.hasSuffix("\n</system-interrupt>")
    }
}
