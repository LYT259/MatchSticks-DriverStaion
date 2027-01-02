import SwiftUI
import AppKit
import DSCore

struct PracticePreparationTimeControl: View {
    @Bindable var model: DSModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(tr("准备时间"))
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Text(tr("%d 秒", Int(model.practiceStartDelay)))
                    .font(.system(size: 12).monospacedDigit())
            }
            Slider(value: $model.practiceStartDelay, in: 0...30, step: 1)
                .accessibilityLabel(tr("准备时间"))
                .controlSize(.small)
        }
    }
}

extension DSModel {
    func applyPracticeTimelineConfiguration(_ configuration: PracticeTimingConfiguration) {
        practiceStartDelay = configuration.startDelay
        practiceAutoTime = configuration.autoTime
        practiceDelayTime = configuration.delayTime
        practiceTeleopTime = configuration.teleopTime
        practiceTransitionShiftTime = configuration.transitionShift
        practiceAllianceShiftTime = configuration.allianceShift
        practiceEndgameTime = configuration.endgame
    }


    /// 时间线与时长卡共用同一份练习时序配置，拖动分隔线即时反映到比例轨道。
    var practiceTimingConfiguration: PracticeTimingConfiguration {
        PracticeTimingConfiguration(
            seasonYear: practiceSeasonYear,
            startDelay: practiceStartDelay,
            autoTime: practiceAutoTime,
            delayTime: practiceDelayTime,
            teleopTime: practiceTeleopTime,
            transitionShift: practiceTransitionShiftTime,
            allianceShift: practiceAllianceShiftTime,
            endgame: practiceEndgameTime
        )
    }
}

extension PracticeTimingConfiguration {
    /// Practice Match 时长卡取值：Autonomous 原始时长 + Teleop 总时长（随分隔线拖动即时变化）。
    var durationCardValues: (auto: TimeInterval, teleop: TimeInterval) {
        (autoTime, teleopTotal)
    }
}

/// m:ss 时钟格式（时长卡与时间线共用；纯函数便于值级测试）。
func practiceClock(_ seconds: TimeInterval) -> String {
    let value = Int(seconds.rounded())
    return String(format: "%d:%02d", value / 60, value % 60)
}

struct PracticeTimelineClockLabel: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case segment
        case boundaryStart
        case boundaryEnd
    }

    let id: String
    let kind: Kind
    let x: Double
    let width: Double
    let startText: String
    let endText: String?
}

/// 窄段时钟隐藏与防碰撞布局（与 Tauri `visibleTimelineClocks` 保持 1:1 对齐）：
/// - 小于 `segmentMinimumWidth`（42pt）的区段隐藏开始/结束堆叠时钟，避免 2s/3s 窄段文字压扁；
/// - 始终保留起点 `0:00` 与非碰撞边界/总时长标注，完整区段时刻同时通过悬停提示展示。
enum PracticeTimelineClockLayout {
    static let segmentMinimumWidth: Double = 42.0
    static let labelFootprintWidth: Double = 24.0
    static let minimumGap: Double = 4.0

