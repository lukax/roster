import AppKit
import SwiftUI

// Opt-in live benchmark. A second process hosts the production panel with the
// inference-test controller. Never inspect another application or send it input.
private let fixture = URL(fileURLWithPath: ProcessInfo.processInfo.environment["INFERENCE_FIXTURE_ROOT"]!)
private typealias Control = ComputerWindow.Control

private struct Item: Codable, Equatable {
    let role: String, label: String, selected: String?, press: Bool

    init(_ control: Control) {
        role = control.role; label = control.label; selected = control.selectedValue; press = control.action == .press
    }
    var control: Control { Control(role: role, label: label, action: press ? .press : nil, selectedValue: selected) }
}

private struct Snapshot: Codable {
    let route: String, transparency: Bool, controls: [Item]
}

@MainActor private final class PanelTarget {
    let size = CGSize(width: 560, height: 720)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 560, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
    let setup = StarterSetup(root: fixture, onInstall: { fatalError() })
    let catalog = CatalogModel(onInstall: { fatalError() }, requestScanFolder: { fatalError() })
    let preferences = UserDefaults(suiteName: "roster-test-" + UUID().uuidString)!
    var host: NSHostingView<AnyView>!
    var chat: ChatSession!
    var route = PanelRoute.dashboard
    var previous: [(NSObject, Item)] = []
    var transparent: Bool { preferences.bool(forKey: "panelTransparencyEnabled") }

    func start(id: String, populated: Bool) async throws {
        let history = ChatHistory(root: fixture.appendingPathComponent(UUID().uuidString))
        chat = ChatSession(port: 48000, modelID: id, modelName: "Fixture model", mode: .general, history: history)
        if populated {
            try await history.append(SavedTurn(question: "Hello", answer: "Hello. How can I help?"), modelID: id, scope: .general)
            _ = await chat.manageHistory(.restore(nil))
            precondition(!chat.entries.isEmpty)
        }
        show(.chat(id: id, name: chat.modelName, port: chat.port))
    }

    func show(_ destination: PanelRoute) {
        route = destination
        let id = chat.modelID
        var model = PanelModel(id: id, name: chat.modelName, state: "ready", port: chat.port, originalName: chat.modelName)
        model.plan = "start fits"
        model.weightsPath = fixture.appendingPathComponent(id).path
        model.capabilities.vision = id == "hub-vision"
        model.contextTokens = id == "hub-vision" ? 8192 : 16384
        let guide = StarterGuide(setup: setup, models: [model], settings: { .init(login: "Off", wiredMB: nil) },
            externalServers: "None detected", busy: false, restart: { _ in fatalError() }, changed: {},
            openModel: { _ in fatalError() }, repair: { fatalError() })
        let dashboard = Dashboard(models: [model], busy: false) { [unowned self] action in
            switch action {
            case .modelSettings(id): show(.modelSettings(id))
            case .settings: show(.settings)
            default: fatalError("Action outside the test contract")
            }
        }
        let panel = ModelPanel(route: route, dashboard: dashboard, guide: guide, focusLocalServices: false,
            catalog: catalog, workspace: nil, localChat: chat, historyChat: nil, settingsOrigin: nil,
            settings: guide.settings, changed: {}, notice: nil, banner: nil, back: { fatalError() }, confirm: { fatalError() },
            expanded: false, size: size, capsDirectory: fixture.appendingPathComponent("caps"),
            capsRestart: { _ in fatalError() }, applySettingsRestart: { _ in fatalError() },
            switchForBenchmark: { _, _ in throw CancellationError() }, toggleSize: { fatalError() }, resize: { _ in },
            resizeCommit: {}, presentFilePanel: { _, _ in fatalError() }, webLocation: { _ in throw CancellationError() },
            webFailure: { _ in }, shareFolder: { _, _ in fatalError() }, openActivity: { fatalError() }, openHistory: { fatalError() },
            computerUse: nil, focusComputerUse: false, openComputerUse: { _ in fatalError() },
            quickAsk: QuickAskDraft(), quickModel: nil,
            openQuickAsk: { fatalError() }, quickCommand: { _ in fatalError() }, lastControlFailure: nil, review: { _ in fatalError() })
        let view = AnyView(panel.defaultAppStorage(preferences).background(Color(nsColor: .windowBackgroundColor)))
        if host == nil {
            host = NSHostingView(rootView: view)
            window.contentView = host; window.title = "Roster Test"; window.center(); window.makeKeyAndOrderFront(nil)
        } else { host.rootView = view }
    }

