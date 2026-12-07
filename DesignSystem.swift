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
    static func gib(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1))) + " GiB"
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

/// Settings labels remain clickable; the switch is the single keyboard and VoiceOver control.
struct SettingsToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { configuration.isOn.toggle() }
                .accessibilityHidden(true)
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

struct PanelSearchField<Field: View>: View {
    @Binding var text: String
    @ViewBuilder var field: () -> Field
    var body: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            field().textFieldStyle(.plain)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }.padding(8).rowSurface()
    }
}

extension PanelSearchField where Field == TextField<Text> {
    init(text: Binding<String>) {
        self.init(text: text) { TextField("Search…", text: text) }
    }
}

// Filtering never changes the underlying model collection or the target of a row action.
struct FilteredModelRows<Item, ID: Hashable, Row: View>: View {
    private final class Filter: ObservableObject { @Published var text = "" }
    @StateObject private var filter = Filter()
    let items: [Item], id: KeyPath<Item, ID>
    let matches: (Item, String) -> Bool
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        let term = filter.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = term.isEmpty ? items : items.filter { matches($0, term) }
        VStack(alignment: .leading, spacing: 8) {
            if items.count > 1 || !filter.text.isEmpty {
                PanelSearchField(text: $filter.text)
            }
            if visible.isEmpty && !term.isEmpty {
                Text("No matching models").font(.callout).foregroundStyle(.secondary)
            }
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(visible, id: id, content: row)
            }
        }
    }
}
