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
            ([ready, failed], true, .serving), ([ready], false, .serving)
        ]
        for (models, runtime, expected) in cases {
            let actual = APISetup(models: models, runtime: runtime)
            precondition(actual == expected, "Expected \(expected), got \(actual) for \(models.map(\.state))")
        }
        print("Verified \(cases.count) component states: installing weights or opening the UI never implies an API is serving.")
    }
}