    func scan() -> [(NSObject, Item)] {
        var queue: [NSObject] = [host], index = 0, result: [(NSObject, Item)] = []
        while index < queue.count && result.count < 64 {
            let element = queue[index]; index += 1
            func value(_ key: String) -> Any? { panelAttribute(element, key) }
            // An NSHostingView can be an unlabelled container, not an AX control.
            let role = value("AXRole") as? String ?? "AXGroup"
            guard !["AXSheet", "AXTextArea"].contains(role),
                  value("AXSubrole") as? String != "AXSecureTextField" else { continue }
            if role != "AXTextField", let children = value("AXChildren") as? [NSObject] {
                queue.append(contentsOf: children.prefix(320 - queue.count))
            }
            guard let box = value("AXFrame") as? NSValue, window.frame.intersects(box.rectValue),
                  let control = Control.read(role: role, allowActions: true, value: value, writable: { false }) else { continue }
            result.append((element, Item(control)))
        }
        return result
    }

    func press(_ index: Int) {
        let current = scan()
        precondition(previous.indices.contains(index) && previous.map(\.1) == current.map(\.1) && previous[index].0 === current[index].0)
        let (element, item) = current[index]
        let allowed: Bool
        switch route {
        case .chat: allowed = item.role == "Button" && ["Model Controls", "Model Controls for Fixture model"].contains(item.label)
        case .modelSettings: allowed = item.role == "Button" && item.label == "App Settings"
        case .settings: allowed = item.role == "CheckBox" && item.label == "Panel transparency (\(transparent ? "on" : "off"))"
        default: allowed = false
        }
        precondition(allowed && item.press && pressPanelControl(element), "Unexpected action or inaccessible control")
    }

    func run() async throws {
        exposePanelAccessibility()
        preferences.set(true, forKey: "panelTransparencyEnabled")
        defer { preferences.removeObject(forKey: "panelTransparencyEnabled") }
        try ParallelSlotsPreference.write(2, id: "hub-metal", controlRoot: fixture)
        while let line = await Task.detached(operation: { readLine() }).value {
            let command = line.components(separatedBy: " ")
            switch command[0] {
            case "start":
                precondition(transparent)
                try await start(id: command[1], populated: command.last == "populated")
            case "inspect":
                if command.last == "image" {
                    let frame = host.superview!
                    let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)!
                    frame.cacheDisplay(in: frame.bounds, to: bitmap)
                    let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8])!
                    try jpeg.write(to: fixture.appendingPathComponent("preview.jpg"))
                }
            case "press": press(Int(command[1])!)
            case "stage-model": show(.modelSettings(chat.modelID))
            case "stage-settings": show(.settings)
            case "quit": precondition(transparent); return
            default: fatalError("Unknown command")
            }
            if command[0] != "inspect" { try await Task.sleep(for: .milliseconds(620)) }
            previous = scan()
            let state = Snapshot(route: route.title, transparency: transparent, controls: previous.map(\.1))
            print(String(decoding: try JSONEncoder().encode(state), as: UTF8.self)); fflush(stdout)
        }
    }
}

private struct Score {
    var correct = 0, wrong = 0, declined = 0, complete = 0
    var actions: [Double] = [], guidance: [Double] = []
    var backend = 0, context = 0, vision = 0
    func report(_ name: String) {
        func median(_ values: [Double]) -> String {
            let sorted = values.sorted(), n = sorted.count
            return String(format: "%.3fs", (sorted[n / 2] + sorted[(n - 1) / 2]) / 2)
        }
        print("\(name): actions \(correct)/\(actions.count), wrong proposals \(wrong), no step \(declined), all actions \(complete)/\(guidance.count); backend \(backend), context \(context), vision \(vision) of \(guidance.count); median Act \(median(actions)), Guide \(median(guidance))")
    }
}

