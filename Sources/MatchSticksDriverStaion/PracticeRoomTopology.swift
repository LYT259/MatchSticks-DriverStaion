import CoreGraphics
import DSCore
import Foundation

// MARK: - Protocol-Agnostic Topology Presentation Model (Red Book §2.5)
//
// Designed cleanly for future real protocol integration: once multi-link / OS / robot-link
// room fields land in DSCore, live room state maps directly into `RoomTopologySnapshot`.
// Current SwiftUI Practice Room uses explicitly marked simulated snapshots only.

enum RoomComputerPlatform: String, CaseIterable, Equatable, Sendable {
    case macOS
    case windows10
    case windows11
    case ubuntu
    case linuxOther
    case unknown

    var shortLabel: String {
        switch self {
        case .macOS: return "macOS"
        case .windows10: return "Win 10"
        case .windows11: return "Win 11"
        case .ubuntu: return "Ubuntu"
        case .linuxOther: return "Linux"
        case .unknown: return tr("未知系统")
        }
    }

    var fullLabel: String {
        switch self {
        case .macOS: return "macOS"
        case .windows10: return "Windows 10"
        case .windows11: return "Windows 11"
        case .ubuntu: return "Ubuntu"
        case .linuxOther: return "Linux"
        case .unknown: return tr("未知系统")
        }
    }
}

enum RoomRobotConnectionState: String, CaseIterable, Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    case interrupted
    case unknown

    var localizedLabel: String {
        switch self {
        case .disconnected: return tr("未连接")
        case .connecting: return tr("连接中")
        case .connected: return tr("正常连接")
        case .interrupted: return tr("连接中断")
        case .unknown: return tr("未知")
        }
    }
}

enum RoomRobotLinkMedium: String, CaseIterable, Equatable, Sendable {
    case ethernet
    case wifi
    case none
    case unknown

    var localizedLabel: String {
        switch self {
        case .ethernet: return tr("以太网")
        case .wifi: return "Wi-Fi"
        case .none: return tr("无链路")
        case .unknown: return tr("未知")
        }
    }
}

enum RoomPeerTransportKind: String, CaseIterable, Equatable, Sendable {
    case ethernet
    case wifi
    case bluetooth
    case lan

    var sortOrder: Int {
        switch self {
        case .ethernet: return 0
        case .wifi: return 1
        case .bluetooth: return 2
        case .lan: return 3
        }
    }

    var localizedLabel: String {
        switch self {
        case .ethernet: return tr("以太网")
        case .wifi: return "Wi-Fi"
        case .bluetooth: return tr("蓝牙")
        case .lan: return tr("局域网")
        }
    }
}

enum RoomPeerTransportStatus: String, CaseIterable, Equatable, Sendable {
    case connected
    case degraded
    case interrupted

    var localizedLabel: String {
        switch self {
        case .connected: return tr("正常")
        case .degraded: return tr("波动/重连中")
        case .interrupted: return tr("已中断")
        }
    }
}

struct RoomPeerTransport: Equatable, Hashable, Sendable {
    var kind: RoomPeerTransportKind
    var status: RoomPeerTransportStatus
}

struct RoomTopologyPeerLink: Identifiable, Equatable, Sendable {
    let id: String
    let fromID: String
    let toID: String
    var transports: [RoomPeerTransport]

    var overallStatus: RoomPeerTransportStatus {
        if transports.contains(where: { $0.status == .connected }) { return .connected }
        if transports.contains(where: { $0.status == .degraded }) { return .degraded }
        return .interrupted
    }
}

struct RoomTopologyMember: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var isHost: Bool
    var isLocal: Bool
    var isSimulated: Bool
    var platform: RoomComputerPlatform
    /// `nil` = unassigned (arranged along the dashed circle).
    var station: AllianceStation?
    var isReady: Bool
    var roomConnected: Bool
    var robotState: RoomRobotConnectionState
    var robotMedium: RoomRobotLinkMedium
    var robotLabel: String?
}

