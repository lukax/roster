import Foundation

@main enum ComponentChecks {
    @MainActor static func main() async throws {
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
        let compactPlans = [
            ("start-anyway needs about 69.3 GiB, only 48.6 GiB live after headroom; registered 0.0 GiB", "Low memory · needs 69.3 GiB, 48.6 free"),
            ("trial 2.0 GiB available after OS reserve; starting may cause swapping", "Low-memory trial · 2.0 GiB free"),
            ("blocked needs about 5.1 GiB, budget is 4.0 GiB; registered 0.0 GiB", "Can’t start · needs 5.1 GiB, 4.0 budget"),
            ("blocked needs about 69.3 GiB, only 48.6 GiB live after headroom; registered 0.0 GiB", "Can’t start · needs 69.3 GiB, 48.6 free"),
            ("blocked Port 8089 is already in use.", "Can’t start · Port 8089 is already in use.")
        ]
        for (plan, expected) in compactPlans {
            var row = stopped
            row.plan = plan
            precondition(row.rowCaption == expected, "Unexpected compact row caption: \(row.rowCaption)")
        }
        precondition(model("stopped", needsSetup: true).caption == "Not installed")
        for (state, text) in [("ready", "Ready"), ("sleeping", "Sleeping"), ("checking", "Checking…")] {
            let row = model(state)
            precondition(row.endpointVerified && PanelModel.registered(state) && row.chatReadiness == text)
            precondition(!model(state, port: 0).endpointVerified)
        }
        precondition(!stopped.endpointVerified && stopped.chatReadiness == "Stopped")
        var launching = stopped
        launching.plan = "start fits"
        launching.launchPending = true
        precondition(launching.isStarting && !launching.canRequestStart && !launching.endpointVerified)
        launching.launchPending = false
        precondition(!launching.isStarting && launching.canRequestStart, "Submission failure must allow Start again")
        precondition(!model("queued/loading (see server.log)").endpointVerified)
        for corruptState in ["none 0 stopped", ""] {
            let corrupt = model(corruptState)
            precondition(corrupt.unavailable && !corrupt.loading, "Unrecognized state must be unavailable: \(corruptState)")
            precondition(corrupt.caption == "Status unavailable · cannot verify server", "Unexpected caption for corrupt state: \(corrupt.caption)")
            precondition(APISetup(models: [corrupt], runtime: true) == .unknown)
        }
        let inspected = LibraryContract.parseInspection(
            "worker=1234\nport=8091\nmode=auto\ncontext=65536\nbackend=mlx\nbudget=4096\nspec=draft-mtp\nextra=foo=bar\nstate=queued/loading (see server.log)\n"
        )
        precondition(inspected == LibraryContract.Inspection(
            workerPID: 1234, port: 8091, portMode: "auto", slotContext: 65536,
            backend: "mlx", budget: "4096", state: "queued/loading (see server.log)"
        ))
        let minimalInspect = LibraryContract.parseInspection("port=0\nmode=auto\ncontext=0\nstate=stopped\n")
        precondition(minimalInspect == LibraryContract.Inspection(
            workerPID: 0, port: 0, portMode: "auto", slotContext: 0,
            backend: "default", budget: "-", state: "stopped"
        ))
        precondition(LibraryContract.parseInspection("port=bad\nmode=auto\ncontext=0\nstate=stopped\n") == nil)
        precondition(LibraryContract.parseInspection("port=0\nmode=auto\ncontext=0\n") == nil)
        let parsedPlan = LibraryContract.parsePlan(
            "context=65536\nbackend=splash\nslots=8\nfuture=ignored\nplan=blocked flag --foo=bar\n"
        )
        precondition(parsedPlan == LibraryContract.Plan(
            slotContext: 65536, backend: "splash", slots: 8, plan: "blocked flag --foo=bar"
        ))
        precondition(LibraryContract.parsePlan("context=4096\nplan=start fits\n") == LibraryContract.Plan(
            slotContext: 4096, backend: "default", slots: nil, plan: "start fits"
        ))
        precondition(LibraryContract.parsePlan("context=4096\n") == nil)
        precondition(LibraryContract.parsePlan("context=65536\nbackend=splash\nvision=1\nplan=start fits")?.hasVision == true)
        precondition(LibraryContract.parseInspection("port=8091\nmode=auto\ncontext=65536\nbackend=splash\nvision=1\nstate=ready")?.hasVision == true)
        let files = " splash 65536 8 bf16 none none\n/model.gguf\n-\n/model.gguf.splash/vision/mmproj.gguf\n/model.gguf.splash"
        precondition(NextStartProfile("39936" + files, expectedPath: "/model.gguf")?.projectorPath != nil)
        precondition(NextStartProfile("36864" + files, expectedPath: "/model.gguf") == nil)
        let disabled = files.replacingOccurrences(of: "/model.gguf.splash/vision/mmproj.gguf", with: "off")
        let textOnly = NextStartProfile("36864" + disabled, expectedPath: "/model.gguf")
        precondition(textOnly?.projectorInstalled == true && textOnly?.projectorPath == nil)
        precondition(NextStartProfile("36863" + disabled, expectedPath: "/model.gguf") == nil)
        precondition(SplashContextPreference.automaticLanes(for: 65536, budgetGiB: 38, vision: true) == 2)
        let rawHub = "local.roster.hub-6a0b99481f04dd668f146ea7e6e4e1df5069e5eafc8dc2c277ec3b1a8dfe148e"
        let memMsg = "Cannot verify the memory reserved by \(rawHub). Stop that model before starting another."
        precondition(PlanContract.referencedModelID(in: memMsg) == "hub-6a0b99481f04dd668f146ea7e6e4e1df5069e5eafc8dc2c277ec3b1a8dfe148e")
        let humanized = PlanContract.humanize(memMsg) { id in id.hasPrefix("hub-") ? "Qwen3.6-35B-A3B" : nil }
        precondition(humanized.contains("Stop Qwen3.6-35B-A3B first") && !humanized.contains("local.roster.") && !humanized.contains("hub-"))
        let flashMsg = PlanContract.humanize("Cannot verify the endpoint for local.roster.deepseek-flash.") { $0 == "deepseek" ? "DeepSeek-V4-Flash" : nil }
        precondition(flashMsg.contains("DeepSeek-V4-Flash") && !flashMsg.contains("local.roster."))
        print("Verified \(cases.count) component states: installing weights or opening the UI never implies an API is serving.")
        await checkCatalogSelection()
        try checkInventory()
    }

