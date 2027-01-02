import DSCore
import SwiftUI

// MARK: - Deterministic Responsive 2-Column Layout (Zero Ideal-Width Jumping)

/// Places children in 2 equal-width columns when available width fits both columns + spacing,
/// otherwise stacks them vertically at full width. Outer edges stay mathematically locked to
/// container bounds regardless of inner text or state transitions.
struct PracticeRoomResponsiveColumnsLayout: Layout {
    var minColumnWidth: CGFloat = 300
    var spacing: CGFloat = 16

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let totalWidth = proposal.width ?? (minColumnWidth * 2 + spacing)
        let twoColumns = subviews.count >= 2 && totalWidth >= minColumnWidth * 2 + spacing

        if twoColumns {
            let colWidth = max(0, (totalWidth - spacing) / 2)
            let rows = stride(from: 0, to: subviews.count, by: 2)
            var totalHeight: CGFloat = 0
            for (rowIndex, start) in rows.enumerated() {
                if rowIndex > 0 { totalHeight += spacing }
                let leftSize = subviews[start].sizeThatFits(ProposedViewSize(width: colWidth, height: nil))
                let rightSize = start + 1 < subviews.count
                    ? subviews[start + 1].sizeThatFits(ProposedViewSize(width: colWidth, height: nil))
                    : .zero
                totalHeight += max(leftSize.height, rightSize.height)
            }
            return CGSize(width: totalWidth, height: totalHeight)
        } else {
            var totalHeight: CGFloat = 0
            for (idx, subview) in subviews.enumerated() {
                if idx > 0 { totalHeight += spacing }
                let size = subview.sizeThatFits(ProposedViewSize(width: totalWidth, height: nil))
                totalHeight += size.height
            }
            return CGSize(width: totalWidth, height: totalHeight)
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let totalWidth = bounds.width
        let twoColumns = subviews.count >= 2 && totalWidth >= minColumnWidth * 2 + spacing

        if twoColumns {
            let colWidth = max(0, (totalWidth - spacing) / 2)
            var y = bounds.minY
            var idx = 0
            while idx < subviews.count {
                let leftSize = subviews[idx].sizeThatFits(ProposedViewSize(width: colWidth, height: nil))
                let rightSize = idx + 1 < subviews.count
                    ? subviews[idx + 1].sizeThatFits(ProposedViewSize(width: colWidth, height: nil))
                    : .zero
                let rowHeight = max(leftSize.height, rightSize.height)
                subviews[idx].place(
                    at: CGPoint(x: bounds.minX, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: colWidth, height: rowHeight)
                )
                if idx + 1 < subviews.count {
                    subviews[idx + 1].place(
                        at: CGPoint(x: bounds.minX + colWidth + spacing, y: y),
                        anchor: .topLeading,
                        proposal: ProposedViewSize(width: colWidth, height: rowHeight)
                    )
                }
                y += rowHeight + spacing
                idx += 2
            }
        } else {
            var y = bounds.minY
            for subview in subviews {
                let size = subview.sizeThatFits(ProposedViewSize(width: totalWidth, height: nil))
                subview.place(
                    at: CGPoint(x: bounds.minX, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: totalWidth, height: size.height)
                )
                y += size.height + spacing
            }
        }
    }
}

/// Deterministic wrapping horizontal flow layout for badges and inline metadata pills.
/// Never overflows or clips horizontally across Chinese/English copy and narrow-to-wide widths.
struct PracticeRoomBadgeFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let maxWidth = proposal.width ?? .infinity
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0
        var totalHeight: CGFloat = 0

        for subview in subviews {
            let itemProposal = maxWidth.isFinite ? ProposedViewSize(width: maxWidth, height: nil) : .unspecified
            let size = subview.sizeThatFits(itemProposal)
            if rowWidth > 0 && rowWidth + horizontalSpacing + size.width > maxWidth {
                totalWidth = max(totalWidth, rowWidth)
                totalHeight += rowHeight + verticalSpacing
                rowWidth = size.width
                rowHeight = size.height
            } else {
                if rowWidth > 0 { rowWidth += horizontalSpacing }
                rowWidth += size.width
                rowHeight = max(rowHeight, size.height)
            }
        }
        totalWidth = max(totalWidth, rowWidth)
        totalHeight += rowHeight
        return CGSize(
            width: maxWidth.isFinite ? min(maxWidth, totalWidth) : totalWidth,
            height: totalHeight
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let maxWidth = max(1, bounds.width)
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            let clampedWidth = min(size.width, maxWidth)
            if x > bounds.minX && (x - bounds.minX) + horizontalSpacing + clampedWidth > maxWidth {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            if x > bounds.minX {
                x += horizontalSpacing
            }
            subview.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: clampedWidth, height: size.height)
            )
            x += clampedWidth
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - macOS-Style Monochrome Vector Glyphs

struct RoomPlatformGlyphView: View {
    let platform: RoomComputerPlatform
    var size: CGFloat = 14

