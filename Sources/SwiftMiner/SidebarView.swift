import SwiftUI
import SwiftMinerCore

/// Sidebar navigation for the multi-miner dashboard (Phase 6).
///
/// Sections:
///   Overview
///   Miners
///   Drops
///   Activity Log
struct SidebarView: View {
    @Environment(NavigationModel.self) private var navigation
    private var settings: Settings { .shared }
    @Namespace private var selectionHighlightNamespace
    @State private var rowFrames: [NavigationModel.SidebarItem: CGRect] = [:]
    @State private var isDraggingSelection = false

    private static let dragCoordinateSpace = "sidebarSelectorDrag"

    /// Counted over the miners the UI presents, so a screenshot fixture's fleet
    /// and its badge agree. Outside DEBUG that is the real list, reordered.
    private var minerAttentionCount: Int {
        MinerAttention.attentionCount(
            miners: SwiftMinerFleet.displayedMiners(from: navigation.minerManager.miners),
            settings: settings
        )
    }

    fileprivate var sidebarItems: [SidebarItemSpec] {
        [
            SidebarItemSpec(
                id: .overview,
                title: "Overview",
                systemImage: SystemSymbolCompatibility.resolvedName(for: "list.dash.header.rectangle.fill")
            ),
            SidebarItemSpec(id: .miners, title: "Miners", systemImage: "cpu"),
            SidebarItemSpec(id: .drops, title: "Drops", systemImage: "gamecontroller.fill"),
            SidebarItemSpec(
                id: .events,
                title: "Activity Log",
                systemImage: SystemSymbolCompatibility.resolvedName(for: "waveform.path.ecg.text.clipboard.fill")
            ),
        ]
    }

    private var currentSelection: NavigationModel.SidebarItem {
        navigation.selectedItem ?? .overview
    }

    @ViewBuilder
    private func rowView(for item: SidebarItemSpec) -> some View {
        let attention = item.id == .miners ? minerAttentionCount : 0
        SidebarRow(
            item: item,
            isSelected: currentSelection == item.id,
            selectionHighlightNamespace: selectionHighlightNamespace,
            attentionCount: attention
        ) {
            navigation.selectedItem = item.id
        }
    }

    var body: some View {
        ZStack {
            SidebarMaterialBackground()

            VStack(alignment: .leading, spacing: 2) {
                ForEach(sidebarItems) { item in
                    rowView(for: item)
                }

                Spacer(minLength: 0)
            }
            .animation(.easeInOut(duration: 0.18), value: currentSelection)
            .padding(.horizontal, 8)
            .padding(.top, 10)
            .coordinateSpace(name: Self.dragCoordinateSpace)
            .onPreferenceChange(SidebarRowFramesKey.self) { rowFrames = $0 }
            .gesture(selectionDragGesture)
        }
        .navigationTitle("SwiftMiner")
    }

    private var selectionDragGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.dragCoordinateSpace))
            .onChanged { value in
                isDraggingSelection = true
                updateSelection(forDragLocation: value.location)
            }
            .onEnded { _ in
                isDraggingSelection = false
            }
    }

    private func updateSelection(forDragLocation point: CGPoint) {
        guard let target = sidebarItems.first(where: { rowFrames[$0.id]?.contains(point) ?? false }) else {
            return
        }
        guard navigation.selectedItem != target.id else { return }
        navigation.selectedItem = target.id
    }
}

// MARK: - Drag tracking

private struct SidebarRowFramesKey: PreferenceKey {
    static var defaultValue: [NavigationModel.SidebarItem: CGRect] { [:] }
    static func reduce(value: inout [NavigationModel.SidebarItem: CGRect], nextValue: () -> [NavigationModel.SidebarItem: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

// MARK: - Sidebar Row & Selection Highlight (ported from SwiftBot)

fileprivate struct SidebarItemSpec: Identifiable {
    let id: NavigationModel.SidebarItem
    let title: String
    let systemImage: String
}

private struct SidebarRow: View {
    @Environment(\.swiftMinerAppearance) private var appearance
    let item: SidebarItemSpec
    let isSelected: Bool
    let selectionHighlightNamespace: Namespace.ID
    let attentionCount: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: item.systemImage)
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 18)

                Text(item.title)
                    .font(.system(size: 14, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)

                Spacer(minLength: 0)

                if attentionCount > 0 {
                    Text("\(attentionCount)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange, in: Capsule())
                }
            }
            .foregroundStyle(isSelected && appearance.usesTintedSurfaces ? Color.white : Color.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background {
                if isSelected {
                    SidebarSelectionHighlight()
                        .matchedGeometryEffect(id: "sidebarSelectionHighlight", in: selectionHighlightNamespace)
                }
            }
            .background(
                GeometryReader { geo in
                    Color.clear.preference(
                        key: SidebarRowFramesKey.self,
                        value: [item.id: geo.frame(in: .named("sidebarSelectorDrag"))]
                    )
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityValue(attentionCount > 0 ? "\(attentionCount) need attention" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct SidebarSelectionHighlight: View {
    @Environment(\.swiftMinerAppearance) private var appearance
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        if appearance.usesTintedSurfaces {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(appearance.prominentFill)
                .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.65 : 0), lineWidth: 1.25)
        } else {
            AppearanceRoundedSurface(
                role: .selected,
                cornerRadius: 11,
                material: controlActiveState == .active ? .ultraThinMaterial : .bar
            )
        }
    }
}

// MARK: - Preview

#Preview {
    NavigationSplitView {
        SidebarView()
    } content: {
        Text("Content")
    } detail: {
        Text("Detail")
    }
    .environment(NavigationModel(clientId: "preview"))
}