    private static func checkInventory() throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        let app = work.appendingPathComponent("Roster.app"), ran = work.appendingPathComponent("inventory-ran")
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func shell(_ script: String) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-eu", "-c", script, "fixture", app.path]
            p.currentDirectoryURL = repo
            try p.run()
            p.waitUntilExit()
            precondition(p.terminationStatus == 0, "Could not prepare signed inventory fixture.")
        }
        // Use the real inventory and package contract. The marker makes even an
        // unsuccessful attempt to run the inventory after tampering observable.
        try shell(#"""
        . ./packaging/runtime.sh
        c="$1/Contents"; h="$c/Helpers"; r="$c/Resources"
        mkdir -p "$c/MacOS" "$h" "$r/scripts/deepseek" "$r/RecoveryKit/packaging"
        /usr/bin/plutil -create xml1 "$c/Info.plist"
        /usr/bin/plutil -insert CFBundleIdentifier -string test.roster.inventory "$c/Info.plist"
        /usr/bin/plutil -insert CFBundlePackageType -string APPL "$c/Info.plist"
        /usr/bin/plutil -insert CFBundleExecutable -string LocalModels "$c/Info.plist"
        version="${release#b} (fixture)"
        printf '#include <stdio.h>\nint main(void) { puts("version: %s"); }\n' "$version" |
          /usr/bin/xcrun clang -x c - -o "$c/MacOS/LocalModels"
        cp "$c/MacOS/LocalModels" "$h/llama-server"
        cp "$h/llama-server" "$h/model-admission"
        /usr/bin/xcrun clang -dynamiclib -x c /dev/null -o "$1/../fixture.dylib"
        for image in $runtime_images; do
          [ "$image" = llama-server ] || cp "$1/../fixture.dylib" "$h/$image"
        done
        printf 'portable %s\n' "$release" > "$r/runtime-kind"
        /usr/bin/plutil -create xml1 "$r/tool-versions.plist"
        /usr/bin/plutil -insert llamaVersion -string "$version" "$r/tool-versions.plist"
        /usr/bin/plutil -insert webVersion -string 'build fixture' "$r/tool-versions.plist"
        cp WebChat.html "$r/"
        cp scripts/models.sh "$r/scripts/"
        cp scripts/deepseek/run.sh "$r/scripts/deepseek/"
        cp packaging/runtime.sh "$r/RecoveryKit/packaging/"
        { printf ': > "$1/../inventory-ran"\n'; cat scripts/tool-inventory.sh; } > "$r/scripts/tool-inventory.sh"
        """#)
        let sign = #"/usr/bin/codesign --force --deep --sign - --timestamp=none "$1""#
        try shell(sign)
        let intact = ToolInventory.inspect(app)
        precondition(LocalComponent.allCases.allSatisfy { !$0.required || intact[$0]?.state == .ready }, "\(intact)")
        precondition(intact[.recovery]?.state == .notChecked, "Non-user installs must not maintain a user's recovery kit.")

        for name in ["llama-server", "libggml-cpu.1.dylib"] {
            let image = app.appendingPathComponent("Contents/Helpers/\(name)"), saved = work.appendingPathComponent(name)
            try fm.removeItem(at: ran)
            try fm.moveItem(at: image, to: saved)
            let broken = ToolInventory.inspect(app)
            precondition(broken[.signature]?.state == .failed && broken[.server]?.state == .failed && broken[.server]?.detail.contains(name) == true)
            precondition(broken[.admission]?.state == .notChecked && !fm.fileExists(atPath: ran.path),
                         "A damaged seal must neither execute bundled code nor certify remaining files.")

            try shell(sign)
            let incomplete = ToolInventory.inspect(app)
            precondition(incomplete[.signature]?.state == .ready && incomplete[.server]?.state == .failed &&
                         incomplete[.server]?.detail.contains(name) == true && incomplete[.recovery]?.state == .notChecked,
                         "A valid signature must not hide the missing \(name).")
            try fm.moveItem(at: saved, to: image)
            try shell(sign)
        }
        print("Verified signed and tampered app diagnostics for missing server and runtime library.")
    }

    @MainActor private static func checkCatalogSelection() async {
        let metadata = [".gitignore", ".gitattributes", "README.md", "config.json", "mmproj-f16.gguf",
                        "Qwen4-Uncensored-LoRA.gguf", "adapter_model.gguf", "imatrix.gguf",
                        "MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf", "MTP/dflash-Qwen4-Q4_K_M.gguf",
                        "ggml-vocab-llama.gguf"].map { HubFile(path: $0, bytes: 12) }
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

        var q8Row = PanelModel(id: "q8", name: "Qwen4-35B-A3B-Uncensored", state: "stopped", port: 0)
        q8Row.weightsPath = "/Models/Qwen4-35B-A3B-Uncensored-Q8_0-00001-of-00002.gguf"
        precondition(q8Row.quantTag == "Q8_0" && !q8Row.isDraftHelper)

        var iq4Row = PanelModel(id: "iq4", name: "Qwen4-35B-A3B-Uncensored", state: "stopped", port: 0)
        iq4Row.weightsPath = "/Models/Qwen4-35B-A3B-Uncensored-AD-IQ4_XS-00001-of-00002.gguf"
        precondition(iq4Row.quantTag == "IQ4_XS" && !iq4Row.isDraftHelper)
        let splashRow = PanelModel(id: "iq4", name: iq4Row.name, state: "ready", port: 8091, isSplash: true)
        precondition(splashRow.endpointVerified && !splashRow.offersWorkerWebUI,
                     "Splash is an API endpoint; its raw port is not a browser chat")

        var dupRow = PanelModel(id: "dup", name: "Qwen4 (Q4_K_M)", state: "stopped", port: 0)
        dupRow.weightsPath = "/Models/Qwen4-UD-Q4_K_M.gguf"
        precondition(dupRow.quantTag == nil)

        var mlxRow = PanelModel(id: "mlx", name: "Qwen4-35B-A3B", state: "stopped", port: 0, isMLX: true)
        mlxRow.weightsPath = "/Models/Qwen4-35B-A3B-oQ4e-mtp"
        precondition(mlxRow.quantTag == "oQ4e" && !mlxRow.isDraftHelper)

        var draftRow = PanelModel(id: "df", name: "dflash-Qwen4-35B-A3B", state: "stopped", port: 0)
        draftRow.weightsPath = "/Models/dflash-Qwen4-35B-A3B-Q4_K_M.gguf"
        draftRow.plan = "start needs about 0.4 GiB"
        precondition(draftRow.quantTag == "Q4_K_M" && !draftRow.isDraftHelper && draftRow.canRequestStart)
        draftRow.weightsPath = "/Models/renamed.gguf"
        draftRow.isDraftHelper = LibraryContract.parsePlan("context=0\ndraft=1\nplan=blocked Not a chat model")!.isDraftHelper
        precondition(draftRow.isDraftHelper && !draftRow.canRequestStart)
        let mlx = ModelCapabilities.launch(vision: true, mlx: true, splash: false)
        precondition(mlx.vision == false && mlx.webUI == false && mlx.thinking == false)
        let activeMLX = PanelModel(id: "mlx", name: "Vision", state: "ready", port: 8080, isMLX: true)
        precondition(!activeMLX.offersWorkerWebUI)
        let declared = ModelCapabilities.launch(vision: true, mlx: false, splash: true)
        let text = ModelCapabilities.reported(by: Data(#"{"modalities":{"vision":false},"chat_template_caps":{"supports_tools":true,"supports_tool_calls":false,"supports_thinking":false},"chat_template":"{% if enable_thinking %}"}"#.utf8))
        let resolved = text.resolvingUnknowns(from: declared)
        precondition(resolved.vision == false && resolved.thinking == false && resolved.tools == false)
        let unknown = ModelCapabilities.reported(by: Data(#"{"capabilities":["vision","tools"]}"#.utf8))
        precondition(unknown.vision == nil && unknown.tools == nil && unknown.thinking == nil)
        precondition(ModelCapabilities.reported(by: Data(#"{"chat_template":"{# {% if enable_thinking %} #} enable_thinking"}"#.utf8)).thinking == false)
        precondition(ModelCapabilities.reported(by: Data(#"{"chat_template":"{{ 'enable_thinking' }}"}"#.utf8)).thinking == false)
        precondition(ModelCapabilities.reported(by: Data(#"{"chat_template":"{% if enable_thinking is defined %}"}"#.utf8)).thinking == true)
        precondition(Hub.isDraftSidecar("MTP/dflash-Qwen4-35B-A3B-Q4_K_M.gguf") && !Hub.isDraftSidecar("Qwen4-35B-A3B-Q8_0.gguf"))
        precondition(PanelModel.quantHelp("Q8_0").contains("8-bit") && PanelModel.quantHelp("IQ4_XS").contains("4-bit"))
        precondition(PanelModel.quantHelp("BF16").contains("16-bit") && PanelModel.quantHelp("NVFP4").contains("4-bit"))

        print("Verified model-only catalog selection and repositories without weights.")
    }
}