struct RoomTopologySnapshot: Equatable, Sendable {
    var isSimulatedPreview: Bool
    var roomCode: String
    var localMemberID: String?
    var viewerIsHost: Bool
    var canAssignStations: Bool
    var canUnassignStations: Bool
    var canKickMembers: Bool
    var members: [RoomTopologyMember]
    var peerLinks: [RoomTopologyPeerLink]
}

// MARK: - Deterministic Non-Overlapping Layout Engine

struct RoomTopologySlotPlacement: Identifiable, Equatable, Sendable {
    let station: AllianceStation
    let rect: CGRect
    let center: CGPoint
    let occupantID: String?
    var id: AllianceStation { station }
}

struct RoomTopologyComputerPlacement: Identifiable, Equatable, Sendable {
    let member: RoomTopologyMember
    let rect: CGRect
    let center: CGPoint
    let robotRect: CGRect
    let robotCenter: CGPoint
    let robotLineStart: CGPoint
    let robotLineEnd: CGPoint
    let robotBadgeCenter: CGPoint
    var id: String { member.id }
}

struct RoomTopologyPeerLinkPlacement: Identifiable, Equatable, Sendable {
    let link: RoomTopologyPeerLink
    let from: CGPoint
    let to: CGPoint
    let control: CGPoint
    var badgeRect: CGRect
    var badgeCenter: CGPoint
    let overallStatus: RoomPeerTransportStatus
    var id: String { link.id }
}

enum RoomTopologyLayoutMode: String, Equatable, Sendable {
    case wide
    case narrow
}

struct RoomTopologyLayout: Equatable, Sendable {
    let mode: RoomTopologyLayoutMode
    let width: CGFloat
    let height: CGFloat
    let circleCenter: CGPoint
    let circleRadius: CGFloat
    let redAllianceRect: CGRect
    let blueAllianceRect: CGRect
    let slots: [RoomTopologySlotPlacement]
    let computers: [RoomTopologyComputerPlacement]
    let peerLinks: [RoomTopologyPeerLinkPlacement]

    static func rectsOverlap(_ a: CGRect, _ b: CGRect, padding: CGFloat = 0) -> Bool {
        a.minX - padding < b.maxX &&
        a.maxX + padding > b.minX &&
        a.minY - padding < b.maxY &&
        a.maxY + padding > b.minY
    }

