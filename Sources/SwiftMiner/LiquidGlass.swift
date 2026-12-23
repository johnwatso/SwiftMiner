import AppKit
import SwiftUI

// MARK: - Semantic Appearance

enum AppearanceSurfaceRole {
    case window
    case sidebar
    case secondary
    case elevated
    case selected
}

/// App-wide semantic appearance values. Views ask for a surface role and never
/// need to know which concrete theme supplied its color.
struct SwiftMinerAppearance {
    /// Resolved by the system, never by the app: SwiftMiner has no light/dark
    /// switch of its own, so both variants of a style come from macOS.
    let colorScheme: ColorScheme
    let style: AppearanceStyle

    var usesTintedSurfaces: Bool { style == .atomicPurple }
    private var isLight: Bool { colorScheme == .light }

    /// Keep small percentages legible against both ends of the card gradient.
    var accent: Color {
        guard usesTintedSurfaces else { return .accentColor }
        return isLight
            ? Color(red: 0.36, green: 0.12, blue: 0.75)
            : Color(red: 0.86, green: 0.75, blue: 1)
    }

    /// A saturated fill for white labels, including in dark mode where the
    /// normal accent is a pale text colour.
    var prominentColors: [Color] {
        [Color(red: 0.36, green: 0.16, blue: 0.77), Color(red: 0.55, green: 0.21, blue: 0.78)]
    }

    var prominentFill: AnyShapeStyle {
        guard usesTintedSurfaces else { return AnyShapeStyle(accent) }
        return AnyShapeStyle(LinearGradient(colors: prominentColors, startPoint: .leading, endPoint: .trailing))
    }

    var progressFill: AnyShapeStyle {
        guard usesTintedSurfaces else { return AnyShapeStyle(accent) }
        let highlight = isLight
            ? Color(red: 0.66, green: 0.22, blue: 0.83)
            : Color(red: 0.65, green: 0.49, blue: 1)
        return AnyShapeStyle(LinearGradient(colors: [highlight, accent], startPoint: .leading, endPoint: .trailing))
    }

    /// Semantic activity colors follow the theme accent under a tinted style —
    /// a green progress bar fights the purple it sits on. Warning and failure
    /// colors are left alone: those carry meaning the theme must not repaint.
    func activityAccent(_ color: Color) -> Color {
        guard usesTintedSurfaces, color == .green else { return color }
        return accent
    }

    /// Stable colour stops for the window, its inset sidebar and the surfaces
    /// above them. Reduce Transparency uses the same palette at full opacity.
    func surfaceColors(_ role: AppearanceSurfaceRole, opaque: Bool) -> [Color] {
        let colors: [Color]
        let opacity: Double
        switch role {
        case .window:
            colors = isLight
                ? [
                    Color(red: 0.86, green: 0.80, blue: 1),
                    Color(red: 0.97, green: 0.95, blue: 1),
                    Color(red: 0.94, green: 0.83, blue: 1)
                ]
                : [
                    Color(red: 0.27, green: 0.14, blue: 0.50),
                    Color(red: 0.10, green: 0.06, blue: 0.20),
                    Color(red: 0.26, green: 0.10, blue: 0.36)
                ]
            opacity = isLight ? 0.78 : 0.84
        case .sidebar:
            colors = isLight
                ? [
                    Color(red: 0.78, green: 0.67, blue: 1),
                    Color(red: 0.89, green: 0.80, blue: 1),
                    Color(red: 0.73, green: 0.67, blue: 0.99)
                ]
                : [
                    Color(red: 0.34, green: 0.18, blue: 0.62),
                    Color(red: 0.20, green: 0.11, blue: 0.38),
                    Color(red: 0.18, green: 0.13, blue: 0.46)
                ]
            opacity = 0.72
        case .secondary:
            colors = isLight
                ? [.white, Color(red: 0.97, green: 0.94, blue: 1)]
                : [Color(red: 0.28, green: 0.20, blue: 0.46), Color(red: 0.19, green: 0.14, blue: 0.32)]
            opacity = 0.76
        case .elevated, .selected:
            colors = isLight
                ? [Color(red: 0.95, green: 0.91, blue: 1), Color(red: 0.88, green: 0.81, blue: 1)]
                : [Color(red: 0.32, green: 0.21, blue: 0.55), Color(red: 0.22, green: 0.14, blue: 0.38)]
            opacity = 0.68
        }
        return opaque ? colors : colors.map { $0.opacity(opacity) }
    }