    var body: some View {
        Canvas { ctx, canvasSize in
            let s = min(canvasSize.width, canvasSize.height) / 16
            ctx.scaleBy(x: s, y: s)
            let strokeStyle = StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round)

            switch platform {
            case .macOS:
                let rect = Path(roundedRect: CGRect(x: 2, y: 2, width: 12, height: 12), cornerRadius: 3)
                ctx.stroke(rect, with: .foreground, style: strokeStyle)
                var nose = Path()
                nose.move(to: CGPoint(x: 8.3, y: 2.4))
                nose.addCurve(to: CGPoint(x: 8.2, y: 9.2), control1: CGPoint(x: 7.1, y: 5.6), control2: CGPoint(x: 7.1, y: 8.4))
                nose.addLine(to: CGPoint(x: 9.5, y: 9.2))
                nose.addCurve(to: CGPoint(x: 8.6, y: 13.6), control1: CGPoint(x: 8.5, y: 10.6), control2: CGPoint(x: 8.3, y: 12))
                ctx.stroke(nose, with: .foreground, style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                ctx.fill(Path(ellipseIn: CGRect(x: 4.55, y: 5.25, width: 1.7, height: 1.7)), with: .foreground)
                ctx.fill(Path(ellipseIn: CGRect(x: 9.85, y: 5.25, width: 1.7, height: 1.7)), with: .foreground)
                var smile = Path()
                smile.move(to: CGPoint(x: 5.1, y: 10.3))
                smile.addCurve(to: CGPoint(x: 10.9, y: 10.3), control1: CGPoint(x: 6.6, y: 11.7), control2: CGPoint(x: 9.4, y: 11.7))
                ctx.stroke(smile, with: .foreground, style: StrokeStyle(lineWidth: 1.2, lineCap: .round))

            case .windows10:
                var panes = Path()
                panes.move(to: CGPoint(x: 2, y: 4.2))
                panes.addLine(to: CGPoint(x: 7.2, y: 3.4))
                panes.addLine(to: CGPoint(x: 7.2, y: 7.6))
                panes.addLine(to: CGPoint(x: 2, y: 7.6))
                panes.closeSubpath()

                panes.move(to: CGPoint(x: 8.1, y: 3.3))
                panes.addLine(to: CGPoint(x: 14, y: 2.3))
                panes.addLine(to: CGPoint(x: 14, y: 7.6))
                panes.addLine(to: CGPoint(x: 8.1, y: 7.6))
                panes.closeSubpath()

                panes.move(to: CGPoint(x: 2, y: 8.4))
                panes.addLine(to: CGPoint(x: 7.2, y: 8.4))
                panes.addLine(to: CGPoint(x: 7.2, y: 12.6))
                panes.addLine(to: CGPoint(x: 2, y: 11.8))
                panes.closeSubpath()

                panes.move(to: CGPoint(x: 8.1, y: 8.4))
                panes.addLine(to: CGPoint(x: 14, y: 8.4))
                panes.addLine(to: CGPoint(x: 14, y: 13.7))
                panes.addLine(to: CGPoint(x: 8.1, y: 12.7))
                panes.closeSubpath()
                ctx.fill(panes, with: .foreground)

            case .windows11:
                let tiles = [
                    CGRect(x: 2.2, y: 2.2, width: 5.2, height: 5.2),
                    CGRect(x: 8.6, y: 2.2, width: 5.2, height: 5.2),
                    CGRect(x: 2.2, y: 8.6, width: 5.2, height: 5.2),
                    CGRect(x: 8.6, y: 8.6, width: 5.2, height: 5.2),
                ]
                for rect in tiles {
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 0.8), with: .foreground)
                }

            case .windowsOther:
                let tiles = [
                    CGRect(x: 2.3, y: 2.3, width: 4.8, height: 4.8),
                    CGRect(x: 8.9, y: 2.3, width: 4.8, height: 4.8),
                    CGRect(x: 2.3, y: 8.9, width: 4.8, height: 4.8),
                    CGRect(x: 8.9, y: 8.9, width: 4.8, height: 4.8),
                ]
                for rect in tiles {
                    ctx.stroke(Path(roundedRect: rect, cornerRadius: 0.7), with: .foreground, style: StrokeStyle(lineWidth: 1.25))
                }

            case .ubuntu:
                let ring = Path(ellipseIn: CGRect(x: 3.7, y: 3.7, width: 8.6, height: 8.6))
                ctx.stroke(ring, with: .foreground, style: StrokeStyle(lineWidth: 1.45, dash: [5.8, 3.2]))
                for center in [CGPoint(x: 3.1, y: 8), CGPoint(x: 10.7, y: 3.9), CGPoint(x: 10.7, y: 12.1)] {
                    ctx.fill(Path(ellipseIn: CGRect(x: center.x - 1.45, y: center.y - 1.45, width: 2.9, height: 2.9)), with: .foreground)
                }

            case .linuxOther:
                ctx.stroke(Path(roundedRect: CGRect(x: 2, y: 2.5, width: 12, height: 11), cornerRadius: 2.2), with: .foreground, style: strokeStyle)
                var prompt = Path()
                prompt.move(to: CGPoint(x: 5, y: 6.2))
                prompt.addLine(to: CGPoint(x: 7.2, y: 8))
                prompt.addLine(to: CGPoint(x: 5, y: 9.8))
                prompt.move(to: CGPoint(x: 8.4, y: 10))
                prompt.addLine(to: CGPoint(x: 11.2, y: 10))
                ctx.stroke(prompt, with: .foreground, style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))

            case .unknown:
                ctx.stroke(Path(roundedRect: CGRect(x: 2, y: 2.5, width: 12, height: 8.5), cornerRadius: 1.8), with: .foreground, style: strokeStyle)
                var stand = Path()
                stand.move(to: CGPoint(x: 8, y: 11))
                stand.addLine(to: CGPoint(x: 8, y: 13.5))
                stand.move(to: CGPoint(x: 6.2, y: 13.5))
                stand.addLine(to: CGPoint(x: 9.8, y: 13.5))
                ctx.stroke(stand, with: .foreground, style: strokeStyle)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

enum RoomGlyphTransportKind {
    case ethernet, wifi, bluetooth, lan, none, unknown
}

struct RoomTransportGlyphView: View {
    let kind: RoomGlyphTransportKind
    var slashed: Bool = false
    var size: CGFloat = 12