    static func compute(snapshot: RoomTopologySnapshot, width containerWidth: CGFloat) -> RoomTopologyLayout {
        let safeWidth = max(440, containerWidth.rounded())
        let mode: RoomTopologyLayoutMode = safeWidth >= 700 ? .wide : .narrow

        // Deterministic sort for unassigned ring: host first (12 o'clock) so star chords never cross.
        let unassigned = snapshot.members
            .filter { $0.station == nil }
            .sorted { lhs, rhs in
                if lhs.isHost != rhs.isHost { return lhs.isHost }
                return lhs.id < rhs.id
            }

        var assignedByStation: [AllianceStation: RoomTopologyMember] = [:]
        for member in snapshot.members {
            if let station = member.station, assignedByStation[station] == nil {
                assignedByStation[station] = member
            }
        }

        let robotW: CGFloat = mode == .wide ? (safeWidth >= 820 ? 54 : 50) : 50
        let robotH: CGFloat = 26

        let width = safeWidth
        let height: CGFloat
        let circleCenter: CGPoint
        var circleRadius: CGFloat
        let redAllianceRect: CGRect
        let blueAllianceRect: CGRect
        let circleNodeW: CGFloat
        let circleNodeH: CGFloat
        let slotNodeW: CGFloat
        let slotNodeH: CGFloat
        let outerRobotGap: CGFloat

        if mode == .wide {
            let compactWide = safeWidth < 810
            let outerPad: CGFloat = compactWide ? 6 : 8
            outerRobotGap = compactWide ? 28 : 34
            let allianceW: CGFloat = compactWide ? 116 : (safeWidth >= 1020 ? 144 : 128)
            let allianceH: CGFloat = 356
            height = 468
            let allianceTop = ((height - allianceH) / 2).rounded()

            let redX = outerPad + robotW + outerRobotGap
            let blueX = width - outerPad - robotW - outerRobotGap - allianceW
            redAllianceRect = CGRect(x: redX, y: allianceTop, width: allianceW, height: allianceH)
            blueAllianceRect = CGRect(x: blueX, y: allianceTop, width: allianceW, height: allianceH)

            let centerLeft = redAllianceRect.maxX
            let centerRight = blueAllianceRect.minX
            let centerW = centerRight - centerLeft

            circleCenter = CGPoint(x: ((centerLeft + centerRight) / 2).rounded(), y: (height / 2).rounded())
            circleNodeW = compactWide ? 96 : (safeWidth >= 1020 ? 122 : 108)
            circleNodeH = 48
            slotNodeW = allianceW - 12
            slotNodeH = 62

            let maxRByWidth = floor((centerW / 2 - circleNodeW / 2 - 12) / 0.87)
            let minRFor6 = ceil((circleNodeH + 6) / 0.5)
            circleRadius = clamp(min(maxRByWidth, safeWidth >= 1020 ? 124 : 110), min: min(minRFor6, 102), max: 124)
            if centerW >= 360 {
                circleRadius = clamp(min(maxRByWidth, safeWidth >= 1020 ? 124 : 110), min: minRFor6, max: 124)
            }
        } else {
            let outerPad: CGFloat = 8
            outerRobotGap = 28
            circleNodeW = safeWidth >= 520 ? 104 : 96
            circleNodeH = 46
            circleRadius = clamp(floor((safeWidth - 150) / 3.3), min: 102, max: 114)
            let topBandHeight = max(418, (circleRadius * 2 + robotH * 2 + 132).rounded())
            circleCenter = CGPoint(x: (safeWidth / 2).rounded(), y: (topBandHeight / 2).rounded())

            let columnGap: CGFloat = 12
            let halfW = floor((safeWidth - outerPad * 2 - columnGap) / 2)
            let allianceW = max(114, halfW - robotW - outerRobotGap)
            let allianceH: CGFloat = 316
            let allianceTop = topBandHeight + 14

            redAllianceRect = CGRect(x: outerPad + robotW + outerRobotGap, y: allianceTop, width: allianceW, height: allianceH)
            blueAllianceRect = CGRect(x: safeWidth - outerPad - robotW - outerRobotGap - allianceW, y: allianceTop, width: allianceW, height: allianceH)
            slotNodeW = allianceW - 10
            slotNodeH = 56
            height = allianceTop + allianceH + 14
        }

        // Build 6 alliance slots (Red 1-3, Blue 1-3).
        var slots: [RoomTopologySlotPlacement] = []
        let buildSlots: ([AllianceStation], CGRect) -> Void = { stations, rect in
            let headerH: CGFloat = 34
            let padX: CGFloat = 7
            let padBottom: CGFloat = 10
            let slotGap: CGFloat = 10
            let innerH = rect.height - headerH - padBottom
            let slotH = floor((innerH - slotGap * 2) / 3)
            let slotW = rect.width - padX * 2
            for (index, station) in stations.enumerated() {
                let sx = rect.minX + padX
                let sy = rect.minY + headerH + CGFloat(index) * (slotH + slotGap)
                let slotRect = CGRect(x: sx, y: sy, width: slotW, height: slotH)
                slots.append(RoomTopologySlotPlacement(
                    station: station,
                    rect: slotRect,
                    center: CGPoint(x: slotRect.midX, y: slotRect.midY),
                    occupantID: assignedByStation[station]?.id
                ))
            }
        }
        buildSlots([.red1, .red2, .red3], redAllianceRect)
        buildSlots([.blue1, .blue2, .blue3], blueAllianceRect)

        let slotByStation = Dictionary(uniqueKeysWithValues: slots.map { ($0.station, $0) })
        var computers: [RoomTopologyComputerPlacement] = []
        var computerByID: [String: RoomTopologyComputerPlacement] = [:]

        // 1) Unassigned computers around the dashed circle, robots strictly outside the circle.
        let angles = unassignedAngles(count: unassigned.count)
        let centerZoneMinX = mode == .wide ? redAllianceRect.maxX + 10 : 8
        let centerZoneMaxX = mode == .wide ? blueAllianceRect.minX - 10 : width - 8

        for (idx, member) in unassigned.enumerated() {
            let angle = angles[idx]
            let cosA = cos(angle)
            let sinA = sin(angle)
            let cx = (circleCenter.x + circleRadius * cosA).rounded()
            let cy = (circleCenter.y + circleRadius * sinA).rounded()
            let rect = CGRect(
                x: (cx - circleNodeW / 2).rounded(),
                y: (cy - circleNodeH / 2).rounded(),
                width: circleNodeW,
                height: circleNodeH
            )

            var rx: CGFloat
            var ry: CGFloat
            let radialDist = circleRadius + (abs(cosA) < 0.2 ? 76 : 86)
            if abs(cosA) < 0.15 {
                rx = cx
                let signY: CGFloat = sinA >= 0 ? 1 : -1
                ry = clamp(
                    circleCenter.y + signY * (circleRadius + circleNodeH / 2 + 34 + robotH / 2),
                    min: 12 + robotH / 2,
                    max: height - 12 - robotH / 2
                ).rounded()
            } else if abs(sinA) < 0.15 {
                let signX: CGFloat = cosA >= 0 ? 1 : -1
                rx = clamp(
                    circleCenter.x + signX * (circleRadius + circleNodeW / 2 + 36 + robotW / 2),
                    min: centerZoneMinX + robotW / 2,
                    max: centerZoneMaxX - robotW / 2
                ).rounded()
                ry = cy
            } else {
                let signX: CGFloat = cosA >= 0 ? 1 : -1
                let signY: CGFloat = sinA >= 0 ? 1 : -1
                let desiredRx = circleCenter.x + cosA * radialDist
                let clampedRx = clamp(desiredRx, min: centerZoneMinX + robotW / 2, max: centerZoneMaxX - robotW / 2)
                let desiredRy = circleCenter.y + sinA * radialDist
                let minClearY = signY < 0
                    ? rect.minY - 16 - robotH / 2
                    : rect.maxY + 16 + robotH / 2
                let fannedRy = signY < 0 ? min(desiredRy, minClearY) : max(desiredRy, minClearY)
                rx = clampedRx.rounded()
                ry = clamp(fannedRy, min: 12 + robotH / 2, max: height - 12 - robotH / 2).rounded()
                let extraOutX = signX > 0
                    ? min(18, centerZoneMaxX - robotW / 2 - rx)
                    : min(18, rx - (centerZoneMinX + robotW / 2))
                if extraOutX > 0 {
                    rx = (rx + signX * extraOutX).rounded()
                }
            }

            let robotRect = CGRect(
                x: (rx - robotW / 2).rounded(),
                y: (ry - robotH / 2).rounded(),
                width: robotW,
                height: robotH
            )
            let robotCenter = CGPoint(x: rx, y: ry)
            let lineStart = borderAnchor(rect: rect, toward: robotCenter)
            let lineEnd = borderAnchor(rect: robotRect, toward: CGPoint(x: cx, y: cy))
            let badgeCenter = CGPoint(
                x: ((lineStart.x + lineEnd.x) / 2).rounded(),
                y: ((lineStart.y + lineEnd.y) / 2).rounded()
            )
            let placement = RoomTopologyComputerPlacement(
                member: member,
                rect: rect,
                center: CGPoint(x: cx, y: cy),
                robotRect: robotRect,
                robotCenter: robotCenter,
                robotLineStart: lineStart,
                robotLineEnd: lineEnd,
                robotBadgeCenter: badgeCenter
            )
            computers.append(placement)
            computerByID[member.id] = placement
        }

        // 2) Assigned computers in Red/Blue slots, robots strictly outside the alliance rectangle.
        for member in snapshot.members {
            guard let station = member.station, let slot = slotByStation[station] else { continue }
            let nodeW = min(slotNodeW, slot.rect.width - 4)
            let nodeH = min(slotNodeH, slot.rect.height - 14)
            let cx = slot.center.x.rounded()
            let cy = (slot.rect.maxY - nodeH / 2 - 4).rounded()
            let rect = CGRect(
                x: (cx - nodeW / 2).rounded(),
                y: (cy - nodeH / 2).rounded(),
                width: nodeW,
                height: nodeH
            )

            let isRed = station.isRed
            let rx = isRed
                ? (redAllianceRect.minX - outerRobotGap - robotW / 2).rounded()
                : (blueAllianceRect.maxX + outerRobotGap + robotW / 2).rounded()
            let ry = cy
            let robotRect = CGRect(
                x: (rx - robotW / 2).rounded(),
                y: (ry - robotH / 2).rounded(),
                width: robotW,
                height: robotH
            )
            let robotCenter = CGPoint(x: rx, y: ry)
            let lineStart = CGPoint(x: isRed ? rect.minX : rect.maxX, y: cy)
            let lineEnd = CGPoint(x: isRed ? robotRect.maxX : robotRect.minX, y: ry)
            let badgeCenter = CGPoint(
                x: ((lineStart.x + lineEnd.x) / 2).rounded(),
                y: ((lineStart.y + lineEnd.y) / 2).rounded()
            )
            let placement = RoomTopologyComputerPlacement(
                member: member,
                rect: rect,
                center: CGPoint(x: cx, y: cy),
                robotRect: robotRect,
                robotCenter: robotCenter,
                robotLineStart: lineStart,
                robotLineEnd: lineEnd,
                robotBadgeCenter: badgeCenter
            )
            computers.append(placement)
            computerByID[member.id] = placement
        }

        // 3) Peer-to-peer links with lane-separated Bézier curves and collision-free badge placement.
        let validLinks = snapshot.peerLinks.filter { link in
            link.fromID != link.toID && computerByID[link.fromID] != nil && computerByID[link.toID] != nil
        }

        var fixedObstacles: [CGRect] = []
        for c in computers {
            fixedObstacles.append(c.rect)
            fixedObstacles.append(c.robotRect)
            fixedObstacles.append(CGRect(x: c.robotBadgeCenter.x - 11, y: c.robotBadgeCenter.y - 11, width: 22, height: 22))
        }

        let crossLinks = validLinks.filter { link in
            guard let a = computerByID[link.fromID]?.member.station,
                  let b = computerByID[link.toID]?.member.station else { return false }
            return a.isRed != b.isRed
        }

        var peerLinks: [RoomTopologyPeerLinkPlacement] = []
        for (idx, link) in validLinks.enumerated() {
            guard let a = computerByID[link.fromID], let b = computerByID[link.toID] else { continue }
            let aStation = a.member.station
            let bStation = b.member.station
            let bothUnassigned = aStation == nil && bStation == nil
            let sameRed = aStation?.isRed == true && bStation?.isRed == true
            let sameBlue = aStation?.isRed == false && bStation?.isRed == false
            let crossArena = aStation != nil && bStation != nil && !sameRed && !sameBlue

            var fromAnchor = borderAnchor(rect: a.rect, toward: b.center)
            var toAnchor = borderAnchor(rect: b.rect, toward: a.center)
            var control = CGPoint(x: (fromAnchor.x + toAnchor.x) / 2, y: (fromAnchor.y + toAnchor.y) / 2)
            var badgeT: CGFloat = 0.5

            if bothUnassigned {
                let midX = (fromAnchor.x + toAnchor.x) / 2
                let midY = (fromAnchor.y + toAnchor.y) / 2
                let dist = hypot(a.center.x - b.center.x, a.center.y - b.center.y)
                let pull: CGFloat = dist < circleRadius * 1.4 ? 0.34 : 0.08
                control = CGPoint(
                    x: (midX + (circleCenter.x - midX) * pull).rounded(),
                    y: (midY + (circleCenter.y - midY) * pull).rounded()
                )
                let deg = atan2(b.center.y - circleCenter.y, b.center.x - circleCenter.x) * 180 / .pi
                if abs(deg - 90) < 20 {
                    badgeT = 0.56
                } else if deg > 0 && deg < 180 {
                    badgeT = 0.60
                } else {
                    badgeT = 0.48
                }
            } else if sameRed || sameBlue {
                let dir: CGFloat = sameRed ? 1 : -1
                fromAnchor = CGPoint(x: sameRed ? a.rect.maxX : a.rect.minX, y: a.center.y)
                toAnchor = CGPoint(x: sameBlue ? b.rect.minX : b.rect.maxX, y: b.center.y)
                let slotSpan = abs((aStation?.number ?? 1) - (bStation?.number ?? 1))
                let bow: CGFloat = mode == .wide ? (slotSpan >= 2 ? 78 : 34) : (slotSpan >= 2 ? 32 : 16)
                control = CGPoint(
                    x: ((fromAnchor.x + toAnchor.x) / 2 + dir * bow).rounded(),
                    y: ((fromAnchor.y + toAnchor.y) / 2).rounded()
                )
                badgeT = 0.5
            } else if crossArena {
                let crossIdx = crossLinks.firstIndex(where: { $0.id == link.id }) ?? 0
                fromAnchor = CGPoint(x: aStation?.isRed == true ? a.rect.maxX : a.rect.minX, y: a.center.y)
                toAnchor = CGPoint(x: bStation?.isRed == true ? b.rect.maxX : b.rect.minX, y: b.center.y)
                let baseMidX = (fromAnchor.x + toAnchor.x) / 2
                let baseMidY = (fromAnchor.y + toAnchor.y) / 2
                let baseLane = (CGFloat(crossIdx) - CGFloat(crossLinks.count - 1) / 2) * 28
                let tryOffsets: [CGFloat] = [baseLane, baseLane + 44, baseLane - 44, baseLane + 86, baseLane - 86, baseLane + 128, baseLane - 128]
                var chosenCtrl = CGPoint(x: baseMidX.rounded(), y: (baseMidY + baseLane).rounded())
                for off in tryOffsets {
                    let cand = CGPoint(x: baseMidX.rounded(), y: clamp(baseMidY + off, min: 24, max: height - 24).rounded())
                    let samples: [CGFloat] = [0.25, 0.38, 0.5, 0.62, 0.75]
                    let hitsComputer = samples.contains { tSample in
                        let p = quadPoint(fromAnchor, cand, toAnchor, t: tSample)
                        let probe = CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)
                        return computers.contains { c in
                            c.member.id != a.member.id && c.member.id != b.member.id && rectsOverlap(probe, c.rect, padding: 4)
                        }
                    }
                    if !hitsComputer {
                        chosenCtrl = cand
                        break
                    }
                }
                control = chosenCtrl
                badgeT = clamp(0.46 + CGFloat(crossIdx % 3) * 0.06, min: 0.36, max: 0.66)
            } else {
                if let aStation {
                    fromAnchor = CGPoint(x: aStation.isRed ? a.rect.maxX : a.rect.minX, y: a.center.y)
                }
                if let bStation {
                    toAnchor = CGPoint(x: bStation.isRed ? b.rect.maxX : b.rect.minX, y: b.center.y)
                }
                let spread = CGFloat((idx % 3) - 1) * 18
                control = CGPoint(
                    x: ((fromAnchor.x + toAnchor.x) / 2).rounded(),
                    y: ((fromAnchor.y + toAnchor.y) / 2 + spread).rounded()
                )
                badgeT = 0.5
            }

            let badgeSize = peerBadgeSize(for: link)
            let idealCenter = quadPoint(fromAnchor, control, toAnchor, t: badgeT)
            let badgeRect = CGRect(
                x: (idealCenter.x - badgeSize.width / 2).rounded(),
                y: (idealCenter.y - badgeSize.height / 2).rounded(),
                width: badgeSize.width,
                height: badgeSize.height
            )
            peerLinks.append(RoomTopologyPeerLinkPlacement(
                link: link,
                from: fromAnchor,
                to: toAnchor,
                control: control,
                badgeRect: badgeRect,
                badgeCenter: CGPoint(x: idealCenter.x.rounded(), y: idealCenter.y.rounded()),
                overallStatus: link.overallStatus
            ))
        }

