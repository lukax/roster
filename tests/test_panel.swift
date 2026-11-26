import AppKit
import SwiftUI

// Compiled into a temporary copy of the app with -D PANEL_TEST. Does not mutate server jobs.
@MainActor func checkPanel(_ panel: NSPopover, _ label: String?) {
    guard let host = panel.contentViewController as? NSHostingController<ModelPanel>, let label,
          let output = ProcessInfo.processInfo.environment["PANEL_TEST_OUTPUT"],
          let expectedID = ProcessInfo.processInfo.environment["PANEL_TEST_MODEL"],
          let expectedPort = Int(ProcessInfo.processInfo.environment["PANEL_TEST_PORT"] ?? "") else { return }
    let content = host.rootView, dashboard = content.dashboard
    guard !content.showSetup, panel.isShown, let window = host.view.window, window.isVisible,
          let ready = dashboard.models.first(where: { $0.id == expectedID && $0.running && $0.port == expectedPort }), label == "Serving " + ready.name else { return }
    let v = host.view
    v.layoutSubtreeIfNeeded()
    guard v.bounds.width == 404, let bitmap = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
    v.cacheDisplay(in: v.bounds, to: bitmap)
    do { try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output)) }
    catch { print(error); exit(1) }
    print("Visible native panel: \(label); \(dashboard.models.map { "\($0.id): \($0.state) on \($0.port)" }.joined(separator: "; ")).")
    exit(0)
}
