import SwiftUI

// Canonical surface styles. The design language for rows and status chips is
// defined once; change it here and every surface follows. Per ADR-0001.
extension View {
    /// Standard row/card background: neutral glass fill over a 10-point continuous rect with hairline border.
    func rowSurface() -> some View {
        self.modifier(SurfaceBezel(cornerRadius: 10, elevated: false, tint: nil))
    }

    func settingsGroup() -> some View {
        padding(.horizontal, 12)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .rowSurface()
    }

    /// Extend through the group's content inset without moving labels or dividers.
    func settingsRowHover() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .contentShape(Rectangle())
            .hoverSurface(cornerRadius: 0)
            .padding(.horizontal, -12)
    }

    /// Unified inset grouped list container for stacked rows separated by hairline dividers.
    func groupedListSurface() -> some View {
        self.modifier(SurfaceBezel(cornerRadius: 11, elevated: false, tint: nil))
    }

    /// Standard status-chip background: quaternary fill over a capsule with subtle hairline border.
    func pillSurface() -> some View {
        self.background(.quaternary.opacity(0.55), in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.35), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
    }

    /// Tinted status-chip background for semantic badges (Ready, Sleeping, Best default, etc.).
    func tintedPill(_ color: Color) -> some View {
        self.background(color.opacity(0.13), in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(color.opacity(0.26), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
    }

    /// Distinct recessed well for code blocks, client snippets, diagnostic previews and file contents.
    func codeWellSurface() -> some View {
        self.background(Color(nsColor: .textBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
    }

    /// Elevated hero card surface with top-edge inner specular highlight and subtle semantic wash.
    func cardSurface(tint: Color? = nil) -> some View {
        self.modifier(SurfaceBezel(cornerRadius: 12, elevated: true, tint: tint))
    }

    func hoverSurface(cornerRadius: CGFloat = 6) -> some View {
        modifier(HoverHighlight(cornerRadius: cornerRadius))
    }

    /// Rows whose action changes on hover already track the pointer.
    func hoverSurface(cornerRadius: CGFloat, highlighted: Bool) -> some View {
        modifier(HoverBezel(cornerRadius: cornerRadius, highlighted: highlighted))
    }

    /// Model metadata uses the same footprint as its interactive counterpart.
    func modelPill(highlighted: Bool = false, interactive: Bool = false) -> some View {
        self.font(.caption2.weight(.medium)).monospacedDigit()
            .foregroundStyle(highlighted ? Color(nsColor: .windowBackgroundColor) : interactive ? .primary : .panelDetail)
            .padding(.horizontal, 7).frame(height: 20)
            .background(Color.primary.opacity(highlighted ? 1 : 0.07), in: Capsule())
            .contentShape(Capsule()).fixedSize()
    }

    /// Centered reading column for wide popovers. Compact widths still fill the
    /// panel edge to edge, so the default 560pt layout is unchanged.
    func panelColumn(_ maxWidth: CGFloat = 760) -> some View {
        self.frame(maxWidth: maxWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}

extension Color {
    static let panelBackground = Color(nsColor: .windowBackgroundColor)
    static let panelDetail = Color.primary.opacity(0.76)
}

struct PanelTransparency: DynamicProperty {
    static let defaultPercent = 8.0
    @AppStorage("panelTransparency") var percent = Self.defaultPercent
    @AppStorage("panelTransparencyEnabled") private var enabled = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var isOn: Bool {
        get { enabled && percent > 0 && overrideReason == nil }
        nonmutating set {
            // A saved 0% from the original slider is equivalent to Off.
            if newValue && percent == 0 { percent = Self.defaultPercent }
            enabled = newValue
        }
    }

    var overrideReason: String? {
        if reduceTransparency { return "Reduce Transparency" }
        if contrast == .increased { return "Increase Contrast" }
        return nil
    }
}

/// Only the backdrop needs to redraw while the slider moves.
struct PanelBackdrop: View {
    private var transparency = PanelTransparency()

    var body: some View {
        Color.panelBackground
            .opacity(transparency.isOn ? 1 - transparency.percent / 100 : 1)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

/// Crisp semantic status indicator dot.
struct StatusDot: View {
    let color: Color
    var size: CGFloat = 6.5

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct SurfaceBezel: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let cornerRadius: CGFloat
    let elevated: Bool
    let tint: Color?

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let dark = colorScheme == .dark
        let baseFill: Color = dark
            ? Color.white.opacity(elevated ? 0.065 : 0.048)
            : Color.white.opacity(elevated ? 0.78 : 0.62)
        content
            .background {
                ZStack {
                    shape.fill(baseFill)
                    if let tint {
                        shape.fill(tint.opacity(dark ? 0.075 : 0.055))
                    }
                }
            }
            .overlay {
                if elevated {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [
                                (tint ?? (dark ? Color.white : Color.black)).opacity(tint != nil ? 0.34 : (dark ? 0.20 : 0.12)),
                                (tint ?? (dark ? Color.white : Color.black)).opacity(tint != nil ? 0.14 : (dark ? 0.05 : 0.06))
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    ).allowsHitTesting(false)
                } else {
                    shape.strokeBorder(
                        dark ? Color.white.opacity(0.095) : Color.black.opacity(0.085),
                        lineWidth: 0.5
                    ).allowsHitTesting(false)
                }
            }
            .shadow(color: elevated && !dark ? Color.black.opacity(0.055) : .clear, radius: 5, y: 2)
    }
}

/// Multi-segment horizontal memory/utilization bar for Model Settings and Autopilot HUD.
struct SegmentedMemoryBar: View {
    let primary: Double
    var secondary: Double = 0
    var primaryTint: Color = .accentColor
    var secondaryTint: Color = .orange
    var height: CGFloat = 6

    var body: some View {
        let p = primary.isFinite ? min(max(primary, 0), 1) : 0
        let s = secondary.isFinite ? min(max(secondary, 0), max(0, 1 - p)) : 0
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.09))
                HStack(spacing: 1.5) {
                    if p > 0 {
                        Capsule().fill(primaryTint)
                            .frame(width: max(height, geo.size.width * p))
                    }
                    if s > 0 {
                        Capsule().fill(secondaryTint.opacity(0.75))
                            .frame(width: max(height, geo.size.width * s))
                    }
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// Compact tabular-numeral metric tile used across Autopilot HUD, Activity, and Model Benchmark.
struct MetricTile: View {
    let label: String
    let value: String
    var detail: String? = nil
    var tint: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(verbatim: value)
                .font(.callout.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(tint)
                .contentTransition(.numericText())
                .animation(.easeOut(duration: 0.2), value: value)
                .lineLimit(1)
            if let detail {
                Text(verbatim: detail)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Compact 3-segment mode selector for Autopilot (Local Only / Local-First / Shield).
struct AutopilotModePicker: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var thumbNamespace
    let selection: AutopilotMode
    let onSelect: (AutopilotMode) -> Void

    private func tint(for mode: AutopilotMode) -> Color {
        switch mode {
        case .localOnly: return .green
        case .localFirst: return .orange
        case .shield: return .accentColor
        }
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(AutopilotMode.allCases) { mode in
                let active = selection == mode
                let color = tint(for: mode)
                Button {
                    onSelect(mode)
                } label: {
                    HStack(spacing: 4) {
                        if active { StatusDot(color: color, size: 5.5) }
                        Text(mode.shortLabel)
                            .font(.caption2.weight(active ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(active ? Color.primary : Color.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 3.5)
                    .background {
                        if active {
                            if reduceMotion {
                                Capsule().fill(color.opacity(0.14))
                                    .overlay { Capsule().strokeBorder(color.opacity(0.32), lineWidth: 0.5) }
                            } else {
                                Capsule().fill(color.opacity(0.14))
                                    .overlay { Capsule().strokeBorder(color.opacity(0.32), lineWidth: 0.5) }
                                    .matchedGeometryEffect(id: "autopilotThumb", in: thumbNamespace)
                            }
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(mode.subtitle)
                .accessibilityLabel("\(mode.title): \(mode.subtitle)")
            }
        }
        .padding(2)
        .background(.quaternary.opacity(0.45), in: Capsule())
        .overlay {
            Capsule().strokeBorder(Color(nsColor: .separatorColor).opacity(0.35), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .animation(reduceMotion ? .none : .easeOut(duration: 0.16), value: selection)
    }
}

/// Slim, deterministic horizontal progress meter for memory budgets and KV slot usage.
struct MeterBar: View {
    let fraction: Double
    var tint: Color = .accentColor
    var height: CGFloat = 5

    var body: some View {
        let clamped = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10))
                if clamped > 0 {
                    Capsule().fill(tint)
                        .frame(width: max(height, geo.size.width * clamped))
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

private struct HoverBezel: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let cornerRadius: CGFloat
    let highlighted: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let increased = contrast == .increased
        // An opaque, neutral reading surface stays independent of the system accent
        // and the desktop behind the popover. Never tint or dim the label itself.
        let fill = Color(white: scheme == .dark ? 0.23 : 0.91)
        content
            .background {
                if highlighted { shape.fill(fill).allowsHitTesting(false) }
            }
            .overlay {
                // Edge-to-edge settings rows already have dividers and a group border.
                if highlighted && (cornerRadius > 0 || increased) {
                    shape.strokeBorder(Color.primary.opacity(increased ? 0.75 : 0.24), lineWidth: increased ? 1.5 : 1)
                        .allowsHitTesting(false)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: highlighted)
    }
}

private struct HoverHighlight: ViewModifier {
    private final class HoverBox: ObservableObject { @Published var over = false }
    @StateObject private var box = HoverBox()
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content.hoverSurface(cornerRadius: cornerRadius, highlighted: box.over)
            .onHover { box.over = $0 }
            .onDisappear { box.over = false }
    }
}

/// Groups a macOS-style section header tightly above its card content.
struct PanelSection<Trailing: View, Content: View>: View {
    let title: String
    let symbol: String?
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    init(_ title: String, symbol: String? = nil,
         @ViewBuilder trailing: @escaping () -> Trailing, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.symbol = symbol
        self.trailing = trailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .tracking(-0.01)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                trailing()
            }.padding(.horizontal, 4)
            content()
        }
    }
}

extension PanelSection where Trailing == EmptyView {
    init(_ title: String, symbol: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.init(title, symbol: symbol, trailing: { EmptyView() }, content: content)
    }
}

/// Shared empty state: one glyph, one sentence of context, and the recovery action.
/// Used by the library, search results, chat history and activity.
struct PanelEmptyState<Actions: View>: View {
    let symbol: String
    let title: String
    var detail: String? = nil
    var tint: Color = .secondary
    @ViewBuilder let actions: () -> Actions

    init(symbol: String, title: String, detail: String? = nil, tint: Color = .secondary,
         @ViewBuilder actions: @escaping () -> Actions) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.tint = tint
        self.actions = actions
    }

    var body: some View {
        VStack(spacing: 9) {
            IconTile(symbol: symbol, color: tint, size: 38, corner: 9)
                .accessibilityHidden(true)
            Text(title).font(.callout.weight(.semibold)).multilineTextAlignment(.center)
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 330)
            }
            actions()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22).padding(.horizontal, 16)
    }
}

extension PanelEmptyState where Actions == EmptyView {
    init(symbol: String, title: String, detail: String? = nil, tint: Color = .secondary) {
        self.init(symbol: symbol, title: title, detail: detail, tint: tint) { EmptyView() }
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
            .overlay {
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .strokeBorder(color.opacity(0.18), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
    }
}

/// Leading-aligned items that wrap onto further lines rather than widening
/// their column past the panel. Each line centers its items vertically; an
/// item wider than a whole line takes that line and truncates or wraps in it.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        frames.reserveCapacity(subviews.count)
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0, lineStart = 0
        func closeLine() {
            for i in lineStart..<frames.count { frames[i].origin.y = y + (lineHeight - frames[i].height) / 2 }
            lineStart = frames.count
        }
        for view in subviews {
            var size = view.sizeThatFits(.unspecified)
            if size.width > width { size = view.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if x > 0 && x + size.width > width {
                closeLine()
                x = 0; y += lineHeight + lineSpacing; lineHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            lineHeight = max(lineHeight, size.height)
            widest = max(widest, x + size.width)
            x += size.width + spacing
        }
        closeLine()
        return (CGSize(width: widest, height: y + lineHeight), frames)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, arrange(subviews, width: bounds.width).frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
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

struct SettingsSwitchRow: View {
    let title: String, icon: String
    @Binding var isOn: Bool
    let detail: String?

    init(_ title: String, icon: String, isOn: Binding<Bool>, detail: String? = nil) {
        self.title = title
        self.icon = icon
        self._isOn = isOn
        self.detail = detail
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.callout)
                    if let detail {
                        Text(verbatim: detail).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .toggleStyle(SettingsToggleStyle()).padding(.vertical, 8).settingsRowHover()
    }
}

struct ModelIndicator: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        Image(systemName: symbol)
            .font(.callout).foregroundStyle(.secondary)
            .frame(width: 20, height: 20).contentShape(Rectangle())
            .accessibilityLabel(title).accessibilityValue(detail)
            .help("\(title): \(detail)")
    }
}

struct PanelInput<Field: View>: View {
    let symbol: String
    let clearLabel: String
    let clear: (() -> Void)?
    @ViewBuilder var field: () -> Field

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.callout).foregroundStyle(.secondary).accessibilityHidden(true)
            field().textFieldStyle(.plain)
            if let clear {
                Button(action: clear) {
                    Image(systemName: "xmark.circle.fill")
                        .imageScale(.small)
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain).hoverSurface(cornerRadius: 99).accessibilityLabel(clearLabel).help(clearLabel)
            }
        }.frame(minHeight: 18).padding(.horizontal, 9).padding(.vertical, 6).rowSurface()
    }
}

struct PanelSearchField<Field: View>: View {
    @Binding var text: String
    @ViewBuilder var field: () -> Field
    var body: some View {
        PanelInput(symbol: "magnifyingglass", clearLabel: "Clear search",
                   clear: text.isEmpty ? nil : { text = "" }, field: field)
            .onExitCommand { if !text.isEmpty { text = "" } }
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