        // Deterministic collision-free badge solver (re-anchors control point so curve passes through badge).
        var placedBadgeRects: [CGRect] = []
        for idx in peerLinks.indices {
            let pl = peerLinks[idx]
            let size = pl.badgeRect.size
            let bothUnassigned = computerByID[pl.link.fromID]?.member.station == nil &&
                computerByID[pl.link.toID]?.member.station == nil
            let chordDx = pl.to.x - pl.from.x
            let chordDy = pl.to.y - pl.from.y
            let chordLen = max(1, hypot(chordDx, chordDy))
            var nx = -chordDy / chordLen
            var ny = chordDx / chordLen
            if bothUnassigned {
                let midX = (pl.from.x + pl.to.x) / 2
                let midY = (pl.from.y + pl.to.y) / 2
                if nx * (circleCenter.x - midX) + ny * (circleCenter.y - midY) < 0 {
                    nx = -nx
                    ny = -ny
                }
            }

            let ts: [CGFloat] = [0.5, 0.44, 0.56, 0.38, 0.62, 0.32, 0.68]
            let offsets: [CGFloat] = [0, 12, -12, 22, -22, 34, -34]

            func isClear(_ r: CGRect, requireInsideRing: Bool) -> Bool {
                if r.minX < 4 || r.minY < 4 || r.maxX > width - 4 || r.maxY > height - 4 { return false }
                if requireInsideRing {
                    if hypot(r.midX - circleCenter.x, r.midY - circleCenter.y) > circleRadius - 8 { return false }
                }
                for obs in fixedObstacles where rectsOverlap(r, obs, padding: 3) { return false }
                for other in placedBadgeRects where rectsOverlap(r, other, padding: 4) { return false }
                return true
            }

            var chosen: CGRect?
            if bothUnassigned {
                innerSearch: for off in offsets {
                    for t in ts {
                        let pt = quadPoint(pl.from, pl.control, pl.to, t: t)
                        let cand = CGRect(
                            x: (pt.x + nx * off - size.width / 2).rounded(),
                            y: (pt.y + ny * off - size.height / 2).rounded(),
                            width: size.width,
                            height: size.height
                        )
                        if isClear(cand, requireInsideRing: true) {
                            chosen = cand
                            break innerSearch
                        }
                    }
                }
            }
            if chosen == nil {
                searchLoop: for off in offsets {
                    for t in ts {
                        let pt = quadPoint(pl.from, pl.control, pl.to, t: t)
                        let cand = CGRect(
                            x: (pt.x + nx * off - size.width / 2).rounded(),
                            y: (pt.y + ny * off - size.height / 2).rounded(),
                            width: size.width,
                            height: size.height
                        )
                        if isClear(cand, requireInsideRing: false) {
                            chosen = cand
                            break searchLoop
                        }
                    }
                }
            }

            if chosen == nil {
                let origin = pl.badgeCenter
                spiral: for radius in stride(from: CGFloat(8), through: 120, by: 8) {
                    for step in 0..<16 {
                        let theta = CGFloat(step) * .pi * 2 / 16
                        let cand = CGRect(
                            x: (origin.x + cos(theta) * radius - size.width / 2).rounded(),
                            y: (origin.y + sin(theta) * radius - size.height / 2).rounded(),
                            width: size.width,
                            height: size.height
                        )
                        if isClear(cand, requireInsideRing: false) {
                            chosen = cand
                            break spiral
                        }
                    }
                }
            }

            if let chosen {
                peerLinks[idx].badgeRect = chosen
                peerLinks[idx].badgeCenter = CGPoint(x: chosen.midX.rounded(), y: chosen.midY.rounded())
                let newCtrl = CGPoint(
                    x: (2 * peerLinks[idx].badgeCenter.x - (pl.from.x + pl.to.x) / 2).rounded(),
                    y: (2 * peerLinks[idx].badgeCenter.y - (pl.from.y + pl.to.y) / 2).rounded()
                )
                peerLinks[idx] = RoomTopologyPeerLinkPlacement(
                    link: pl.link,
                    from: pl.from,
                    to: pl.to,
                    control: newCtrl,
                    badgeRect: chosen,
                    badgeCenter: peerLinks[idx].badgeCenter,
                    overallStatus: pl.overallStatus
                )
            }
            placedBadgeRects.append(peerLinks[idx].badgeRect)
        }