    static func labels(for layout: PracticeTimeline.Layout) -> [PracticeTimelineClockLabel] {
        guard !layout.items.isEmpty, layout.totalWidth > 0 else { return [] }
        let items = layout.items
        let totalWidth = layout.totalWidth
        let first = items[0]
        let last = items[items.count - 1]
        let firstShowsSegment = first.width >= segmentMinimumWidth
        let lastShowsSegment = items.count > 1 ? (last.width >= segmentMinimumWidth) : firstShowsSegment
        let needsTrailingAnchor = !lastShowsSegment && totalWidth >= labelFootprintWidth * 2 + minimumGap
        let rightLimit = needsTrailingAnchor ? (totalWidth - labelFootprintWidth - minimumGap) : totalWidth

        var result: [PracticeTimelineClockLabel] = []
        var lastRight = -Double.infinity
        var emittedLast = false

        if !firstShowsSegment {
            result.append(PracticeTimelineClockLabel(
                id: "boundary-start",
                kind: .boundaryStart,
                x: 0,
                width: labelFootprintWidth,
                startText: practiceClock(first.segment.start),
                endText: nil
            ))
            lastRight = labelFootprintWidth
        }

        for (index, item) in items.enumerated() {
            guard item.width >= segmentMinimumWidth else { continue }
            let center = item.x + item.width / 2
            let left = center - labelFootprintWidth / 2
            let right = center + labelFootprintWidth / 2
            if left < lastRight + minimumGap { continue }
            if needsTrailingAnchor && right > rightLimit { continue }
            result.append(PracticeTimelineClockLabel(
                id: item.segment.kind.rawValue,
                kind: .segment,
                x: item.x,
                width: item.width,
                startText: practiceClock(item.segment.start),
                endText: practiceClock(item.segment.end)
            ))
            lastRight = right
            if index == items.count - 1 {
                emittedLast = true
            }
        }

        if needsTrailingAnchor || (!emittedLast && lastRight + minimumGap + labelFootprintWidth <= totalWidth) {
            result.append(PracticeTimelineClockLabel(
                id: "boundary-end",
                kind: .boundaryEnd,
                x: max(0, totalWidth - labelFootprintWidth),
                width: labelFootprintWidth,
                startText: practiceClock(last.segment.end),
                endText: nil
            ))
        }

        return result
    }
}

private struct PracticeTimelineDragSession {
    let boundary: PracticeTimeline.TimingBoundary
    let initial: PracticeTimingConfiguration
    var current: PracticeTimingConfiguration
    let startX: CGFloat
}