    func surface(_ role: AppearanceSurfaceRole, opaque: Bool) -> LinearGradient {
        LinearGradient(
            colors: surfaceColors(role, opaque: opaque),
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
    }

    func standardBackground(for role: AppearanceSurfaceRole) -> Color {
        switch role {
        case .window: Color(nsColor: .windowBackgroundColor)
        case .sidebar: Color(nsColor: .underPageBackgroundColor)
        case .secondary, .elevated, .selected: Color(nsColor: .controlBackgroundColor)
        }
    }

    func separator(for contrast: ColorSchemeContrast) -> Color {
        guard usesTintedSurfaces else { return Color(nsColor: .separatorColor) }
        // A white hairline disappears on a near-white light surface, so light
        // draws its edges darker than the fill and dark draws them lighter.
        return isLight
            ? Color(red: 0.36, green: 0.24, blue: 0.60).opacity(contrast == .increased ? 0.38 : 0.16)
            : Color.white.opacity(contrast == .increased ? 0.30 : 0.12)
    }
}

private struct SwiftMinerAppearanceKey: EnvironmentKey {
    static let defaultValue = SwiftMinerAppearance(colorScheme: .dark, style: .standard)
}

extension EnvironmentValues {
    var swiftMinerAppearance: SwiftMinerAppearance {
        get { self[SwiftMinerAppearanceKey.self] }
        set { self[SwiftMinerAppearanceKey.self] = newValue }
    }
}

/// Publishes the chosen style, resolved against whichever appearance macOS is
/// currently in. Deliberately no `preferredColorScheme`: forcing one would
/// override the system setting the whole theme is now keyed to.
private struct SwiftMinerAppearanceModifier: ViewModifier {
    let style: AppearanceStyle
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let appearance = SwiftMinerAppearance(colorScheme: colorScheme, style: style)
        content
            .environment(\.swiftMinerAppearance, appearance)
            .tint(appearance.accent)
    }
}

extension View {
    func swiftMinerAppearance(style: AppearanceStyle) -> some View {
        modifier(SwiftMinerAppearanceModifier(style: style))
    }
}

struct LiquidGlassBackdrop: View {
    @Environment(\.swiftMinerAppearance) private var appearance
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var isTranslucent: Bool {
        appearance.usesTintedSurfaces && !reduceTransparency
    }

    var body: some View {
        ZStack {
            if isTranslucent {
                VisualEffectMaterialView(material: .fullScreenUI, blendingMode: .behindWindow)
            }
            if appearance.usesTintedSurfaces {
                appearance.surface(.window, opaque: reduceTransparency)
            } else {
                appearance.standardBackground(for: .window)
            }
        }
        .background(WindowTranslucencyConfigurator(isTranslucent: isTranslucent))
        .ignoresSafeArea()
    }
}

/// Lets the desktop reach the window's backing store.
///
/// A behind-window `NSVisualEffectView` blurs whatever the window is sitting on,
/// but an opaque window paints its own background over that first, so the blur
/// never shows. The flags are reverted the moment the style stops asking for
/// translucency, so switching back to Standard restores an ordinary window
/// rather than leaving a see-through one behind.
private struct WindowTranslucencyConfigurator: NSViewRepresentable {
    let isTranslucent: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        // The view has no window during `makeNSView`; apply once it is installed.
        DispatchQueue.main.async { apply(to: view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        apply(to: nsView.window)
    }

    private func apply(to window: NSWindow?) {
        guard let window else { return }
        window.isOpaque = !isTranslucent
        window.backgroundColor = isTranslucent ? .clear : .windowBackgroundColor
    }
}

struct SidebarMaterialBackground: View {
    @Environment(\.swiftMinerAppearance) private var appearance
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        Group {
            if appearance.usesTintedSurfaces {
                ZStack {
                    if !reduceTransparency {
                        VisualEffectMaterialView(material: .sidebar, blendingMode: .behindWindow)
                    }
                    appearance.surface(.sidebar, opaque: reduceTransparency)
                }
            } else if reduceTransparency {
                appearance.standardBackground(for: .sidebar)
            } else {
                VisualEffectMaterialView(material: .sidebar)
            }
        }
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(appearance.separator(for: colorSchemeContrast))
                    .frame(width: 1)
            }
            .clipShape(Rectangle())
            .ignoresSafeArea()
    }
}