        return RoomTopologyLayout(
            mode: mode,
            width: width,
            height: height,
            circleCenter: circleCenter,
            circleRadius: circleRadius,
            redAllianceRect: redAllianceRect,
            blueAllianceRect: blueAllianceRect,
            slots: slots,
            computers: computers,
            peerLinks: peerLinks
        )
    }

    private static func clamp(_ v: CGFloat, min low: CGFloat, max high: CGFloat) -> CGFloat {
        Swift.max(low, Swift.min(high, v))
    }

    private static func quadPoint(_ p0: CGPoint, _ pc: CGPoint, _ p1: CGPoint, t: CGFloat) -> CGPoint {
        let u = 1 - t
        return CGPoint(
            x: u * u * p0.x + 2 * u * t * pc.x + t * t * p1.x,
            y: u * u * p0.y + 2 * u * t * pc.y + t * t * p1.y
        )
    }

    private static func borderAnchor(rect: CGRect, toward target: CGPoint) -> CGPoint {
        let cx = rect.midX
        let cy = rect.midY
        let dx = target.x - cx
        let dy = target.y - cy
        if abs(dx) < 0.001 && abs(dy) < 0.001 { return CGPoint(x: cx, y: cy) }
        let hw = rect.width / 2
        let hh = rect.height / 2
        let tx = abs(dx) > 0.001 ? hw / abs(dx) : CGFloat.infinity
        let ty = abs(dy) > 0.001 ? hh / abs(dy) : CGFloat.infinity
        let t = min(tx, ty)
        return CGPoint(x: cx + dx * t, y: cy + dy * t)
    }

    private static func peerBadgeSize(for link: RoomTopologyPeerLink) -> CGSize {
        let count = max(1, link.transports.count)
        return CGSize(width: CGFloat(14 + count * 15), height: 20)
    }

    private static func unassignedAngles(count: Int) -> [CGFloat] {
        switch count {
        case 0: return []
        case 1: return [-CGFloat.pi / 2]
        case 2: return [-CGFloat.pi / 2, CGFloat.pi / 2]
        case 3: return [-CGFloat.pi / 2, CGFloat.pi / 6, 5 * CGFloat.pi / 6]
        case 4: return [-3 * CGFloat.pi / 4, -CGFloat.pi / 4, CGFloat.pi / 4, 3 * CGFloat.pi / 4]
        default:
            let start = -CGFloat.pi / 2
            let step = (2 * CGFloat.pi) / CGFloat(count)
            return (0..<count).map { index -> CGFloat in
                start + CGFloat(index) * step
            }
        }
    }
}

// MARK: - Isolated Local Simulation Scenarios (SwiftUI Preview Only)

enum PracticeRoomSimulationPreset: String, CaseIterable, Identifiable, Sendable {
    case sixAllUnassigned
    case sixPartiallyAssigned
    case sixFullyAssigned
    case linkDropAndRobotFaults
    case oneHostUnassigned
    case memberPerspective

    var id: Self { self }

    var title: String {
        switch self {
        case .sixAllUnassigned: return tr("6 台全部未分配")
        case .sixPartiallyAssigned: return tr("6 台部分分配")
        case .sixFullyAssigned: return tr("6 台全部分配")
        case .linkDropAndRobotFaults: return tr("链路中断与机器人状态")
        case .oneHostUnassigned: return tr("单机建房（未分配）")
        case .memberPerspective: return tr("普通成员视角")
        }
    }
}
