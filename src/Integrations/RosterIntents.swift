#if !ROSTER_ADHOC
import AppIntents
import AppKit

private struct RosterUnavailable: LocalizedError {
    var errorDescription: String? { "Open Roster and try again." }
}

@MainActor
private func rosterControls() throws -> Controls {
    guard let controls = NSApp?.delegate as? Controls else { throw RosterUnavailable() }
    return controls
}

struct OpenQuickAskIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Quick Ask"
    static var description = IntentDescription("Open Quick Ask in the Roster menu bar.", searchKeywords: ["chat", "prompt"])
    static var openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult {
        try rosterControls().openQuickAsk()
        return .result()
    }
}

struct DraftQuestionIntent: AppIntent {
    static var title: LocalizedStringResource = "Draft Question in Roster"
    static var description = IntentDescription("Open an editable question in Quick Ask without sending it.",
                                               searchKeywords: ["quick ask", "chat", "prompt"])
    static var openAppWhenRun = true

    @Parameter(title: "Question", requestValueDialog: "What would you like to draft?",
               inputConnectionBehavior: .connectToPreviousIntentResult)
    var question: String

    static var parameterSummary: some ParameterSummary { Summary("Draft \(\.$question) in Roster") }

    @MainActor func perform() async throws -> some IntentResult {
        try rosterControls().openQuickAsk(question: question)
        return .result()
    }
}

struct AskRosterIntent: AppIntent {
    static var title: LocalizedStringResource = "Ask Roster"
    static var description = IntentDescription("Ask a running local model and return its answer as text.", searchKeywords: ["question", "prompt"])

    @Parameter(title: "Question", requestValueDialog: "What would you like to ask?",
               inputConnectionBehavior: .connectToPreviousIntentResult)
    var text: String

    static var parameterSummary: some ParameterSummary { Summary("Ask Roster \(\.$text)") }

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let answer = try await rosterControls().automationAnswer(text, summarize: false)
        return .result(value: answer, dialog: "\(answer)")
    }
}

struct SummarizeTextIntent: AppIntent {
    static var title: LocalizedStringResource = "Summarize Text"
    static var description = IntentDescription("Return a summary written by a running local model.", searchKeywords: ["summary", "condense"])

    @Parameter(title: "Text", requestValueDialog: "What text would you like to summarize?",
               inputConnectionBehavior: .connectToPreviousIntentResult)
    var text: String

    static var parameterSummary: some ParameterSummary { Summary("Summarize \(\.$text) with Roster") }

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let summary = try await rosterControls().automationAnswer(text, summarize: true)
        return .result(value: summary, dialog: "\(summary)")
    }
}

struct ListRunningModelsIntent: AppIntent {
    static var title: LocalizedStringResource = "List Running Models"
    static var description = IntentDescription("Return the names of the models running in Roster.", searchKeywords: ["active", "status"])

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<[String]> & ProvidesDialog {
        let models = try await rosterControls().automationModels()
        let message = models.isEmpty ? "No models are running." : models.joined(separator: ", ")
        return .result(value: models, dialog: "\(message)")
    }
}

struct OpenModelLibraryIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Model Library"
    static var description = IntentDescription("Browse local models in the Roster menu bar.", searchKeywords: ["installed", "models"])
    static var openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult {
        try rosterControls().openModelLibrary()
        return .result()
    }
}

struct RosterShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenQuickAskIntent(),
                    phrases: ["Open Quick Ask in \(.applicationName)", "Open \(.applicationName) chat"],
                    shortTitle: "Open Quick Ask", systemImageName: "text.bubble")
        AppShortcut(intent: DraftQuestionIntent(),
                    phrases: ["Draft a question in \(.applicationName)", "Prepare a prompt in \(.applicationName)"],
                    shortTitle: "Draft Question", systemImageName: "square.and.pencil")
        AppShortcut(intent: AskRosterIntent(),
                    phrases: ["Ask \(.applicationName)", "Ask \(.applicationName) a question"],
                    shortTitle: "Ask Roster", systemImageName: "questionmark.bubble")
        AppShortcut(intent: SummarizeTextIntent(),
                    phrases: ["Summarize text with \(.applicationName)", "Summarize this with \(.applicationName)"],
                    shortTitle: "Summarize Text", systemImageName: "text.alignleft")
        AppShortcut(intent: ListRunningModelsIntent(),
                    phrases: ["List running models in \(.applicationName)", "What models are running in \(.applicationName)"],
                    shortTitle: "List Running Models", systemImageName: "list.bullet")
        AppShortcut(intent: OpenModelLibraryIntent(),
                    phrases: ["Open the \(.applicationName) model library", "Show my \(.applicationName) models"],
                    shortTitle: "Open Model Library", systemImageName: "books.vertical")
    }
}
#endif
