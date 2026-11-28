import SwiftUI

// Canonical surface styles. The design language for rows and status chips is
// defined once; change it here and every surface follows. Per ADR-0001.
extension View {
    /// Standard row/card background: quaternary at 0.5 over a 10-point rounded rect.
    func rowSurface() -> some View {
        self.background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// Standard status-chip background: quaternary at 0.6 over a capsule.
    func pillSurface() -> some View {
        self.background(.quaternary.opacity(0.6), in: Capsule())
    }
}