struct VisualEffectMaterialView: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    var blendingMode: NSVisualEffectView.BlendingMode = .withinWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.state = .active
        view.material = material
        view.blendingMode = blendingMode
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = .active
    }
}

/// A rounded semantic surface shared by selection, card and floating layers.
/// Accessibility fallbacks live here so every themed surface behaves alike.
struct AppearanceRoundedSurface: View {
    let role: AppearanceSurfaceRole
    let cornerRadius: CGFloat
    var material: Material = .thinMaterial
    var usesNativeGlass = false

    @Environment(\.swiftMinerAppearance) private var appearance
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        // Scrolling cards share the window blur. Only raised controls and the
        // dock need to sample content passing behind them.
        let tinted = appearance.usesTintedSurfaces
        let needsGlass = usesNativeGlass || (tinted && role != .secondary)
        ZStack {
            if !reduceTransparency {
                if #available(macOS 26, *), needsGlass {
                    shape.fill(.clear).glassEffect(.regular.tint(.clear), in: shape)
                } else if !tinted || needsGlass {
                    shape.fill(material)
                }
            } else if !tinted {
                shape.fill(appearance.standardBackground(for: role))
            }
            if tinted {
                shape.fill(appearance.surface(role, opaque: reduceTransparency))
            }
        }
        .overlay {
            shape.strokeBorder(
                appearance.separator(for: colorSchemeContrast),
                lineWidth: colorSchemeContrast == .increased ? 1.25 : 1
            )
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Glass Card (SwiftBot-aligned)

private struct GlassCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.swiftMinerAppearance) private var appearance
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let cornerRadius: CGFloat
    let tint: Color
    let stroke: Color

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                AppearanceRoundedSurface(role: .secondary, cornerRadius: cornerRadius)
            }
            .overlay {
                if !appearance.usesTintedSurfaces {
                    shape
                        .fill(tint.opacity(colorScheme == .dark ? 1.0 : 0.50))
                        .strokeBorder(
                            stroke.opacity(colorScheme == .dark ? 1.0 : 0.90),
                            lineWidth: colorSchemeContrast == .increased ? 1.25 : 1
                        )
                        .allowsHitTesting(false)
                }
            }
    }
}

private struct GlassSurfaceModifier: ViewModifier {
    let role: AppearanceSurfaceRole
    let material: Material
    let cornerRadius: CGFloat
    let shadowOpacity: Double
    let shadowRadius: CGFloat
    let shadowY: CGFloat

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    func body(content: Content) -> some View {
        content
            .background {
                AppearanceRoundedSurface(
                    role: role,
                    cornerRadius: cornerRadius,
                    material: material,
                    usesNativeGlass: true
                )
                // Shadow on the background shape, not on the clipped view —
                // avoids the rectangular NSVisualEffectView shadow artefact.
                .shadow(color: .black.opacity(shadowOpacity), radius: shadowRadius, y: shadowY)
            }
            .overlay {
                if #unavailable(macOS 26) {
                    shape
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.26),
                                    Color.white.opacity(0.08),
                                    Color.clear
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .opacity(0.45)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(shape)
    }
}

enum GlassRadius {
    static let subtle: CGFloat = 4      // Sidebar selection, window-adjacent
    static let small: CGFloat = 6       // Controls, inline panels
    static let medium: CGFloat = 8      // Cards, content sections
    static let large: CGFloat = 10      // Featured content
    static let artwork: CGFloat = 10    // Artwork, images
    static let pill: CGFloat = 999      // Status badges, fully rounded
}

extension View {
    func glassContentSurface(cornerRadius: CGFloat = GlassRadius.medium) -> some View {
        modifier(
            GlassSurfaceModifier(
                role: .secondary,
                material: .regularMaterial,
                cornerRadius: cornerRadius,
                shadowOpacity: 0.08,
                shadowRadius: 6,
                shadowY: 2
            )
        )
    }

    func glassPanel(cornerRadius: CGFloat = GlassRadius.small) -> some View {
        modifier(
            GlassSurfaceModifier(
                role: .elevated,
                material: .thinMaterial,
                cornerRadius: cornerRadius,
                shadowOpacity: 0.06,
                shadowRadius: 4,
                shadowY: 1
            )
        )
    }

    func glassControlSurface(cornerRadius: CGFloat = GlassRadius.subtle) -> some View {
        modifier(
            GlassSurfaceModifier(
                role: .selected,
                material: .ultraThinMaterial,
                cornerRadius: cornerRadius,
                shadowOpacity: 0,
                shadowRadius: 0,
                shadowY: 0
            )
        )
    }

