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

/// Single canonical byte-size formatter for file sizes in the UI and downloads.
enum SizeText {
    static func bytes(_ bytes: Int64) -> String {
        bytes < 0 ? "Unknown size" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Canonical tinted icon tile: symbol over the tint at 0.12 in a rounded rect.
/// The size-to-font rule keeps every tile readable at its scale.
struct IconTile: View {
    let symbol: String
    var color: Color = .secondary
    var size: CGFloat = 30
    var corner: CGFloat = 7

    var body: some View {
        let font: Font = size >= 48 ? .system(size: 22, weight: .medium)
            : size >= 36 ? .system(size: 18, weight: .medium)
            : .body
        Image(systemName: symbol).font(font.weight(.medium))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: corner, style: .continuous))
    }
}