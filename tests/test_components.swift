import Foundation

@main enum ComponentChecks {
    static func main() {
        func model(_ state: String, port: Int = 8089, needsSetup: Bool = false) -> PanelModel {
            PanelModel(id: "test", name: "Test", state: state, port: port, needsSetup: needsSetup)
        }
        let stopped = model("stopped"), ready = model("ready"), failed = model("not running (check log)")
        let cases: [([PanelModel], Bool, APISetup)] = [
            ([], true, .needsModel), ([stopped], false, .missingRuntime), ([stopped], true, .stopped),
            ([model("stopped", needsSetup: true)], true, .needsModel),
            ([model("stopped", needsSetup: true), stopped], true, .stopped),
            ([model("queued/loading (see server.log)")], true, .starting), ([failed], true, .failed),
            ([model("unknown (cannot verify endpoint)")], true, .unknown), ([model("ready", port: 0)], true, .unknown),
            ([model("sleeping")], true, .sleeping), ([ready, model("sleeping")], true, .serving),
            ([ready, failed], true, .serving), ([ready], false, .serving)
        ]
        for (models, runtime, expected) in cases {
            let actual = APISetup(models: models, runtime: runtime)
            precondition(actual == expected, "Expected \(expected), got \(actual) for \(models.map(\.state))")
        }
        let plans = [
            ("start needs about 0.7 GiB; model budget 4.0 GiB", "Ready to start · needs about 0.7 GiB"),
            ("blocked needs about 5.1 GiB, budget is 4.0 GiB; registered 0.0 GiB", "Can’t start · needs about 5.1 GiB, budget is 4.0 GiB"),
            ("blocked needs about 3.0 GiB, only 1.0 GiB live after headroom; registered 0.0 GiB", "Can’t start · needs about 3.0 GiB, only 1.0 GiB live after headroom"),
            ("switch stopping other models may make room; needs about 3.0 GiB", "Other models may need to stop to free memory."),
            ("trial 2.0 GiB available after OS reserve; starting may cause swapping", "Low-memory trial · 2.0 GiB available after OS reserve"),
            ("blocked Missing or incomplete installed GGUF files.", "Can’t start · Missing or incomplete installed GGUF files."),
            ("blocked Port 8089 is already in use.", "Can’t start · Port 8089 is already in use."),
            ("unexpected result", "Start check unavailable"), ("", "Start check unavailable")
        ]
        for (plan, expected) in plans {
            var row = stopped
            row.plan = plan
            precondition(row.caption == expected, "Unexpected admission caption: \(row.caption)")
        }
        precondition(model("stopped", needsSetup: true).caption == "Not installed")
        for (state, text) in [("ready", "Ready"), ("sleeping", "Sleeping"), ("checking", "Checking…")] {
            let row = model(state)
            precondition(row.endpointVerified && PanelModel.registered(state) && row.chatReadiness == text)
            precondition(!model(state, port: 0).endpointVerified)
        }
        precondition(!stopped.endpointVerified && stopped.chatReadiness == "Stopped")
        precondition(!model("queued/loading (see server.log)").endpointVerified)
        print("Verified \(cases.count) component states: installing weights or opening the UI never implies an API is serving.")
    }
}
