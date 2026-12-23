import SwiftUI

struct QuickAskView: View {
    enum Command {
        case send, selection, window, clipboard, library, dismiss
    }
    @ObservedObject var draft: QuickAskDraft
    let model: PanelModel?
    let perform: (Command) -> Void
    @FocusState private var focused: Bool

    private var canSend: Bool { model != nil && !draft.question.isEmpty && draft.question.utf8.count <= QuickAskDraft.maxQuestionBytes }
    static let choices: [(String, String, Command)] =
        [("Explain selected text", "text.cursor", .selection), ("Ask about a window", "macwindow", .window),
         ("Summarize clipboard", "doc.on.clipboard", .clipboard), ("Model library", "square.grid.2x2", .library)]

    private var promptField: some View {
        PanelInput(symbol: "sparkle.magnifyingglass", clearLabel: "Clear Quick Ask",
                   clear: draft.hasContent ? { draft.clear() } : nil) {
            TextField(draft.source == nil ? "Ask anything…" : "Ask about this text…", text: $draft.prompt, axis: .vertical)
                .font(.body).lineLimit(1...5).focused($focused)
                .accessibilityLabel("Quick Ask prompt")
                .onSubmit {
                    if !draft.hasContent, let row = draft.highlight { perform(Self.choices[row].2) }
                    else if canSend { perform(.send) }
                }
                .onChange(of: draft.prompt) { draft.highlight = nil; draft.error = nil }
                .task(id: draft.focusRequest) {
                    await Task.yield()
                    if !Task.isCancelled { focused = true }
                }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            promptField

            if let error = draft.error {
                Text(verbatim: error).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                if draft.needsAccessibility && !ComputerPermission.accessibility.granted {
                    Button("Request Accessibility…") { ComputerPermission.accessibility.request() }.controlSize(.small)
                }
            } else if draft.question.utf8.count > QuickAskDraft.maxQuestionBytes {
                Text("Shorten your question to 8 KB or less.").font(.caption).foregroundStyle(.orange)
            }
            if let source = draft.source {
                HStack {
                    Text(source.label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Spacer()
                    Menu("Instruction") {
                        ForEach(TextAction.allCases, id: \.self) { action in
                            Button(action == .ask ? "Custom" : action.rawValue.capitalized) {
                                draft.prompt = action.instruction
                                draft.focusRequest += 1
                            }
                        }
                    }.fixedSize().controlSize(.small)
                }
                ScrollView {
                    Text(verbatim: source.text).font(.body).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }.rowSurface()
            } else if draft.prompt.isEmpty {
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(spacing: 3) {
                            ForEach(Self.choices.indices, id: \.self) { index in
                                let choice = Self.choices[index]
                                Button { perform(choice.2) } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: choice.1).frame(width: 20).foregroundStyle(.secondary)
                                        Text(choice.0)
                                        Spacer()
                                        Text("⌘\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    }.font(.callout).padding(.horizontal, 9).padding(.vertical, 8).contentShape(Rectangle())
                                        .background(draft.highlight == index ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 8))
                                        .hoverSurface(cornerRadius: 8)
                                }.buttonStyle(.plain)
                                    .accessibilityLabel(choice.0)
                                    .accessibilityAddTraits(draft.highlight == index ? .isSelected : [])
                                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command).id(index)
                            }
                        }
                    }.onChange(of: draft.highlight) { _, row in
                        guard let row else { return }
                        scroll.scrollTo(row)
                        AccessibilityNotification.Announcement(Self.choices[row].0).post()
                    }
                }
            } else { Spacer(minLength: 0) }
            Divider()
            HStack {
                if let model {
                    StatusDot(color: model.tint, size: 6)
                    Text(verbatim: model.name).lineLimit(1).truncationMode(.middle).help(model.name)
                    Spacer(minLength: 4)
                    Button("Send to chat") { perform(.send) }
                        .buttonStyle(.borderedProminent).disabled(!canSend).keyboardShortcut(.return, modifiers: .command)
                } else {
                    Text("Start a model to send.").foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("Open library") { perform(.library) }.buttonStyle(.borderedProminent)
                }
            }.font(.callout).controlSize(.small)
        }.panelColumn().padding(14)
    }
}
