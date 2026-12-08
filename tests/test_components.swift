import Foundation

@main enum ComponentChecks {
    @MainActor static func main() async {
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
            ("start-anyway needs about 69.3 GiB, only 48.6 GiB live after headroom; registered 0.0 GiB", "Low available memory · needs about 69.3 GiB, only 48.6 GiB live after headroom"),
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
        let rawHub = "local.roster.hub-6a0b99481f04dd668f146ea7e6e4e1df5069e5eafc8dc2c277ec3b1a8dfe148e"
        let memMsg = "Cannot verify the memory reserved by \(rawHub). Stop that model before starting another."
        precondition(PlanContract.referencedModelID(in: memMsg) == "hub-6a0b99481f04dd668f146ea7e6e4e1df5069e5eafc8dc2c277ec3b1a8dfe148e")
        let humanized = PlanContract.humanize(memMsg) { id in id.hasPrefix("hub-") ? "Qwen3.6-35B-A3B" : nil }
        precondition(humanized.contains("Stop Qwen3.6-35B-A3B first") && !humanized.contains("local.roster.") && !humanized.contains("hub-"))
        let flashMsg = PlanContract.humanize("Cannot verify the endpoint for local.roster.deepseek-flash.") { $0 == "deepseek" ? "DeepSeek-V4-Flash" : nil }
        precondition(flashMsg.contains("DeepSeek-V4-Flash") && !flashMsg.contains("local.roster."))
        print("Verified \(cases.count) component states: installing weights or opening the UI never implies an API is serving.")
        await checkCatalogSelection()
    }

    @MainActor private static func checkCatalogSelection() async {
        let metadata = [".gitignore", ".gitattributes", "README.md", "config.json", "mmproj-f16.gguf",
                        "Qwen4-Uncensored-LoRA.gguf", "adapter_model.gguf", "imatrix.gguf",
                        "MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf", "ggml-vocab-llama.gguf"].map { HubFile(path: $0, bytes: 12) }
        let first = "split/model-00001-of-00002.gguf"
        let second = "split/model-00002-of-00002.gguf"
        let broken = [
            HubFile(path: "docs/metadata.json", bytes: -1),
            HubFile(path: "empty.gguf", bytes: 0),
            HubFile(path: "bad-00000-of-00003.gguf", bytes: 100),
            HubFile(path: "mixed-01-of-02.gguf", bytes: 200),
            HubFile(path: "mixed-2-of-02.gguf", bytes: 100),
            HubFile(path: "missing-size-01-of-02.gguf", bytes: 300),
            HubFile(path: "missing-size-02-of-02.gguf", bytes: -1),
            HubFile(path: "ambiguous.gguf", bytes: 50), HubFile(path: "ambiguous.gguf", bytes: 60)
        ]
        let weights = broken + [
            HubFile(path: second, bytes: 300), HubFile(path: "small.gguf", bytes: 200),
            HubFile(path: "incomplete-00001-of-00002.gguf", bytes: 400), HubFile(path: first, bytes: 500)
        ]
        let catalog = CatalogModel(loadRevision: { id in
            HubRevision(repo: id, sha: String(repeating: "a", count: 40),
                        files: id == "org/weights" ? metadata + weights : metadata)
        }, onInstall: {}, requestScanFolder: {})
        catalog.select("org/weights")
        while catalog.loading { await Task.yield() }
        precondition(catalog.modelFiles.map(\.path) == ["small.gguf", first])
        precondition(catalog.modelFiles.last?.bytes == 800, "The choice should show the whole split model's size")
        precondition(catalog.revision?.files.contains { $0.path == second && $0.bytes == 300 } == true)
        if let revision = catalog.revision {
            precondition(Hub.selectedEntryIDs(revision, paths: [first]).count == 1)
            for invalid in ["bad-00000-of-00003.gguf", "mixed-01-of-02.gguf", "missing-size-01-of-02.gguf", "ambiguous.gguf"] {
                precondition(Hub.selectedEntryIDs(revision, paths: [invalid]).isEmpty)
            }
        }
        catalog.filter = "small"
        precondition(catalog.visibleFiles.map(\.path) == ["small.gguf"])
        catalog.selectAll()
        precondition(catalog.chosen == Set(["small.gguf", first]), "Select All included repository housekeeping or lost a filtered model")
        catalog.select("org/docs")
        while catalog.loading { await Task.yield() }
        catalog.selectAll()
        precondition(catalog.modelFiles.isEmpty && catalog.visibleFiles.isEmpty && catalog.chosen.isEmpty)
        print("Verified model-only catalog selection and repositories without weights.")
    }
}