    var body: some View {
        Canvas { ctx, canvasSize in
            let s = min(canvasSize.width, canvasSize.height) / 16
            ctx.scaleBy(x: s, y: s)

            switch kind {
            case .ethernet:
                ctx.stroke(
                    Path(roundedRect: CGRect(x: 2.8, y: 3.2, width: 10.4, height: 7.6), cornerRadius: 1.6),
                    with: .foreground,
                    style: StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round)
                )
                var pins = Path()
                for x in [5.5, 8.0, 10.5] {
                    pins.move(to: CGPoint(x: x, y: 3.4))
                    pins.addLine(to: CGPoint(x: x, y: 5.6))
                }
                ctx.stroke(pins, with: .foreground, style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
                var stem = Path()
                stem.move(to: CGPoint(x: 8, y: 10.8))
                stem.addLine(to: CGPoint(x: 8, y: 13.6))
                stem.move(to: CGPoint(x: 5.6, y: 13.6))
                stem.addLine(to: CGPoint(x: 10.4, y: 13.6))
                ctx.stroke(stem, with: .foreground, style: StrokeStyle(lineWidth: 1.4, lineCap: .round))

            case .wifi:
                var waves = Path()
                waves.move(to: CGPoint(x: 2.4, y: 6.2))
                waves.addCurve(to: CGPoint(x: 13.6, y: 6.2), control1: CGPoint(x: 5.6, y: 3.5), control2: CGPoint(x: 10.4, y: 3.5))
                waves.move(to: CGPoint(x: 4.6, y: 8.8))
                waves.addCurve(to: CGPoint(x: 11.4, y: 8.8), control1: CGPoint(x: 6.5, y: 7.1), control2: CGPoint(x: 9.5, y: 7.1))
                ctx.stroke(waves, with: .foreground, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                ctx.fill(Path(ellipseIn: CGRect(x: 6.75, y: 10.75, width: 2.5, height: 2.5)), with: .foreground)

            case .bluetooth:
                var rune = Path()
                rune.move(to: CGPoint(x: 5, y: 4.8))
                rune.addLine(to: CGPoint(x: 11, y: 10.8))
                rune.addLine(to: CGPoint(x: 8, y: 13.8))
                rune.addLine(to: CGPoint(x: 8, y: 2.2))
                rune.addLine(to: CGPoint(x: 11, y: 5.2))
                rune.addLine(to: CGPoint(x: 5, y: 11.2))
                ctx.stroke(rune, with: .foreground, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))

            case .lan:
                ctx.stroke(Path(ellipseIn: CGRect(x: 2.5, y: 2.5, width: 11, height: 11)), with: .foreground, style: StrokeStyle(lineWidth: 1.4))
                var meridians = Path()
                meridians.move(to: CGPoint(x: 2.8, y: 8))
                meridians.addLine(to: CGPoint(x: 13.2, y: 8))
                meridians.move(to: CGPoint(x: 8, y: 2.6))
                meridians.addCurve(to: CGPoint(x: 8, y: 13.4), control1: CGPoint(x: 9.8, y: 4.4), control2: CGPoint(x: 9.8, y: 11.6))
                meridians.move(to: CGPoint(x: 8, y: 2.6))
                meridians.addCurve(to: CGPoint(x: 8, y: 13.4), control1: CGPoint(x: 6.2, y: 4.4), control2: CGPoint(x: 6.2, y: 11.6))
                ctx.stroke(meridians, with: .foreground, style: StrokeStyle(lineWidth: 1.2))

            case .none:
                ctx.stroke(Path(ellipseIn: CGRect(x: 2.8, y: 2.8, width: 10.4, height: 10.4)), with: .foreground, style: StrokeStyle(lineWidth: 1.4))
                var dash = Path()
                dash.move(to: CGPoint(x: 5.2, y: 8))
                dash.addLine(to: CGPoint(x: 10.8, y: 8))
                ctx.stroke(dash, with: .foreground, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))

            case .unknown:
                ctx.stroke(Path(ellipseIn: CGRect(x: 2.5, y: 2.5, width: 11, height: 11)), with: .foreground, style: StrokeStyle(lineWidth: 1.35, dash: [2.5, 2]))
                var q = Path()
                q.move(to: CGPoint(x: 6.6, y: 6.4))
                q.addCurve(to: CGPoint(x: 9.5, y: 6.3), control1: CGPoint(x: 6.6, y: 5.1), control2: CGPoint(x: 9.5, y: 5.1))
                q.addCurve(to: CGPoint(x: 8.1, y: 8.5), control1: CGPoint(x: 9.5, y: 7.2), control2: CGPoint(x: 8.2, y: 7.5))
                ctx.stroke(q, with: .foreground, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
                ctx.fill(Path(ellipseIn: CGRect(x: 7.25, y: 9.95, width: 1.7, height: 1.7)), with: .foreground)
            }

            if slashed {
                var slash = Path()
                slash.move(to: CGPoint(x: 2.2, y: 13.8))
                slash.addLine(to: CGPoint(x: 13.8, y: 2.2))
                ctx.stroke(slash, with: .foreground, style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct RoomRobotGlyphView: View {
    var size: CGFloat = 13

    var body: some View {
        Canvas { ctx, canvasSize in
            let s = min(canvasSize.width, canvasSize.height) / 16
            ctx.scaleBy(x: s, y: s)
            var antenna = Path()
            antenna.move(to: CGPoint(x: 8, y: 2.2))
            antenna.addLine(to: CGPoint(x: 8, y: 4.4))
            ctx.stroke(antenna, with: .foreground, style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
            ctx.fill(Path(ellipseIn: CGRect(x: 7, y: 1, width: 2, height: 2)), with: .foreground)
            ctx.stroke(Path(roundedRect: CGRect(x: 3, y: 4.6, width: 10, height: 7.4), cornerRadius: 2), with: .foreground, style: StrokeStyle(lineWidth: 1.4))
            ctx.fill(Path(ellipseIn: CGRect(x: 5.1, y: 7.1, width: 2, height: 2)), with: .foreground)
            ctx.fill(Path(ellipseIn: CGRect(x: 8.9, y: 7.1, width: 2, height: 2)), with: .foreground)
            var wheels = Path()
            wheels.move(to: CGPoint(x: 4.2, y: 13.5))
            wheels.addLine(to: CGPoint(x: 6.4, y: 13.5))
            wheels.move(to: CGPoint(x: 9.6, y: 13.5))
            wheels.addLine(to: CGPoint(x: 11.8, y: 13.5))
            ctx.stroke(wheels, with: .foreground, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - Width Measurement Preference Key (Safe Inside ScrollView)

private struct TopologyContainerWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

// MARK: - Main Topology Visualization View

struct PracticeRoomTopologyView: View {
    let snapshot: RoomTopologySnapshot
    var onAssignStation: ((String, AllianceStation?) -> Void)? = nil
    var onKickMember: ((String) -> Void)? = nil
    var onCycleSimulatedRobot: ((String) -> Void)? = nil
    var onToggleSimulatedTransport: ((String, RoomPeerTransportKind) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measuredWidth: CGFloat = 820
    @State private var selectedMemberID: String?
    @State private var hoveredMemberID: String?

    init(
        snapshot: RoomTopologySnapshot,
        initialSelectedMemberID: String? = nil,
        onAssignStation: ((String, AllianceStation?) -> Void)? = nil,
        onKickMember: ((String) -> Void)? = nil,
        onCycleSimulatedRobot: ((String) -> Void)? = nil,
        onToggleSimulatedTransport: ((String, RoomPeerTransportKind) -> Void)? = nil
    ) {
        self.snapshot = snapshot
        self.onAssignStation = onAssignStation
        self.onKickMember = onKickMember
        self.onCycleSimulatedRobot = onCycleSimulatedRobot
        self.onToggleSimulatedTransport = onToggleSimulatedTransport
        _selectedMemberID = State(initialValue: initialSelectedMemberID)
    }

    private var activeSelectedMember: RoomTopologyMember? {
        guard let selectedMemberID else { return nil }
        return snapshot.members.first { $0.id == selectedMemberID }
    }

    private var layout: RoomTopologyLayout {
        RoomTopologyLayout.compute(snapshot: snapshot, width: measuredWidth)
    }

    private var canInteractAssign: Bool {
        snapshot.canAssignStations && onAssignStation != nil
    }

    private var canUnassignSelected: Bool {
        canInteractAssign && snapshot.canUnassignStations && activeSelectedMember?.station != nil
    }

    private var layoutAnimationKey: [String] {
        snapshot.members.map { "\($0.id):\($0.station.map { Int($0.rawValue) } ?? -1):\($0.robotState.rawValue):\($0.isReady)" }
        + snapshot.peerLinks.map { "\($0.id):\($0.transports.map { "\($0.kind.rawValue)-\($0.status.rawValue)" }.joined(separator: ","))" }
    }

    private var transitionAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if shouldShowSafetyStrip {
                safetyStatusStrip
            }

            hintBanner

            // Full-width zero-feedback container probe + visual canvas overlay
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: layout.height)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(key: TopologyContainerWidthKey.self, value: floor(proxy.size.width))
                    }
                )
                .overlay(alignment: .topLeading) {
                    topologyCanvas(layout)
                }
                .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DSTheme.line))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .onPreferenceChange(TopologyContainerWidthKey.self) { newWidth in
                    if newWidth >= 300, abs(newWidth - measuredWidth) >= 1 {
                        measuredWidth = newWidth
                    }
                }

            if let selected = activeSelectedMember {
                inspectorView(selected)
            }

            legendView
        }
        .onChange(of: snapshot.members.map(\.id)) { _, ids in
            if let selectedMemberID, !ids.contains(selectedMemberID) {
                self.selectedMemberID = nil
            }
        }
    }

    // MARK: - E-Stop & Freshness Strip (ADR-0031 4-Way Distinction, Never Claims Unconfirmed All-Stopped)

    private var safetySummary: RoomTopologySafetySummary {
        snapshot.safetySummary
    }

    private var shouldShowSafetyStrip: Bool {
        safetySummary.shouldShowStrip
    }

    private var safetyStatusStrip: some View {
        let summary = safetySummary
        let accentColor = summary.hasRoomWideEstop ? DSTheme.danger : DSTheme.warning
        let noteText: String
        if snapshot.isStale {
            noteText = tr("房主状态已过期，远端在线/机器人/急停状态均已降级为未知。")
        } else if !summary.staleRemoteEvidence.isEmpty {
            noteText = PracticeRoomL10n.text(PracticeRoomL10n.staleRemoteEvidenceFootnote)
        } else {
            noteText = tr("仅反映各节点直接观测或最新有效报告，不代表未回报节点已停止。")
        }

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(tr("急停锁存与状态新鲜度提示"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DSTheme.textPrimary)
                Spacer(minLength: 4)
            }
            PracticeRoomBadgeFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                safetyStripBadges(summary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(noteText)
                .font(.system(size: 11))
                .foregroundStyle(DSTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(accentColor.opacity(0.42)))
    }

    @ViewBuilder
    private func safetyStripBadges(_ summary: RoomTopologySafetySummary) -> some View {
        if summary.hasRoomWideEstop {
            DSBadge(
                text: PracticeRoomL10n.text(PracticeRoomL10n.roomEstopActive),
                color: DSTheme.danger,
                symbol: "exclamationmark.octagon.fill"
            )
        }
        if !summary.localLatched.isEmpty {
            DSBadge(
                text: tr("本机已锁存：%@", summary.localLatched.map(\.name).joined(separator: ", ")),
                color: DSTheme.danger,
                symbol: "exclamationmark.octagon.fill"
            )
        }
        if !summary.remoteLatched.isEmpty {
            DSBadge(
                text: tr("已收到远端锁存报告：%@", summary.remoteLatched.map(\.name).joined(separator: ", ")),
                color: DSTheme.danger,
                symbol: "exclamationmark.triangle.fill"
            )
        }
        ForEach(summary.activeOrigins) { origin in
            DSBadge(
                text: origin.localizedLabel,
                color: DSTheme.danger,
                symbol: "bolt.shield.fill"
            )
        }
        ForEach(summary.incidentSequences, id: \.self) { seq in
            DSBadge(
                text: tr("事件 #%@", seq),
                color: DSTheme.textSecondary,
                symbol: "number"
            )
        }
        if !summary.staleExpired.isEmpty {
            DSBadge(
                text: tr("最后已知状态已过期：%@", summary.staleExpired.map(\.name).joined(separator: ", ")),
                color: DSTheme.warning,
                symbol: "clock.badge.exclamationmark"
            )
        }
        if !summary.staleLastKnownLatched.isEmpty {
            DSBadge(
                text: PracticeRoomL10n.text(
                    PracticeRoomL10n.staleLastKnownLatchedFormat,
                    summary.staleLastKnownLatched.map(\.name).joined(separator: ", ")
                ),
                color: DSTheme.warning,
                symbol: "exclamationmark.triangle.fill"
            )
        }
        if !snapshot.isStale && !summary.staleRemoteEvidence.isEmpty {
            DSBadge(
                text: PracticeRoomL10n.text(
                    PracticeRoomL10n.staleRemoteEvidenceListFormat,
                    summary.staleRemoteEvidence.map(\.name).joined(separator: ", ")
                ),
                color: DSTheme.warning,
                symbol: "exclamationmark.circle.fill"
            )
        }
        if !summary.unknownPeers.isEmpty {
            DSBadge(
                text: tr("对端状态未知：%@", summary.unknownPeers.map(\.name).joined(separator: ", ")),
                color: DSTheme.textSecondary,
                symbol: "questionmark.circle"
            )
        }
    }

    // MARK: - Hint Banner

    private var hintBanner: some View {
        let isAssigning = activeSelectedMember != nil && canInteractAssign
        let message: String
        if let selected = activeSelectedMember, canInteractAssign {
            if snapshot.canUnassignStations {
                message = tr("已选中 %@ — 点击空的红/蓝站位分配，或点击虚线圆圈取消站位", selected.name)
            } else {
                message = tr("已选中 %@ — 点击空的红/蓝站位分配", selected.name)
            }
        } else if canInteractAssign {
            message = tr("点击任意电脑选中，再点击空的红/蓝站位分配，或点击已分配电脑取消站位。")
        } else {
            message = tr("仅房主可分配站位；点击电脑节点可查看设备、机器人与链路明细。")
        }

        return HStack(spacing: 8) {
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(isAssigning ? DSTheme.textPrimary : DSTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if activeSelectedMember != nil {
                Button(tr("取消选中")) {
                    selectedMemberID = nil
                }
                .buttonStyle(DSActionStyle())
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            isAssigning ? DSTheme.accent.opacity(0.08) : DSTheme.card,
            in: RoundedRectangle(cornerRadius: 7)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(isAssigning ? DSTheme.accent.opacity(0.32) : DSTheme.line)
        )
    }

    // MARK: - Visual Canvas

    private func topologyCanvas(_ layout: RoomTopologyLayout) -> some View {
        let unassignedCount = snapshot.members.filter { $0.station == nil }.count
        let redCount = snapshot.members.filter { $0.station?.isRed == true }.count
        let blueCount = snapshot.members.filter { $0.station?.isRed == false }.count

        return ZStack(alignment: .topLeading) {
            // Layer 1: Vector shapes (dashed unassigned circle, alliance rounded rects, dashed lines)
            Canvas { ctx, _ in
                // Dashed unassigned circle
                let ringRect = CGRect(
                    x: layout.circleCenter.x - layout.circleRadius,
                    y: layout.circleCenter.y - layout.circleRadius,
                    width: layout.circleRadius * 2,
                    height: layout.circleRadius * 2
                )
                let ringPath = Path(ellipseIn: ringRect)
                ctx.fill(
                    ringPath,
                    with: .color(canUnassignSelected ? DSTheme.accent.opacity(0.07) : DSTheme.surface.opacity(0.45))
                )
                ctx.stroke(
                    ringPath,
                    with: .color(canUnassignSelected ? DSTheme.accent : DSTheme.textSecondary.opacity(0.48)),
                    style: StrokeStyle(lineWidth: canUnassignSelected ? 2 : 1.5, dash: [6, 5])
                )

                // Red Alliance vertical rounded rectangle
                let redPath = Path(roundedRect: layout.redAllianceRect, cornerRadius: 12)
                ctx.fill(redPath, with: .color(DSTheme.allianceRed.opacity(0.07)))
                ctx.stroke(redPath, with: .color(DSTheme.allianceRed.opacity(0.40)), lineWidth: 1.5)

                // Blue Alliance vertical rounded rectangle
                let bluePath = Path(roundedRect: layout.blueAllianceRect, cornerRadius: 12)
                ctx.fill(bluePath, with: .color(DSTheme.allianceBlue.opacity(0.07)))
                ctx.stroke(bluePath, with: .color(DSTheme.allianceBlue.opacity(0.40)), lineWidth: 1.5)

                // Peer-to-peer room communication dashed curves
                for pl in layout.peerLinks {
                    var path = Path()
                    path.move(to: pl.from)
                    path.addQuadCurve(to: pl.to, control: pl.control)
                    let lineColor: Color
                    let dash: [CGFloat]
                    if pl.link.isStale {
                        lineColor = DSTheme.warning.opacity(0.62)
                        dash = [2, 4]
                    } else {
                        switch pl.overallStatus {
                        case .connected:
                            lineColor = DSTheme.accent.opacity(0.62)
                            dash = [5, 4]
                        case .degraded:
                            lineColor = DSTheme.warning.opacity(0.88)
                            dash = [5, 4]
                        case .interrupted:
                            lineColor = DSTheme.danger.opacity(0.65)
                            dash = [3, 4]
                        }
                    }
                    ctx.stroke(path, with: .color(lineColor), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: dash))
                }

                // Computer <-> Robot dashed lines
                for c in layout.computers {
                    var line = Path()
                    line.move(to: c.robotLineStart)
                    line.addLine(to: c.robotLineEnd)
                    let style = c.member.robotStale
                        ? (color: DSTheme.warning.opacity(0.68), dash: [CGFloat(2), CGFloat(4)])
                        : robotLineStyle(for: c.member.robotState)
                    ctx.stroke(line, with: .color(style.color), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: style.dash))
                }
            }
            .frame(width: layout.width, height: layout.height)
            .allowsHitTesting(false)

            // Unassigned circle interactive drop target when host wants to unassign
            if canUnassignSelected, let selected = activeSelectedMember {
                Button {
                    assign(memberID: selected.id, station: nil)
                } label: {
                    Circle().fill(Color.clear)
                }
                .buttonStyle(.plain)
                .frame(width: layout.circleRadius * 1.4, height: layout.circleRadius * 1.4)
                .position(layout.circleCenter)
                .accessibilityLabel(tr("点击将 %@ 移回未分配圆圈", selected.name))
            }

            // Center circle caption when empty or no crossing links
            if unassignedCount == 0 || layout.peerLinks.isEmpty {
                VStack(spacing: 2) {
                    Text(unassignedCount == 0 ? tr("全部已分配") : tr("未分配区域"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(DSTheme.textSecondary)
                    if canUnassignSelected {
                        Text(tr("移回未分配"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(DSTheme.accent)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(DSTheme.card.opacity(0.85), in: Capsule())
                .position(layout.circleCenter)
                .allowsHitTesting(false)
            }

            // Alliance headers
            allianceHeader(title: tr("红方联盟"), count: redCount, color: DSTheme.allianceRed, rect: layout.redAllianceRect)
            allianceHeader(title: tr("蓝方联盟"), count: blueCount, color: DSTheme.allianceBlue, rect: layout.blueAllianceRect)

            // 6 Alliance Slots
            ForEach(layout.slots) { slot in
                slotView(slot)
            }

            // Peer link multi-transport pills
            ForEach(layout.peerLinks) { pl in
                peerBadgeView(pl)
            }

            // Robot medium badges on dashed lines
            ForEach(layout.computers) { c in
                robotLinkBadgeView(c)
            }

            // Robot chips (outside circle / outside alliance)
            ForEach(layout.computers) { c in
                robotChipView(c)
            }

            // Computer cards (smoothly animated between circle and alliance slots)
            ForEach(layout.computers) { c in
                computerCardView(c)
            }
        }
        .frame(width: layout.width, height: layout.height, alignment: .topLeading)
        .animation(transitionAnimation, value: layoutAnimationKey)
    }

    private func allianceHeader(title: String, count: Int, color: Color, rect: CGRect) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
            Spacer(minLength: 4)
            Text("\(count)/3")
                .font(.system(size: 10, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(color.opacity(0.85))
        }
        .padding(.horizontal, 10)
        .frame(width: rect.width, height: 28)
        .position(x: rect.midX, y: rect.minY + 17)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func slotView(_ slot: RoomTopologySlotPlacement) -> some View {
        let occupied = slot.occupantID != nil
        let canDropHere = canInteractAssign && activeSelectedMember != nil && !occupied
        let allianceColor = DSTheme.allianceColor(for: slot.station)
        let label = stationShortLabel(slot.station)

        let slotContent = VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(allianceColor)
            if !occupied {
                Spacer(minLength: 0)
                Text(canDropHere ? tr("点击放入") : tr("空位"))
                    .font(.system(size: 10))
                    .foregroundStyle(canDropHere ? allianceColor : DSTheme.textSecondary.opacity(0.85))
                    .frame(maxWidth: .infinity, alignment: .center)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(width: slot.rect.width, height: slot.rect.height, alignment: .topLeading)
        .background(
            DSTheme.surface.opacity(canDropHere ? 0.94 : 0.74),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    canDropHere ? allianceColor : allianceColor.opacity(0.24),
                    lineWidth: canDropHere ? 1.5 : 1
                )
        )

        if canDropHere, let selected = activeSelectedMember {
            Button {
                assign(memberID: selected.id, station: slot.station)
            } label: {
                slotContent
            }
            .buttonStyle(.plain)
            .position(slot.center)
            .accessibilityLabel(tr("点击将 %@ 分配至 %@", selected.name, label))
        } else {
            slotContent
                .position(slot.center)
                .allowsHitTesting(false)
        }
    }

    private func peerBadgeView(_ pl: RoomTopologyPeerLinkPlacement) -> some View {
        let borderColor: Color
        let bgColor: Color
        if pl.link.isStale {
            borderColor = DSTheme.warning.opacity(0.48)
            bgColor = DSTheme.warning.opacity(0.08)
        } else {
            switch pl.overallStatus {
            case .connected:
                borderColor = DSTheme.line
                bgColor = DSTheme.surface.opacity(0.96)
            case .degraded:
                borderColor = DSTheme.warning.opacity(0.55)
                bgColor = DSTheme.surface.opacity(0.96)
            case .interrupted:
                borderColor = DSTheme.danger.opacity(0.48)
                bgColor = DSTheme.danger.opacity(0.08)
            }
        }

        return HStack(spacing: 3) {
            ForEach(Array(pl.link.transports.enumerated()), id: \.offset) { _, transport in
                RoomTransportGlyphView(
                    kind: glyphKind(for: transport.kind),
                    slashed: transport.status == .interrupted,
                    size: 11
                )
                .foregroundStyle(DSTheme.accessibleForeground(for: transportColor(transport.status)))
            }
        }
        .padding(.horizontal, 5)
        .frame(width: pl.badgeRect.width, height: pl.badgeRect.height)
        .background(DSTheme.surface, in: Capsule())
        .background(bgColor, in: Capsule())
        .overlay(Capsule().strokeBorder(borderColor, lineWidth: 1))
        .opacity(pl.link.isStale ? 0.86 : 1)
        .shadow(color: Color.black.opacity(0.06), radius: 2, y: 1)
        .position(pl.badgeCenter)
        .allowsHitTesting(false)
    }

    private func robotLinkBadgeView(_ c: RoomTopologyComputerPlacement) -> some View {
        let isStale = c.member.robotStale
        let color = isStale ? DSTheme.warning : robotStateColor(c.member.robotState)
        return RoomTransportGlyphView(
            kind: robotGlyphKind(for: c.member),
            slashed: c.member.robotState == .interrupted,
            size: 11
        )
        .foregroundStyle(DSTheme.accessibleForeground(for: color))
        .frame(width: 20, height: 20)
        .background(DSTheme.surface, in: Circle())
        .overlay(Circle().fill(isStale ? DSTheme.warning.opacity(0.08) : Color.clear))
        .overlay(Circle().strokeBorder(
            color.opacity(isStale ? 0.50 : (c.member.robotState == .disconnected || c.member.robotState == .unknown ? 0.35 : 0.5)),
            lineWidth: 1
        ))
        .position(c.robotBadgeCenter)
        .allowsHitTesting(false)
    }

    private func robotChipView(_ c: RoomTopologyComputerPlacement) -> some View {
        let isStale = c.member.robotStale
        let color = isStale ? DSTheme.warning : robotStateColor(c.member.robotState)
        let isMuted = !isStale && (c.member.robotState == .disconnected || c.member.robotState == .unknown)
        let staleHelpSuffix = isStale ? " · \(PracticeRoomL10n.text(PracticeRoomL10n.staleRemoteEvidence))" : ""
        let staleA11ySuffix = isStale ? PracticeRoomL10n.text(PracticeRoomL10n.staleSuffix) : ""
        return Button {
            selectedMemberID = (selectedMemberID == c.member.id) ? nil : c.member.id
        } label: {
            HStack(spacing: 2) {
                RoomRobotGlyphView(size: 13)
                if let label = c.member.robotLabel, !label.isEmpty {
                    Text(label)
                        .font(.system(size: 9.5, weight: .semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .foregroundStyle(DSTheme.accessibleForeground(for: color))
            .padding(.horizontal, 4)
            .frame(width: c.robotRect.width, height: c.robotRect.height)
            .background(DSTheme.surface, in: RoundedRectangle(cornerRadius: 7))
            .background(
                isMuted ? DSTheme.surface.opacity(0.75) : color.opacity(0.09),
                in: RoundedRectangle(cornerRadius: 7)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(isMuted ? DSTheme.line : color.opacity(isStale ? 0.48 : 0.45), lineWidth: 1)
            )
            .opacity(isStale ? 0.88 : 1)
        }
        .buttonStyle(.plain)
        .position(c.robotCenter)
        .help(tr("%@ · 机器人连接：%@（%@）", c.member.name, c.member.robotState.localizedLabel, c.member.robotMedium.localizedLabel) + staleHelpSuffix)
        .accessibilityLabel("\(tr("%@ 的机器人（%@）", c.member.name, c.member.robotState.localizedLabel))\(staleA11ySuffix)")
    }

    private func computerCardView(_ c: RoomTopologyComputerPlacement) -> some View {
        let member = c.member
        let isSelected = selectedMemberID == member.id
        let emergencyKind = member.emergencyDisplayKind
        let isLatched = emergencyKind == .localLatched || emergencyKind == .remoteLatched
        let isOrigin = snapshot.isEmergencyOrigin(member)
        let hasStaleEvidence = member.hasStaleRemoteEvidence
        let effectiveReady = !snapshot.isStale && member.isReady
        let borderColor: Color = isSelected
            ? DSTheme.accent
            : isOrigin
                ? DSTheme.danger
                : isLatched
                    ? DSTheme.danger.opacity(0.75)
                    : member.isLocal
                        ? DSTheme.accent.opacity(0.68)
                        : (member.presenceState == .offline || hasStaleEvidence ? DSTheme.warning.opacity(0.65) : DSTheme.line)
        let borderWidth: CGFloat = (isSelected || isOrigin)
            ? 2
            : ((member.isLocal || isLatched) ? 1.5 : (hasStaleEvidence ? 1.2 : 1))

        let estopHelpParts: [String] = isLatched ? [
            emergencyKind.localizedLabel(lastKnown: member.emergencyLastKnownState),
            member.emergencyOriginMemberID.map {
                RoomEmergencyOriginInfo(memberID: $0, displayName: snapshot.member(forOriginID: $0)?.name).localizedLabel
            },
            member.emergencyIncidentSequence.map { tr("事件 #%@", $0) },
        ].compactMap { $0 } : []

        let staleHelp: String = {
            if emergencyKind == .staleExpired && member.robotStale {
                return "\(emergencyKind.localizedLabel(lastKnown: member.emergencyLastKnownState)) · \(PracticeRoomL10n.text(PracticeRoomL10n.robotReportStale))"
            }
            if emergencyKind == .staleExpired {
                return emergencyKind.localizedLabel(lastKnown: member.emergencyLastKnownState)
            }
            if member.robotStale {
                return PracticeRoomL10n.text(PracticeRoomL10n.robotReportStale)
            }
            return tr("数据已过期")
        }()

        let isHovered = hoveredMemberID == member.id
        return Button {
            selectedMemberID = isSelected ? nil : member.id
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 2.5) {
                    RoomPlatformGlyphView(platform: member.platform, size: 11.5)
                        .foregroundStyle(DSTheme.textPrimary)
                    Text(member.name)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DSTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .allowsTightening(true)
                        .truncationMode(.tail)
                    Spacer(minLength: 1)
                    if member.isHost {
                        Image(systemName: "crown.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(DSTheme.accent)
                    }
                    Image(systemName: effectiveReady ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(effectiveReady ? DSTheme.successText : DSTheme.textSecondary.opacity(0.65))
                }
                HStack(spacing: 2.5) {
                    if member.presenceState == .online {
                        Circle()
                            .fill(DSTheme.success)
                            .frame(width: 5.5, height: 5.5)
                    } else if member.presenceState == .offline {
                        Circle()
                            .fill(DSTheme.warning)
                            .frame(width: 5.5, height: 5.5)
                    } else {
                        Circle()
                            .strokeBorder(DSTheme.textSecondary.opacity(0.75), lineWidth: 1.2)
                            .frame(width: 5.5, height: 5.5)
                    }
                    Text(member.platform.shortLabel)
                        .font(.system(size: 8.5))
                        .foregroundStyle(DSTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    if isLatched {
                        Text(tr("急停"))
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(DSTheme.danger)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 2)
                            .padding(.vertical, 1)
                            .background(DSTheme.danger.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
                            .help(estopHelpParts.joined(separator: " · "))
                    } else if emergencyKind == .staleExpired || hasStaleEvidence {
                        Text(tr("过期"))
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(DSTheme.warningText)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 2)
                            .padding(.vertical, 1)
                            .background(DSTheme.warning.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
                            .help(staleHelp)
                    }
                    if member.isLocal {
                        Text(compactLocalBadgeText)
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(DSTheme.accent)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 2)
                            .padding(.vertical, 1)
                            .background(DSTheme.accentDim, in: RoundedRectangle(cornerRadius: 3))
                    }
                    if member.isSimulated {
                        Text(tr("模拟"))
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(DSTheme.warningText)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 2)
                            .padding(.vertical, 1)
                            .background(DSTheme.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
                    }
                }
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 4)
            .frame(width: c.rect.width, height: c.rect.height, alignment: .leading)
            .background(isHovered && !isSelected ? DSTheme.buttonHover : DSTheme.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).fill(isOrigin ? DSTheme.danger.opacity(0.08) : Color.clear))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(borderColor, lineWidth: borderWidth))
            .shadow(color: Color.black.opacity(isSelected || isOrigin ? 0.14 : 0.06), radius: (isSelected || isOrigin) ? 6 : 2, y: 1)
            .opacity(member.presenceState == .online ? (hasStaleEvidence ? 0.90 : 1) : 0.76)
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hoveredMemberID = member.id } else if hoveredMemberID == member.id { hoveredMemberID = nil }
        }
        .position(c.center)
        .accessibilityLabel("\(member.name), \(member.osDetailLabel)")
        .accessibilityValue(
            "\(member.station.map(stationShortLabel) ?? tr("未分配")), \(effectiveReady ? tr("已准备") : tr("未准备")), \(member.presenceState.localizedLabel), \(emergencyKind.localizedLabel(lastKnown: member.emergencyLastKnownState))"
        )
    }

    // MARK: - Selected Device Inspector

    private func inspectorView(_ member: RoomTopologyMember) -> some View {
        let memberLinks = snapshot.peerLinks.compactMap { link -> (RoomTopologyPeerLink, RoomTopologyMember)? in
            guard link.fromID == member.id || link.toID == member.id else { return nil }
            let peerID = link.fromID == member.id ? link.toID : link.fromID
            guard let peer = snapshot.members.first(where: { $0.id == peerID }) else { return nil }
            return (link, peer)
        }
        let presenceColor: Color = member.presenceState == .online
            ? DSTheme.success
            : (member.presenceState == .offline ? DSTheme.warning : DSTheme.textSecondary)
        let effectiveReady = !snapshot.isStale && member.isReady

        return VStack(alignment: .leading, spacing: 10) {
            PracticeRoomBadgeFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                HStack(spacing: 6) {
                    RoomPlatformGlyphView(platform: member.platform, size: 15)
                    Text(member.name)
                        .font(.system(size: 13, weight: .semibold))
                }
                DSBadge(text: member.osDetailLabel, color: DSTheme.textSecondary, symbol: "desktopcomputer")
                if member.isHost {
                    DSBadge(text: tr("房主"), color: DSTheme.accent, symbol: "crown.fill")
                }
                if member.isLocal {
                    DSBadge(text: tr("本机"), color: DSTheme.accent)
                }
                if member.isSimulated {
                    DSBadge(text: tr("模拟"), color: DSTheme.warning, symbol: "sparkles")
                }
                DSBadge(text: member.presenceState.localizedLabel, color: presenceColor)
                if member.hasStaleRemoteEvidence || snapshot.isStale {
                    let staleText = (!snapshot.isStale && !member.presenceStale && member.hasStaleRemoteEvidence)
                        ? PracticeRoomL10n.text(PracticeRoomL10n.staleRemoteEvidence)
                        : tr("数据已过期")
                    DSBadge(text: staleText, color: DSTheme.warning, symbol: "clock.badge.exclamationmark")
                }
                DSBadge(
                    text: effectiveReady ? tr("已准备") : tr("未准备"),
                    color: effectiveReady ? DSTheme.success : DSTheme.textSecondary,
                    symbol: effectiveReady ? "checkmark.circle.fill" : "circle"
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            if measuredWidth >= 680 {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 16) {
                        identityInspectorColumn(member).frame(maxWidth: .infinity, alignment: .leading)
                        emergencyInspectorColumn(member).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack(alignment: .top, spacing: 16) {
                        robotInspectorColumn(member).frame(maxWidth: .infinity, alignment: .leading)
                        peerLinksInspectorColumn(memberLinks).frame(maxWidth: .infinity, alignment: .leading)
                        if canInteractAssign {
                            stationInspectorColumn(member).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    identityInspectorColumn(member)
                    emergencyInspectorColumn(member)
                    robotInspectorColumn(member)
                    peerLinksInspectorColumn(memberLinks)
                    if canInteractAssign {
                        stationInspectorColumn(member)
                    }
                }
            }
        }
        .padding(12)
        .background(DSTheme.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.line))
    }

    private func identityInspectorColumn(_ member: RoomTopologyMember) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(tr("设备身份与数据来源"))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(DSTheme.textSecondary)
            PracticeRoomBadgeFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                DSBadge(text: shortDeviceID(member.deviceID), color: DSTheme.textSecondary)
                    .help(member.deviceID ?? tr("设备 ID 未知"))
                DSBadge(text: snapshot.dataSource.localizedLabel, color: DSTheme.textSecondary)
                DSBadge(text: member.presenceEvidence.localizedLabel, color: DSTheme.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func emergencyInspectorColumn(_ member: RoomTopologyMember) -> some View {
        let kind = member.emergencyDisplayKind
        let tone: Color = (kind == .localLatched || kind == .remoteLatched)
            ? DSTheme.danger
            : (kind == .staleExpired ? DSTheme.warning : DSTheme.textSecondary)
        return VStack(alignment: .leading, spacing: 5) {
            Text(tr("急停状态"))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(DSTheme.textSecondary)
            PracticeRoomBadgeFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                DSBadge(text: kind.localizedLabel(lastKnown: member.emergencyLastKnownState), color: tone)
                DSBadge(text: member.emergencyEvidence.localizedLabel, color: DSTheme.textSecondary)
                if let seq = member.emergencyIncidentSequence {
                    DSBadge(text: tr("事件 #%@", seq), color: DSTheme.textSecondary, symbol: "number")
                }
                if let origin = member.emergencyOriginMemberID {
                    let originInfo = RoomEmergencyOriginInfo(
                        memberID: origin,
                        displayName: snapshot.member(forOriginID: origin)?.name
                    )
                    DSBadge(text: originInfo.localizedLabel, color: DSTheme.textSecondary, symbol: "bolt.shield.fill")
                }
                if kind == .staleExpired, let lastKnown = member.emergencyLastKnownState {
                    DSBadge(
                        text: PracticeRoomL10n.text(
                            lastKnown == .latched ? PracticeRoomL10n.lastKnownLatched : PracticeRoomL10n.lastKnownNotLatched
                        ),
                        color: DSTheme.textSecondary
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func shortDeviceID(_ id: String?) -> String {
        guard let id, !id.isEmpty else { return tr("设备 ID 未知") }
        guard id.count > 13 else { return id }
        return "\(id.prefix(8))…\(id.suffix(4))"
    }

    private func robotInspectorColumn(_ member: RoomTopologyMember) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(tr("机器人连接"))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(DSTheme.textSecondary)
            PracticeRoomBadgeFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                DSBadge(text: member.robotState.localizedLabel, color: robotStateColor(member.robotState))
                DSBadge(text: member.robotMedium.localizedLabel, color: DSTheme.textSecondary, symbol: "cable.connector.horizontal")
                DSBadge(text: member.robotEvidence.localizedLabel, color: DSTheme.textSecondary)
                if member.robotStale {
                    DSBadge(
                        text: PracticeRoomL10n.text(PracticeRoomL10n.robotReportStale),
                        color: DSTheme.warning,
                        symbol: "clock.badge.exclamationmark"
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if snapshot.isSimulatedPreview, let onCycleSimulatedRobot {
                Button(tr("切换机器人模拟状态")) {
                    onCycleSimulatedRobot(member.id)
                }
                .buttonStyle(DSActionStyle())
            }
        }
    }

    private func peerLinksInspectorColumn(_ links: [(RoomTopologyPeerLink, RoomTopologyMember)]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(tr("电脑间通信链路"))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(DSTheme.textSecondary)
            if links.isEmpty {
                Text(tr("当前无其他电脑连接"))
                    .font(.system(size: 11))
                    .foregroundStyle(DSTheme.textSecondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(links, id: \.0.id) { link, peer in
                        PracticeRoomBadgeFlowLayout(horizontalSpacing: 6, verticalSpacing: 4) {
                            Text(peer.name)
                                .font(.system(size: 11, weight: .medium))
                                .padding(.vertical, 3)
                            if snapshot.isSimulatedPreview, let onToggleSimulatedTransport {
                                ForEach([RoomPeerTransportKind.ethernet, .wifi, .bluetooth], id: \.self) { kind in
                                    let found = link.transports.first { $0.kind == kind }
                                    Button {
                                        onToggleSimulatedTransport(link.id, kind)
                                    } label: {
                                        HStack(spacing: 3) {
                                            RoomTransportGlyphView(
                                                kind: glyphKind(for: kind),
                                                slashed: found?.status != .connected,
                                                size: 11
                                            )
                                            Text(kind.localizedLabel)
                                                .font(.system(size: 10, weight: .medium))
                                        }
                                        .foregroundStyle(found?.status == .connected ? DSTheme.accent : (found?.status == .interrupted ? DSTheme.danger : DSTheme.textSecondary))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .background(
                                            found?.status == .connected ? DSTheme.accentDim : DSTheme.button,
                                            in: RoundedRectangle(cornerRadius: 5)
                                        )
                                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DSTheme.line))
                                    }
                                    .buttonStyle(.plain)
                                }
                                if link.isStale {
                                    DSBadge(text: tr("数据已过期"), color: DSTheme.warning, symbol: "clock.badge.exclamationmark")
                                }
                            } else {
                                ForEach(Array(link.transports.enumerated()), id: \.offset) { _, trItem in
                                    HStack(spacing: 4) {
                                        RoomTransportGlyphView(
                                            kind: glyphKind(for: trItem.kind),
                                            slashed: trItem.status == .interrupted,
                                            size: 11
                                        )
                                        Text("\(trItem.kind.localizedLabel) · \(trItem.localizedStatusLabel)")
                                            .font(.system(size: 11, weight: .medium))
                                    }
                                    .foregroundStyle(transportColor(trItem.status))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(transportColor(trItem.status).opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
                                }
                                if link.isStale {
                                    DSBadge(text: tr("数据已过期"), color: DSTheme.warning, symbol: "clock.badge.exclamationmark")
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func stationInspectorColumn(_ member: RoomTopologyMember) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(tr("站位操作"))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(DSTheme.textSecondary)
            HStack(spacing: 8) {
                DSSelectControl<Int>(
                    title: tr("%@ 联盟站位", member.name),
                    selection: Binding(
                        get: { member.station.map { Int($0.rawValue) } ?? -1 },
                        set: { raw in
                            let station = raw < 0 ? nil : AllianceStation(rawValue: UInt8(raw))
                            assign(memberID: member.id, station: station)
                        }
                    ),
                    options: stationSelectOptions(for: member)
                )
                .frame(minWidth: 150, maxWidth: 210)

                if snapshot.canUnassignStations, member.station != nil {
                    Button(tr("移回未分配")) {
                        assign(memberID: member.id, station: nil)
                    }
                    .buttonStyle(DSActionStyle())
                }

                if snapshot.canKickMembers, !member.isHost, let onKickMember {
                    Button(tr("移出")) {
                        onKickMember(member.id)
                        selectedMemberID = nil
                    }
                    .buttonStyle(DSActionStyle(color: DSTheme.danger))
                }
            }
        }
    }

    private func stationSelectOptions(for member: RoomTopologyMember) -> [DSSelectOption<Int>] {
        var opts: [DSSelectOption<Int>] = []
        if snapshot.canUnassignStations || member.station == nil {
            opts.append(DSSelectOption(value: -1, label: tr("未分配"), isEnabled: snapshot.canUnassignStations))
        }
        for station in AllianceStation.allCases {
            if let owner = snapshot.members.first(where: { $0.id != member.id && $0.station == station }) {
                opts.append(DSSelectOption(
                    value: Int(station.rawValue),
                    label: tr("%@ · 已由 %@ 使用", stationShortLabel(station), owner.name),
                    isEnabled: false
                ))
            } else {
                opts.append(DSSelectOption(value: Int(station.rawValue), label: stationShortLabel(station)))
            }
        }
        return opts
    }

    // MARK: - Compact Legend

    private var legendView: some View {
        let singleRowMinWidth: CGFloat = LanguageManager.shared.currentEffective == .english ? 980 : 760
        return Group {
            if measuredWidth >= singleRowMinWidth {
                HStack(spacing: 12) {
                    legendLinkItems
                    Divider().frame(height: 12)
                    legendRobotItems
                    Divider().frame(height: 12)
                    Text(tr("房间在线不等同于机器人已连接"))
                        .font(.system(size: 11))
                        .foregroundStyle(DSTheme.textSecondary)
                }
            } else if measuredWidth >= 680 {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        legendLinkItems
                        Divider().frame(height: 12)
                        legendRobotItems
                    }
                    Text(tr("房间在线不等同于机器人已连接"))
                        .font(.system(size: 11))
                        .foregroundStyle(DSTheme.textSecondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    legendLinkItems
                    legendRobotItems
                    Text(tr("房间在线不等同于机器人已连接"))
                        .font(.system(size: 11))
                        .foregroundStyle(DSTheme.textSecondary)
                }
            }
        }
    }

    private var legendLinkItems: some View {
        HStack(spacing: 10) {
            legendChip(kind: .ethernet, label: tr("以太网"), color: DSTheme.textSecondary)
            legendChip(kind: .wifi, label: "Wi-Fi", color: DSTheme.textSecondary)
            legendChip(kind: .bluetooth, label: tr("蓝牙"), color: DSTheme.textSecondary)
            legendChip(kind: .ethernet, slashed: true, label: tr("已中断"), color: DSTheme.danger)
        }
    }

    private var legendRobotItems: some View {
        HStack(spacing: 10) {
            robotLegendChip(label: tr("正常连接"), color: DSTheme.success)
            robotLegendChip(label: tr("连接中"), color: DSTheme.warning)
            robotLegendChip(label: tr("连接中断"), color: DSTheme.danger)
            robotLegendChip(label: "\(tr("未连接")) / \(tr("未知"))", color: DSTheme.textSecondary)
        }
    }

    private func legendChip(kind: RoomGlyphTransportKind, slashed: Bool = false, label: String, color: Color) -> some View {
        HStack(spacing: 4) {
            RoomTransportGlyphView(kind: kind, slashed: slashed, size: 11)
            Text(label).font(.system(size: 11))
        }
        .foregroundStyle(color)
    }

    private func robotLegendChip(label: String, color: Color) -> some View {
        HStack(spacing: 4) {
            RoomRobotGlyphView(size: 11)
            Text(label).font(.system(size: 11))
        }
        .foregroundStyle(DSTheme.accessibleForeground(for: color))
    }

    // MARK: - Helpers

    private var compactLocalBadgeText: String {
        LanguageManager.shared.currentEffective == .english ? "Local" : tr("本机")
    }

    private func assign(memberID: String, station: AllianceStation?) {
        onAssignStation?(memberID, station)
        selectedMemberID = nil
    }

    private func stationShortLabel(_ station: AllianceStation) -> String {
        "\(station.isRed ? tr("红") : tr("蓝")) \(station.number)"
    }

    private func glyphKind(for kind: RoomPeerTransportKind) -> RoomGlyphTransportKind {
        switch kind {
        case .ethernet: return .ethernet
        case .wifi: return .wifi
        case .bluetooth: return .bluetooth
        case .lan: return .lan
        }
    }

    private func robotGlyphKind(for member: RoomTopologyMember) -> RoomGlyphTransportKind {
        if member.robotState == .disconnected { return .none }
        if member.robotState == .unknown { return .unknown }
        switch member.robotMedium {
        case .ethernet: return .ethernet
        case .wifi: return .wifi
        case .none: return .none
        case .unknown: return .unknown
        }
    }

    private func transportColor(_ status: RoomPeerTransportStatus) -> Color {
        switch status {
        case .connected: return DSTheme.accent
        case .degraded: return DSTheme.warning
        case .interrupted: return DSTheme.danger
        }
    }

    private func robotStateColor(_ state: RoomRobotConnectionState) -> Color {
        switch state {
        case .connected: return DSTheme.success
        case .connecting: return DSTheme.warning
        case .interrupted: return DSTheme.danger
        case .disconnected, .unknown: return DSTheme.textSecondary
        }
    }

    private func robotLineStyle(for state: RoomRobotConnectionState) -> (color: Color, dash: [CGFloat]) {
        switch state {
        case .connected: return (DSTheme.success, [4, 3])
        case .connecting: return (DSTheme.warning, [3, 3])
        case .interrupted: return (DSTheme.danger, [3, 4])
        case .disconnected: return (DSTheme.textSecondary.opacity(0.42), [4, 3])
        case .unknown: return (DSTheme.textSecondary.opacity(0.45), [2, 4])
        }
    }
}
