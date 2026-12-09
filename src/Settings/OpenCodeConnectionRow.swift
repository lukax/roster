import SwiftUI

@MainActor
struct OpenCodeConnectionRow: View {
    @ObservedObject var router: LocalModelRouter
    let routerEnabled: Bool

    private enum Installation {
        case checking, unavailable, known([String: Any]?)
    }

    private struct Review {
        let preview: OpenCodeSetup.Preview
        let provider: [String: Any]

        func isCurrent(_ current: [String: Any]?) -> Bool {
            guard let current else { return false }
            return (provider as NSDictionary).isEqual(to: current)
        }
    }

    private final class Form: ObservableObject {
        @Published var installation = Installation.checking
        @Published var review: Review?
        @Published var showExisting = false
        @Published var error: String?
        @Published var saved = false
    }
    @StateObject private var form = Form()

    private var currentProvider: [String: Any]? { routerEnabled ? router.openCodeProvider() : nil }

    var body: some View {
        let current = currentProvider
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if form.review == nil {
                    switch form.installation {
                    case .known(let existing):
                        Button(existing == nil ? "Connect OpenCode…" : "Review changes…") { beginReview() }
                            .disabled(current == nil)
                    case .unavailable:
                        Button("Check again") { inspect() }
                    case .checking:
                        EmptyView()
                    }
                }
                Text("OpenCode: \(status(for: current))")
            }.controlSize(.small)

            if !routerEnabled {
                Text("Turn on Unified API router in Preferences to connect OpenCode.")
            } else if !router.running {
                Text(router.lastError ?? "Waiting for the unified router to start…")
            } else if current == nil {
                Text("Start a model and wait for Roster to verify its context size before connecting OpenCode.")
            }
            if let review = form.review { reviewDetails(review, current: current) }
            if let error = form.error {
                Text(verbatim: error).foregroundStyle(.orange).textSelection(.enabled)
            } else if form.saved {
                Text("Configuration saved. Restart OpenCode to load the change.")
            }
        }
        .onAppear { inspect() }
    }

    private func status(for current: [String: Any]?) -> String {
        if let review = form.review {
            if review.preview.existing == nil { return "Not connected" }
            if !review.isCurrent(current) { return "Connected" }
            return review.preview.matches ? "Connected · Up to date" : "Connected · Changes available"
        }
        switch form.installation {
        case .checking: return "Checking…"
        case .unavailable: return "Can’t read configuration"
        case .known(nil): return "Not connected"
        case .known(let existing?):
            guard let current else { return "Connected" }
            return (existing as NSDictionary).isEqual(to: current) ? "Connected · Up to date" : "Connected · Changes available"
        }
    }

    private func reviewDetails(_ review: Review, current: [String: Any]?) -> some View {
        let preview = review.preview
        let stale = !review.isCurrent(current)
        return VStack(alignment: .leading, spacing: 6) {
            Text("Configuration file").fontWeight(.medium)
            Text(verbatim: preview.destination.path).font(.caption.monospaced()).textSelection(.enabled)
            if let existing = preview.existing {
                DisclosureGroup("Existing provider.roster (may contain secrets)", isExpanded: $form.showExisting) {
                    if form.showExisting { entry(existing) }
                }
                Text("Only provider.roster will be replaced; other providers and settings are kept.")
            } else {
                Text("There is no provider.roster entry yet. Other providers and settings will be kept.")
            }
            Text("Proposed provider.roster").fontWeight(.medium)
            entry(preview.proposed)
            if stale {
                Text("The router or available models changed. Review the current configuration again before applying.")
                    .foregroundStyle(.orange)
            }
            HStack {
                Button("Cancel") { inspect() }
                if stale {
                    Button("Review again…") { beginReview() }.disabled(current == nil)
                } else if preview.matches {
                    Text("No changes needed.")
                } else {
                    Button("Apply changes") { apply(review) }
                }
            }.controlSize(.small)
        }.padding(.vertical, 4)
    }

    private func entry(_ json: String) -> some View {
        ScrollView {
            Text(verbatim: json).font(.caption.monospaced()).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: 112)
    }

    private func inspect() {
        form.review = nil
        form.showExisting = false
        form.saved = false
        do {
            let destination = try OpenCodeSetup.destination()
            form.installation = .known(try OpenCodeSetup.existingProvider(at: destination))
            form.error = nil
        } catch {
            form.installation = .unavailable
            form.error = error.localizedDescription
        }
    }

    private func beginReview() {
        guard let provider = currentProvider else { return }
        form.showExisting = false
        form.saved = false
        do {
            let destination = try OpenCodeSetup.destination()
            let preview = try OpenCodeSetup.preview(at: destination, provider: provider)
            form.review = Review(preview: preview, provider: provider)
            form.error = nil
        } catch {
            form.review = nil
            form.installation = .unavailable
            form.error = error.localizedDescription
        }
    }

    private func apply(_ review: Review) {
        guard review.isCurrent(currentProvider) else { return }
        do {
            guard try OpenCodeSetup.destination() == review.preview.destination else {
                inspect()
                form.error = "The OpenCode configuration path changed. Review the new destination before applying."
                return
            }
            try review.preview.apply()
            form.installation = .known(review.provider)
            form.review = nil
            form.error = nil
            form.saved = true
        } catch {
            inspect()
            form.error = error.localizedDescription
        }
    }
}