    /// SwiftBot-aligned card surface: thinMaterial + white tint overlay + white stroke border.
    func glassCard(
        cornerRadius: CGFloat = 18,
        tint: Color = .white.opacity(0.10),
        stroke: Color = .white.opacity(0.18)
    ) -> some View {
        modifier(GlassCardModifier(cornerRadius: cornerRadius, tint: tint, stroke: stroke))
    }

    func metricPanelSurface(cornerRadius: CGFloat = GlassRadius.medium) -> some View {
        self
            .background(
                .thinMaterial.opacity(0.58),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.white.opacity(0.10), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.04), radius: 3, y: 1)
    }
}

// MARK: - Tahoe Content Surfaces

/// Metrics tuned to the macOS Tahoe look: larger corner radii and more air than
/// the tighter pre-Tahoe `GlassRadius` scale.
///
/// Nested radii follow the concentric rule — an inset child's radius is its
/// parent's radius minus the inset — so corners stay parallel instead of
/// pinching at the edges.
enum TahoeMetrics {
    static let card: CGFloat = 16       // Top-level grouped section
    static let nested: CGFloat = 10     // Content inset inside a card
    static let row: CGFloat = 8         // List rows and selection
    static let sectionSpacing: CGFloat = 20
    static let headerGap: CGFloat = 7
}

private struct TahoeCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color?
    @Environment(\.swiftMinerAppearance) private var appearance
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var borderOpacity: Double {
        // Tahoe's grouped boxes sit on a lighter fill and carry a fainter edge
        // than the heavier hairline earlier releases needed for separation.
        if #available(macOS 26, *) { return 0.20 }
        return 0.32
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                if appearance.usesTintedSurfaces {
                    AppearanceRoundedSurface(
                        role: .secondary,
                        cornerRadius: cornerRadius,
                        material: .thinMaterial
                    )
                } else {
                    shape.fill(.background.secondary)
                }
                if let tint {
                    shape.fill(tint)
                }
            }
            .overlay {
                if !appearance.usesTintedSurfaces {
                    shape
                        .strokeBorder(
                            Color(nsColor: .separatorColor).opacity(borderOpacity),
                            lineWidth: colorSchemeContrast == .increased ? 1.25 : 1
                        )
                        .allowsHitTesting(false)
                }
            }
    }
}

/// Raised surface for headers and action bars sitting above content.
///
/// Standard uses thin material. Twitch Purple adds glass behind the tint.
private struct TahoeRaisedSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.swiftMinerAppearance) private var appearance
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                AppearanceRoundedSurface(
                    role: .elevated,
                    cornerRadius: cornerRadius,
                    material: .thinMaterial
                )
            }
            .overlay {
                if !appearance.usesTintedSurfaces {
                    shape
                        .strokeBorder(
                            Color(nsColor: .separatorColor).opacity(0.22),
                            lineWidth: colorSchemeContrast == .increased ? 1.25 : 1
                        )
                        .allowsHitTesting(false)
                }
            }
    }
}

extension View {
    /// Grouped content surface. Content sits on an opaque grouped fill rather
    /// than glass — under Tahoe, Liquid Glass belongs to the control layer, and
    /// stacking it behind scrolling content muddies both.
    func tahoeCard(cornerRadius: CGFloat = TahoeMetrics.card, tint: Color? = nil) -> some View {
        modifier(TahoeCardModifier(cornerRadius: cornerRadius, tint: tint))
    }

    /// Raised surface for headers and action bars that sit above content.
    func tahoeRaisedSurface(cornerRadius: CGFloat = TahoeMetrics.card) -> some View {
        modifier(TahoeRaisedSurfaceModifier(cornerRadius: cornerRadius))
    }

