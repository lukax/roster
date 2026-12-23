import AppKit
import Foundation
import SwiftUI

struct SlotTelemetry: Equatable, Sendable, Decodable, Identifiable {
    var id: Int { slotID }
    enum CodingKeys: String, CodingKey {
        case slotID = "id", isProcessing = "is_processing", nCtx = "n_ctx", nPast = "n_prompt_tokens"
    }
    let slotID: Int
    let isProcessing: Bool
    let nCtx: Int
    let nPast: Int

    var fillFraction: Double {
        guard nCtx > 0 else { return 0 }
        return min(1.0, max(0.0, Double(nPast) / Double(nCtx)))
    }

    static func probe(port: Int, session: URLSession) async -> [SlotTelemetry]? {
        // /slots schedules work and resets the worker's idle timer. The
        // patched metrics handler is passive, including while the model sleeps.
        guard (1...65535).contains(port), let url = URL(string: "http://127.0.0.1:\(port)/metrics?roster_slots=1"),
              let data = try? await LoopbackHTTP.data(from: url, session: session, limit: 16_384) else { return nil }
        return try? JSONDecoder().decode([SlotTelemetry].self, from: data)
    }
}

private struct VisibleSlotPoller: NSViewRepresentable {
    let port: Int
    let update: ([SlotTelemetry]?) -> Void

    final class Probe: NSView {
        var port: Int = 0
        var update: (([SlotTelemetry]?) -> Void)?
        private var polling: Task<Void, Never>?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged(_:)),
                                                       name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
            visibilityChanged(nil)
        }

        @objc private func visibilityChanged(_ notification: Notification?) {
            guard window?.occlusionState.contains(.visible) == true else { stop(); return }
            guard polling == nil else { return }
            polling = Task { @MainActor [weak self] in
                let session = LoopbackHTTP.session(timeout: 1.5)
                defer { session.invalidateAndCancel() }
                while !Task.isCancelled {
                    guard let port = self?.port else { return }
                    let slots = await SlotTelemetry.probe(port: port, session: session)
                    guard !Task.isCancelled, let self, self.port == port else { continue }
                    self.update?(slots)
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                }
            }
        }

        func stop() { polling?.cancel(); polling = nil }
    }

    func makeNSView(context: Context) -> Probe { Probe(frame: .zero) }
    func updateNSView(_ view: Probe, context: Context) {
        view.port = port
        view.update = update
    }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.update = nil; view.stop() }
}

@MainActor
struct ModelTelemetryRow: View {
    private final class Snapshot: ObservableObject {
        @Published var slots: [SlotTelemetry]?
    }
    @StateObject private var snapshot = Snapshot()
    let name: String?
    let port: Int

    private static func formatPast(_ tokens: Int) -> String {
        tokens >= 1024 ? String(format: "%.1fK", Double(tokens) / 1024) : "\(tokens)"
    }

    var body: some View {
        // Keep the passive poller mounted even when the worker has no metrics.
        VStack(alignment: .leading, spacing: 0) {
            if let name {
                Text(verbatim: name).font(.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
                if let slots = snapshot.slots { readings(slots).padding(.top, 5) }
            } else if let slots = snapshot.slots {
                Divider().padding(.leading, 28)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "waveform.path.ecg").frame(width: 20).foregroundStyle(.secondary)
                    readings(slots)
                }.padding(.vertical, 9)
            }
        }
        .background {
            VisibleSlotPoller(port: port) { slots in
                if snapshot.slots != slots { snapshot.slots = slots }
            }
        }
    }

    private func readings(_ slots: [SlotTelemetry]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if slots.isEmpty {
                Text("Idle · sleeping").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(slots) { slot in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        StatusDot(color: slot.isProcessing ? .green : .secondary, size: 6)
                        Text("Slot \(slot.slotID) · \(slot.isProcessing ? "Active" : "Idle")")
                            .foregroundStyle(slot.isProcessing ? .primary : .secondary)
                        Spacer()
                        Text("KV \(Self.formatPast(slot.nPast)) / \(ContextPreference.formatTokens(slot.nCtx))")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }.font(.caption)
                    MeterBar(fraction: slot.fillFraction, tint: slot.fillFraction > 0.85 ? .orange : .accentColor, height: 4)
                }
            }
        }
    }
}

@MainActor
struct CompactContextMeter: View {
    private final class Snapshot: ObservableObject {
        @Published var slots: [SlotTelemetry]?
    }
    @StateObject private var snapshot = Snapshot()
    let port: Int

    private static func formatPast(_ tokens: Int) -> String {
        tokens >= 1024 ? String(format: "%.1fK", Double(tokens) / 1024) : "\(tokens)"
    }

    private var activeSlot: SlotTelemetry? {
        guard let slots = snapshot.slots?.filter({ $0.nCtx > 0 }), !slots.isEmpty else { return nil }
        return slots.first(where: \.isProcessing) ?? slots.max(by: { $0.nPast < $1.nPast }) ?? slots.first
    }

    var body: some View {
        Group {
            if let slot = activeSlot {
                let fraction = slot.fillFraction
                let warning = fraction > 0.80
                let barColor: Color = fraction > 0.95 ? .red : warning ? .orange : .accentColor
                let pct = Int((fraction * 100).rounded())
                HStack(spacing: 5) {
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.12))
                        Capsule().fill(barColor).frame(width: max(2, 24 * fraction))
                    }.frame(width: 24, height: 4).accessibilityHidden(true)
                    Text("\(Self.formatPast(slot.nPast)) / \(ContextPreference.formatTokens(slot.nCtx))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(warning ? Color.orange : Color.secondary)
                }
                .padding(.horizontal, 7).padding(.vertical, 2.5)
                .background {
                    if warning { Capsule().fill(Color.orange.opacity(0.13)) }
                    else { Capsule().fill(.quaternary.opacity(0.55)) }
                }
                .overlay {
                    Capsule()
                        .strokeBorder(warning ? Color.orange.opacity(0.30) : Color(nsColor: .separatorColor).opacity(0.35), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
                .help("Context window: \(slot.nPast) / \(slot.nCtx) tokens (\(pct)% full)\(warning ? " · approaching context limit" : "")")
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Context window \(pct) percent full, \(slot.nPast) of \(slot.nCtx) tokens")
            }
        }
        .background { VisibleSlotPoller(port: port) { snapshot.slots = $0 } }
    }
}