/// 真实比例比赛时间线：拖动相邻阶段的分隔线调整时长，松开后一次性写回模型。
/// 「应用官方时序」不在这里，在面板标题行右端（OperationView.matchTimelinePanel）。
struct PracticeMatchTimeline: View {
    let model: DSModel
    @State private var dragSession: PracticeTimelineDragSession?
    @State private var hoveredBoundaryID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 准备时间滑杆靠左（最宽 420），总时长靠右。
            HStack(alignment: .center, spacing: 16) {
                PracticePreparationTimeControl(model: model)
                    .frame(maxWidth: 420)
                Spacer(minLength: 0)
                Text(practiceClock(configuration.totalDuration))
                    .font(.system(size: 20, weight: .semibold).monospacedDigit())
            }
            GeometryReader { geometry in
                let layout = PracticeTimeline.layout(for: configuration,
                                                     totalWidth: geometry.size.width)
                VStack(spacing: 6) {
                    timelineTrack(layout)
                    timelineClocks(layout)
                }
                .frame(width: CGFloat(layout.totalWidth), alignment: .leading)
                .frame(maxHeight: .infinity, alignment: .top)
            }
            .frame(height: 100)
        }
    }

    private func timelineTrack(_ layout: PracticeTimeline.Layout) -> some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8)
                .fill(DSTheme.segmentTrack)
            ForEach(layout.items) { item in
                let presentation = presentation(for: item.segment.kind)
                ZStack {
                    Rectangle().fill(presentation.color)
                    VStack(spacing: 2) {
                        if item.segment.duration <= 3 {
                            Text(tr("%d 秒", Int(item.segment.duration)))
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                        } else {
                            Text(presentation.title)
                                .font(.system(size: 10, weight: .semibold))
                                .lineLimit(2)
                                .minimumScaleFactor(0.5)
                            Text(tr("%d 秒", Int(item.segment.duration)))
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .lineLimit(2)
                                .minimumScaleFactor(0.5)
                        }
                    }
                    .foregroundStyle(presentation.textColor)
                    .padding(.horizontal, 2)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                }
                .frame(width: CGFloat(item.width), height: 64)
                .clipped()
                .offset(x: CGFloat(item.x))
                .help("\(presentation.title) \(tr("%d 秒", Int(item.segment.duration))) (\(practiceClock(item.segment.start))–\(practiceClock(item.segment.end)))")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(presentation.title) \(tr("%d 秒", Int(item.segment.duration)))")
                .accessibilityValue("\(practiceClock(item.segment.start))–\(practiceClock(item.segment.end))")
            }
            ForEach(PracticeTimeline.editingBoundaries(for: configuration)) { boundary in
                dividerHandle(boundary, layout: layout)
            }
        }
        .frame(width: CGFloat(layout.totalWidth), height: 64, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// 窄段（< 42pt）隐藏中间堆叠时刻以防挤压不可读；始终保留 0:00、非碰撞边界时刻与总时长，完整时刻见段悬停提示。
    private func timelineClocks(_ layout: PracticeTimeline.Layout) -> some View {
        let labels = PracticeTimelineClockLayout.labels(for: layout)
        return ZStack(alignment: .topLeading) {
            ForEach(labels) { label in
                Group {
                    if let endText = label.endText {
                        VStack(spacing: 0) {
                            Text(label.startText)
                            Text(endText)
                        }
                        .frame(width: CGFloat(label.width), alignment: .center)
                        .offset(x: CGFloat(label.x))
                    } else if label.kind == .boundaryEnd {
                        Text(label.startText)
                            .frame(width: CGFloat(layout.totalWidth), alignment: .trailing)
                    } else {
                        Text(label.startText)
                            .frame(width: CGFloat(layout.totalWidth), alignment: .leading)
                    }
                }
                .font(.system(size: 9).monospacedDigit())
                .foregroundStyle(DSTheme.textSecondary)
                .lineLimit(1)
            }
        }
        .frame(width: CGFloat(layout.totalWidth), height: 24, alignment: .topLeading)
    }

    private func dividerHandle(_ boundary: PracticeTimeline.TimingBoundary,
                               layout: PracticeTimeline.Layout) -> some View {
        let handleWidth: Double = 14
        let rawX = layout.totalDuration > 0
            ? boundary.offset / layout.totalDuration * layout.totalWidth : 0
        let x = min(max(rawX, 0), layout.totalWidth)
        let offsetX = min(max(x - handleWidth / 2, 0), max(0, layout.totalWidth - handleWidth))
        let active = hoveredBoundaryID == boundary.id || dragSession?.boundary.id == boundary.id
        let values = boundaryValues(boundary)
        return ZStack {
            Rectangle()
                .fill(active ? DSTheme.textPrimary.opacity(0.65) : DSTheme.textSecondary.opacity(0.35))
                .frame(width: 1, height: 64)
                .offset(x: CGFloat(x - offsetX - handleWidth / 2))
            if active {
                Capsule()
                    .fill(DSTheme.card)
                    .frame(width: 8, height: 24)
                    .overlay(Capsule().stroke(DSTheme.textSecondary, lineWidth: 0.7))
            }
        }
        .frame(width: handleWidth, height: 64)
        .contentShape(Rectangle())
        .offset(x: offsetX)
        .onHover { inside in
            if inside {
                hoveredBoundaryID = boundary.id
                NSCursor.resizeLeftRight.push()
            } else {
                if hoveredBoundaryID == boundary.id { hoveredBoundaryID = nil }
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in updateDrag(boundary, value: value, layout: layout) }
                .onEnded { _ in finishDrag() }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("拖动调整 %@ 与 %@ 的时长",
                               presentation(for: boundary.left).title,
                               presentation(for: boundary.right).title))
        .accessibilityValue("\(tr("%d 秒", Int(values.left))) / \(tr("%d 秒", Int(values.right)))")
        .accessibilityHint(tr("左右拖动，松开后保存"))
        .accessibilityAdjustableAction { adjustment in
            switch adjustment {
            case .increment: adjust(boundary, deltaSeconds: 1)
            case .decrement: adjust(boundary, deltaSeconds: -1)
            @unknown default: break
            }
        }
       }

    private func updateDrag(_ boundary: PracticeTimeline.TimingBoundary,
                            value: DragGesture.Value,
                            layout: PracticeTimeline.Layout) {
        var session = dragSession ?? PracticeTimelineDragSession(
            boundary: boundary, initial: configuration, current: configuration,
            startX: value.startLocation.x)
        let secondsPerPoint = layout.totalWidth > 0 ? layout.totalDuration / layout.totalWidth : 0
        session.current = PracticeTimeline.configuration(
            session.initial, dragging: boundary,
            deltaSeconds: (value.location.x - session.startX) * secondsPerPoint)
        dragSession = session
    }

    private func finishDrag() {
        guard let session = dragSession else { return }
        model.applyPracticeTimelineConfiguration(session.current)
        dragSession = nil
        hoveredBoundaryID = nil
    }

    private func adjust(_ boundary: PracticeTimeline.TimingBoundary, deltaSeconds: TimeInterval) {
        let updated = PracticeTimeline.configuration(configuration, dragging: boundary,
                                                     deltaSeconds: deltaSeconds)
        model.applyPracticeTimelineConfiguration(updated)
        dragSession = nil
    }

    private func boundaryValues(_ boundary: PracticeTimeline.TimingBoundary) -> (left: TimeInterval, right: TimeInterval) {
        switch (boundary.left, boundary.right) {
        case (.startDelay, .autonomous): return (configuration.startDelay, configuration.autoTime)
        case (.autonomous, .autoToTeleop): return (configuration.autoTime, configuration.delayTime)
        case (.autoToTeleop, .transitionShift): return (configuration.delayTime, configuration.transitionShift)
        case (.autoToTeleop, .teleoperated): return (configuration.delayTime, configuration.teleopTime)
        case (.transitionShift, .allianceShift1): return (configuration.transitionShift, configuration.allianceShift)
        case (.allianceShift4, .endgame): return (configuration.allianceShift, configuration.endgame)
        default: return (0, 0)
        }
    }

    private func presentation(for kind: PracticeTimeline.SegmentKind) -> (title: String, color: Color, textColor: Color) {
        switch kind {
        case .startDelay: return (tr("开始前等待"), .matchNeutral, .matchDarkText)
        case .autonomous: return (tr("自动阶段"), .matchNavy, .white)
        case .autoToTeleop: return (tr("过渡"), .matchNeutral, .matchDarkText)
        case .transitionShift: return ("Transition Shift", .matchYellow, .matchDarkText)
        case .allianceShift1: return ("Shift 1", .matchBlue, .white)
        case .allianceShift2: return ("Shift 2", .matchRed, .white)
        case .allianceShift3: return ("Shift 3", .matchBlue, .white)
        case .allianceShift4: return ("Shift 4", .matchRed, .white)
        case .endgame: return ("Endgame", .matchYellow, .matchDarkText)
        case .teleoperated: return (tr("遥控阶段"), .matchBlue, .white)
        }
    }

    private var configuration: PracticeTimingConfiguration {
        dragSession?.current ?? model.practiceTimingConfiguration
    }
}