    /// Tahoe's glass button treatment where available, bordered elsewhere.
    ///
    /// The tint is cleared deliberately. SwiftUI fills a `.glass` button with
    /// whatever tint is in the environment, and SwiftMiner sets one app-wide for
    /// the theme — which turned every ordinary action into a solid accent capsule
    /// indistinguishable from `.glassProminent`. A Pending row carries three of
    /// them side by side, so the row read as three default buttons competing.
    /// Tahoe's own buttons are clear glass with a plain label; a filled one means
    /// "this is the default action", which none of these are.
    @ViewBuilder
    func tahoeButtonStyle() -> some View {
        if #available(macOS 26, *) {
            buttonStyle(.glass).tint(nil)
        } else {
            buttonStyle(.bordered).tint(nil)
        }
    }

    /// Soft top scroll edge for the detail plane. Tahoe's default hard edge
    /// frosts a band under the toolbar and closes it with a divider once content
    /// scrolls beneath — a ruled strip across a window whose chrome otherwise
    /// runs straight into the content. The soft edge fades the blur out instead.
    @ViewBuilder
    func tahoeSoftTopScrollEdge() -> some View {
        if #available(macOS 26, *) {
            scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }
}

/// A titled content group: sentence-case header above a rounded grouped box,
/// matching Tahoe's System Settings idiom. Replaces the older pattern of an
/// all-caps micro-label living inside the box above a divider.
struct TahoeSection<Accessory: View, Content: View>: View {
    private let title: String
    private let count: Int?
    private let cornerRadius: CGFloat
    private let tint: Color?
    private let accessory: Accessory
    private let content: Content

    init(
        _ title: String,
        count: Int? = nil,
        cornerRadius: CGFloat = TahoeMetrics.card,
        tint: Color? = nil,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.count = count
        self.cornerRadius = cornerRadius
        self.tint = tint
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TahoeMetrics.headerGap) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(.semibold))

                if let count {
                    Text(count.formatted())
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                accessory
            }
            .padding(.horizontal, 2)

            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .tahoeCard(cornerRadius: cornerRadius, tint: tint)
        }
    }
}

extension TahoeSection where Accessory == EmptyView {
    init(
        _ title: String,
        count: Int? = nil,
        cornerRadius: CGFloat = TahoeMetrics.card,
        tint: Color? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            title,
            count: count,
            cornerRadius: cornerRadius,
            tint: tint,
            accessory: { EmptyView() },
            content: content
        )
    }
}

/// Hairline between rows inside a `tahoeCard`, inset so it never collides with
/// the card's rounded corners.
struct TahoeRowDivider: View {
    var leadingInset: CGFloat = 12

    var body: some View {
        Divider()
            .padding(.leading, leadingInset)
            .padding(.trailing, 12)
    }
}

struct MaterialEmptyStatePanel<Actions: View>: View {
    let title: String
    let systemImage: String
    let description: String
    let actions: Actions

    init(
        _ title: String,
        systemImage: String,
        description: String,
        @ViewBuilder actions: () -> Actions
    ) {
        self.title = title
        self.systemImage = systemImage
        self.description = description
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: systemImage)
                .font(.system(size: 42, weight: .medium))
                .foregroundStyle(.secondary)

            VStack(spacing: 6) {
                Text(title)
                    .font(.headline)

                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            actions
        }
        .frame(maxWidth: 420)
        .padding(.horizontal, 32)
        .padding(.vertical, 28)
        .glassCard()
    }
}

extension MaterialEmptyStatePanel where Actions == EmptyView {
    init(_ title: String, systemImage: String, description: String) {
        self.init(title, systemImage: systemImage, description: description) {
            EmptyView()
        }
    }
}

struct GlassSelectionItem<ID: Hashable>: Identifiable {
    let id: ID
    let title: String
    let systemImage: String
}

private struct GlassSelectionFramePreferenceKey: PreferenceKey {
    nonisolated(unsafe) static let defaultValue: [AnyHashable: CGRect] = [:]