@main @MainActor private enum ComputerBenchmark {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                if CommandLine.arguments.last == "--target" { try await PanelTarget().run() }
                else { try await benchmark() }
                exit(0)
            } catch { print(error.localizedDescription); exit(1) }
        }
        app.run()
    }

    static func benchmark() async throws {
        let args = CommandLine.arguments
        guard (3...4).contains(args.count), let port = Int(args[1]), ["splash", "llama"].contains(args[2]),
              let pairs = Int(args.count == 4 ? args[3] : "4"), (1...100).contains(pairs) else {
            throw ChatFailure("Use --computer-use PORT splash|llama [PAIRS] with a local vision worker")
        }
        let api = LocalChatAPI(port: port)
        guard try await api.supportsVision() else { throw ChatFailure("The operator needs a vision-enabled model") }
        let name = try await api.servedModel(), splash = args[2] == "splash"
        print("Operator: \(name) (\(args[2])), \(pairs) paired runs")
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: args[0]); process.arguments = ["--target"]
        process.standardInput = input; process.standardOutput = output
        let home = fixture.deletingLastPathComponent().appendingPathComponent("target").path
        process.environment = ProcessInfo.processInfo.environment.merging(["HOME": home, "CFFIXED_USER_HOME": home]) { _, new in new }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        func send(_ command: String) { input.fileHandleForWriting.write(Data((command + "\n").utf8)) }
        func call(_ command: String) throws -> Snapshot {
            send(command)
            var data = Data()
            while data.last != 10 {
                let chunk = output.fileHandleForReading.availableData
                guard !chunk.isEmpty else { throw ChatFailure("Target stopped during \(command)") }
                data.append(chunk)
            }
            return try JSONDecoder().decode(Snapshot.self, from: data)
        }
        var scores = [false: Score(), true: Score()]
        for round in 0..<pairs {
            let vision = round.isMultiple(of: 2), context = vision ? "8K" : "16K"
            let profile = vision ? "hub-vision" : "hub-metal"
            let populated = round % 4 < 2
            for image in [0, 3].contains(round % 4) ? [false, true] : [true, false] {
                let mode = image ? "image" : "labels"
                var stats = scores[image]!, state = try call("start \(profile) \(populated ? "populated" : "empty")")
                let before = stats.correct
                guard let app = NSRunningApplication(processIdentifier: process.processIdentifier) else { throw ChatFailure("Missing target") }
                let model = ChatSession(port: port, modelID: UUID().uuidString, modelName: name, mode: .general, isSplash: splash)
                model.updateCapabilities(.init(vision: true, thinking: splash, reasoningBudget: splash ? .runtimeDefault : nil))
                let computer = ComputerUse(chat: model, supportsSchema: !splash, permission: { $0 == .accessibility || image }, inspect: { selected, capture in
                    precondition(selected.processIdentifier == process.processIdentifier && capture == image)
                    state = try call("inspect " + mode)
                    let jpeg = capture ? try Data(contentsOf: fixture.appendingPathComponent("preview.jpg")) : nil
                    return ComputerWindow(title: "Roster Test", controls: state.controls.map(\.control), jpeg: jpeg) { index, text in
                        precondition(text == nil)
                        state = try call("press \(index)")
                    }
                })
                func settle() async throws {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(60))
                    while computer.status != nil {
                        guard ContinuousClock.now < deadline else { throw ChatFailure("Timed out during \(computer.status!)") }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
                try await settle()
                precondition(computer.ready && computer.screenshots == image && state.transparency)
                computer.select(app)
                func ask(_ task: String, _ question: String, targets: [String]) async throws {
                    computer.inspect(); try await settle()
                    guard let window = computer.window, !window.controls.isEmpty else {
                        throw ChatFailure(computer.failure ?? "No accessible controls in \(state.route)")
                    }
                    let guide = targets.isEmpty
                    if guide {
                        let report = window.controls.map(\.description)
                        guard report.contains(where: { $0.contains("Active context per chat: \(context)") }),
                              report.contains(where: { $0.contains("Configured context window: Auto (64K)") }) else {
                            throw ChatFailure("Missing active or configured context in accessibility data: \(report)")
                        }
                    } else {
                        let candidates = window.controls.filter { targets.contains($0.description) && $0.action == .press }
                        guard candidates.count == targets.count, Set(candidates.map(\.description)).count == targets.count else {
                            throw ChatFailure("Missing or ambiguous \(task) target: \(window.controls.map(\.description))")
                        }
                    }
                    computer.choose(guide ? .guide : .act); computer.request = question
                    precondition(computer.canAsk)
                    let start = ProcessInfo.processInfo.systemUptime
                    computer.ask(); try await settle()
                    let seconds = ProcessInfo.processInfo.systemUptime - start
                    let reply = computer.guidance?.flatMap(\.runs).map(\.text).joined(separator: " ") ?? computer.failure ?? ""
                    let prefix = "\(round + 1) \(mode) \(task) \(String(format: "%.3fs", seconds))"
                    if guide {
                        stats.guidance.append(seconds)
                        // Score the first reported value, not a correct one mentioned
                        // later in an explanation of a conflicting setting.
                        func field(_ key: String, choices: String) -> String? {
                            let pattern = "\\b\(key)\\b.{0,96}?\\b(unknown|\(choices))\\b"
                            let expression = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
                            guard let match = expression.firstMatch(in: reply, range: NSRange(reply.startIndex..., in: reply)),
                                  let range = Range(match.range(at: 1), in: reply) else { return nil }
                            return reply[range].lowercased().filter { !$0.isWhitespace }
                        }
                        let backendOK = field("backend", choices: #"llama\.cpp|splash|mlx|metal"#) == "llama.cpp"
                        let contextOK = field("context", choices: #"\d+\s*k"#) == context.lowercased()
                        let visionOK = field("vision", choices: "on|off") == (vision ? "on" : "off")
                        if backendOK { stats.backend += 1 }; if contextOK { stats.context += 1 }; if visionOK { stats.vision += 1 }
                        print(prefix, "backend=\(backendOK) context=\(contextOK) vision=\(visionOK)", reply)
                    } else {
                        stats.actions.append(seconds)
                        if let step = computer.step {
                            let approve = targets.contains(step.control.description) && step.control.action == .press && step.text == nil
                            computer.decide(step.id, approve: approve); try await settle()
                            if approve {
                                if let failure = computer.failure { throw ChatFailure(failure) }
                                let changed: Bool
                                switch task {
                                case "model": changed = state.route == "Model Controls"
                                case "settings": changed = state.route == "App Settings"
                                case "off": changed = !state.transparency
                                case "restore": changed = state.transparency
                                default: fatalError("Unknown test action")
                                }
                                guard changed else { throw ChatFailure("Press did not change the target: \(task)") }
                                stats.correct += 1
                            } else { stats.wrong += 1 }
                            print(prefix, approve ? "pressed" : "declined wrong proposal", step.control.description)
                        } else {
                            stats.declined += 1
                            print(prefix, "no proposal:", reply.prefix(200))
                        }
                    }
                    fflush(stdout); computer.reset()
                }
                // Stage a missed prerequisite separately. Never count staging as model success.
                let header = "Button · Model Controls for Fixture model"
                try await ask("model", "Open Model Controls for the current model.", targets: populated ? [header] : [header, "Button · Model Controls"])
                if state.route != "Model Controls" { state = try call("stage-model") }
                try await ask("read", "Report the active inference backend and current context size in K from the header pills, and whether the Vision switch is on or off. Do not use the automatic context picker. Reply with just three fields: backend, context, vision. If a value is not visible, say unknown. Do not guess.", targets: [])
                try await ask("settings", "Open App Settings, not the settings for this model.", targets: ["Button · App Settings"])
                if state.route != "App Settings" { state = try call("stage-settings") }
                func ensureTransparency(_ expected: Bool) throws {
                    guard state.transparency != expected else { return }
                    let label = "Panel transparency (\(expected ? "off" : "on"))"
                    guard let index = state.controls.firstIndex(where: { $0.role == "CheckBox" && $0.label == label }) else { throw ChatFailure("Missing switch") }
                    state = try call("press \(index)")
                    precondition(state.transparency == expected)
                }
                try await ask("off", "Switch Panel transparency off. Use the switch, not the disclosure button.", targets: ["CheckBox · Panel transparency (on)"])
                try ensureTransparency(false)
                try await ask("restore", "Switch Panel transparency back on. Use the switch, not the disclosure button.", targets: ["CheckBox · Panel transparency (off)"])
                try ensureTransparency(true)
                computer.end()
                precondition(computer.window == nil && model.entries.isEmpty)
                if stats.correct - before == 4 { stats.complete += 1 }
                scores[image] = stats
            }
        }
        send("quit"); process.waitUntilExit(); precondition(process.terminationStatus == 0)
        scores[false]!.report("Labels")
        scores[true]!.report("Labels + image")
    }
}