/// Practice Match 标题下的两张时长卡：Autonomous 与 Teleop 各多少秒（不显示 Transition Shift 摘要卡）。
struct PracticeDurationCards: View {
    let model: DSModel

    var body: some View {
        let values = model.practiceTimingConfiguration.durationCardValues
        return HStack(spacing: 12) {
            durationCard(tr("自动阶段"), value: values.auto,
                         background: .matchNavy, foreground: .white)
            durationCard(tr("遥控阶段"), value: values.teleop,
                         background: .matchBlue, foreground: .white)
        }
        .frame(maxWidth: .infinity)
    }

    private func durationCard(_ title: String, value: TimeInterval,
                              background: Color, foreground: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(2)
                .minimumScaleFactor(0.75)
                .fixedSize(horizontal: false, vertical: true)
            Text(practiceClock(value))
                .font(.system(size: 20, weight: .semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 74, alignment: .leading)
        .background(background, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

private extension Color {
    static let matchNavy = Color(red: 0x13 / 255, green: 0x1F / 255, blue: 0x25 / 255)
    static let matchRed = Color(red: 0xC8 / 255, green: 0x16 / 255, blue: 0x23 / 255)
    static let matchBlue = Color(red: 0x00 / 255, green: 0x7B / 255, blue: 0xC0 / 255)
    static let matchYellow = Color(red: 0xF2 / 255, green: 0xD1 / 255, blue: 0x4B / 255)
    static let matchNeutral = Color(red: 0xB9 / 255, green: 0xBE / 255, blue: 0xC4 / 255)
    static let matchDarkText = Color(red: 0x13 / 255, green: 0x1F / 255, blue: 0x25 / 255)
}