    static func reduce(value: inout [AnyHashable: CGRect], nextValue: () -> [AnyHashable: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct GlassSelectionControl<ID: Hashable, ItemContent: View>: View {
    let items: [GlassSelectionItem<ID>]
    @Binding var selection: ID
    var axis: Axis
    var itemSpacing: CGFloat
    var padding: CGFloat
    var contentInsets: EdgeInsets
    var selectedCornerRadius: CGFloat
    var fillsAvailableSpace: Bool
    var showsContainer: Bool
    var contentAlignment: Alignment
    @ViewBuilder var itemContent: (GlassSelectionItem<ID>, Bool) -> ItemContent

    @Namespace private var selectionNamespace
    @State private var itemFrames: [AnyHashable: CGRect] = [:]
    @ScaledMetric private var accessibilityScale: CGFloat = 1

    private let coordinateSpaceName = "GlassSelectionControlSpace"

    init(
        items: [GlassSelectionItem<ID>],
        selection: Binding<ID>,
        axis: Axis = .horizontal,
        itemSpacing: CGFloat = 10,
        padding: CGFloat = 6,
        contentInsets: EdgeInsets = EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14),
        selectedCornerRadius: CGFloat = GlassRadius.subtle,
        fillsAvailableSpace: Bool = true,
        showsContainer: Bool = true,
        contentAlignment: Alignment = .leading,
        @ViewBuilder itemContent: @escaping (GlassSelectionItem<ID>, Bool) -> ItemContent
    ) {
        self.items = items
        self._selection = selection
        self.axis = axis
        self.itemSpacing = itemSpacing
        self.padding = padding
        self.contentInsets = contentInsets
        self.selectedCornerRadius = selectedCornerRadius
        self.fillsAvailableSpace = fillsAvailableSpace
        self.showsContainer = showsContainer
        self.contentAlignment = contentAlignment
        self.itemContent = itemContent
    }

    var body: some View {
        selectionBody
            .coordinateSpace(name: coordinateSpaceName)
            .onPreferenceChange(GlassSelectionFramePreferenceKey.self) { frames in
                itemFrames = frames
            }
            .contentShape(Rectangle())
            .simultaneousGesture(dragSelectionGesture)
            .animation(.spring(response: 0.32, dampingFraction: 0.82), value: selection)
    }

    @ViewBuilder
    private var stack: some View {
        switch axis {
        case .horizontal:
            HStack(spacing: itemSpacing) {
                itemButtons
            }
        case .vertical:
            VStack(spacing: itemSpacing) {
                itemButtons
            }
        }
    }

    @ViewBuilder
    private var selectionBody: some View {
        if showsContainer {
            stack
                .padding(padding)
                .glassControlSurface(cornerRadius: axis == .horizontal ? GlassRadius.small : GlassRadius.medium)
        } else {
            stack
                .padding(padding)
        }
    }

    private var itemButtons: some View {
        ForEach(items) { item in
            let isSelected = selection == item.id
            Button {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                    selection = item.id
                }
            } label: {
                itemContent(item, isSelected)
                    .frame(maxWidth: fillsAvailableSpace ? .infinity : nil, alignment: contentAlignment)
                    .padding(contentInsets)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: selectedCornerRadius, style: .continuous)
                                .fill(.ultraThinMaterial)
                                .matchedGeometryEffect(id: "selection", in: selectionNamespace)
                        }
                    }
            }
            .buttonStyle(.plain)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: GlassSelectionFramePreferenceKey.self,
                        value: [AnyHashable(item.id): proxy.frame(in: .named(coordinateSpaceName))]
                    )
                }
            }
        }
    }

    private var dragSelectionGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(coordinateSpaceName))
            .onChanged { value in
                guard let target = nearestItem(to: value.location) else { return }
                guard target != selection else { return }
                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                    selection = target
                }
            }
    }

    private func nearestItem(to location: CGPoint) -> ID? {
        if let containing = items.first(where: { item in
            itemFrames[AnyHashable(item.id)]?.contains(location) == true
        }) {
            return containing.id
        }

        return items.min(by: { lhs, rhs in
            guard let lhsFrame = itemFrames[AnyHashable(lhs.id)],
                  let rhsFrame = itemFrames[AnyHashable(rhs.id)] else {
                return false
            }

            let lhsCenter = CGPoint(x: lhsFrame.midX, y: lhsFrame.midY)
            let rhsCenter = CGPoint(x: rhsFrame.midX, y: rhsFrame.midY)
            let lhsDistance = hypot(lhsCenter.x - location.x, lhsCenter.y - location.y)
            let rhsDistance = hypot(rhsCenter.x - location.x, rhsCenter.y - location.y)
            return lhsDistance < rhsDistance
        })?.id
    }
}

/// A bare symbol button, such as the ✕ that clears a search field, with a click area larger
/// than its symbol. The negative padding keeps that area from growing the row it sits in.
struct CompactIconButton<S: ShapeStyle>: View {
    /// macOS's default control size; its minimum is 20 points.
    static var hitSize: CGFloat { 28 }

    /// The tooltip and the VoiceOver label.
    let title: String
    let systemImage: String
    var font: Font = .system(size: 12, weight: .semibold)
    let style: S
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(font)
                .foregroundStyle(style)
                .frame(width: Self.hitSize, height: Self.hitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .padding(-7)
    }
}
