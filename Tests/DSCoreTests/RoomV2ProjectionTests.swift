// Tests/DSCoreTests/RoomV2ProjectionTests.swift — ADR-0031 P5：生产 P2 汇聚器 → P5 只读状态投影回归
//
// 全部场景用生产 MatchRoomMultilinkAggregator / MatchRoomMultilinkPathRegistry / MatchRoomMultilinkCodec 构造真实状态变化：
// 报文经真实编码字节在本机内存链路上投递，心跳走真实回显证明，再经 RoomV2StateProjector 检查 P5 输出。
// 时间参数全部显式注入，只是仿真参数，不是生产默认值。夹具只承担 P3 传输与上层房主会话层的职责：
// 投递字节、初次入房的 JoinAccept 握手、把成员命令翻译成权威状态写入。

import Foundation
import DSCore
import DSCoreFFI

private typealias ProjMSRM = MatchRoomMultilinkProtocol
private typealias ProjEffect = MatchRoomMultilinkEffect
private typealias ProjLinkID = MatchRoomMultilinkPath.LinkID
private typealias ProjKind = MatchRoomMultilinkPath.Kind

private let projRoomID = MatchRoomID(rawValue: 0x0123_4567_89AB_CDEF)
private let projHost = MatchRoomMemberID.host
private let projWallBase: UInt64 = 1_766_900_000_000

private func projMembership(_ member: MatchRoomMemberID) -> ProjMSRM.MembershipID {
    ProjMSRM.MembershipID(uuidString: String(format: "20000000-0000-4000-8000-%012x", member.rawValue))!
}

private func projMember(_ raw: UInt32) -> MatchRoomMemberID {
    MatchRoomMemberID(rawValue: raw)
}

private func projTimings() -> MatchRoomMultilinkAggregator.Timings {
    // 仿真参数：心跳周期 / 证明期限 / 失联与状态期限只用于确定性测试。
    MatchRoomMultilinkAggregator.Timings(heartbeatInterval: 0.1, proofLifetime: 0.3,
                                         peerTimeout: 0.8, stateConfirmationTimeout: 0.5)
}

private func projLimits() -> MatchRoomMultilinkPath.Limits {
    MatchRoomMultilinkPath.Limits(maxFrames: 64, maxBytes: 65_536, maxAge: 10)
}

private func projEncode(_ frame: ProjMSRM.Frame) -> Data {
    (try! MatchRoomMultilinkCodec.encode(frame))
}

private func projOS(_ member: MatchRoomMemberID) -> RoomViewOS {
    switch member.rawValue {
    case 1: return RoomViewOS(family: "macOS", version: "26.2", distribution: nil)
    case 2: return RoomViewOS(family: "windows", version: "10.0.22631", distribution: nil)
    case 3: return RoomViewOS(family: "linux", version: "24.04", distribution: "ubuntu")
    default: return RoomViewOS(family: "linux", version: nil, distribution: nil)
    }
}

private func projDeviceID(_ member: MatchRoomMemberID) -> String {
    String(format: "7f0a9e4c-0000-4000-8000-%012x", member.rawValue)
}

// MARK: - 夹具：内存星形网络（房主 + 成员），每个节点是一台生产 P2 汇聚器

private final class ProjNet {
    let roomID: MatchRoomID
    let roomCode = MatchRoomCode("000123")!
    let members: [MatchRoomMemberID]
    var nodes: [MatchRoomMemberID: MatchRoomMultilinkAggregator] = [:]
    var now: TimeInterval = 0
    /// 停止发心跳的节点（仍可收发其他报文）。
    var silent: Set<MatchRoomMemberID> = []
    /// 房主收集到的成员安全报告：由 `.accepted(.safetyState)` 整理，相当于 P4 / 桥接层交给投影的输入。
    var reports: [MatchRoomMemberID: RoomV2PeerReportInput] = [:]
    /// 每个节点最近一次经 `.emergency` 效果收到的有效急停事件。
    var latches: [MatchRoomMemberID: ProjMSRM.Incident] = [:]
    var latestIncident: ProjMSRM.Incident?
    var hostRejections: [String] = []
    var terminated: MatchRoomMultilinkAbortReason?
    /// 夹具追踪（失败信息用）。
    var trace: [String] = []

    private var instanceCounter: UInt64 = 0
    private var acceptedRejoins: Set<MatchRoomMemberID> = []

    var all: [MatchRoomMemberID] { [projHost] + members }

    init(roomID: MatchRoomID = projRoomID, memberCount: Int,
         links: (MatchRoomMemberID) -> [ProjKind] = { _ in ProjKind.allCases }) {
        self.roomID = roomID
        let ids = (0..<memberCount).map { MatchRoomMemberID(rawValue: UInt32(2 + $0)) }
        members = ids
        var host = MatchRoomMultilinkAggregator(roomID: roomID, localMemberID: projHost,
                                                localMembershipID: projMembership(projHost), localAttachmentID: 1,
                                                timings: projTimings(), queueLimits: projLimits(), dedupWindow: 64)
        // 上层房主会话层：建房即全员未分配。
        _ = host.updateAuthoritativeState(ProjMSRM.State.initial(memberIDs: [projHost] + ids)!, at: 0)
        for member in ids {
            _ = host.addPeer(memberID: member, membershipID: projMembership(member), attachmentID: 1, at: 0)
        }
        nodes[projHost] = host
        for member in ids {
            var node = MatchRoomMultilinkAggregator(roomID: roomID, localMemberID: member,
                                                    localMembershipID: projMembership(member), localAttachmentID: 1,
                                                    timings: projTimings(), queueLimits: projLimits(), dedupWindow: 64)
            _ = node.addPeer(memberID: projHost, membershipID: projMembership(projHost), attachmentID: 1, at: 0)
            nodes[member] = node
            for kind in links(member).sorted(by: { $0.rawValue < $1.rawValue }) {
                _ = addPath(member, kind)
            }
        }
        // 初次入房握手由 P3 在握手边界完成：房主经生产 acceptInitialJoin 生成 JoinAccept，
        // 关键消息并行发往该成员的全部可用链路，后续路径上的副本只按重复去重。
        for member in ids {
            guard var hostNode = nodes[projHost] else { continue }
            let allowed = Set(hostNode.availableLinks(for: member))
            guard let (_, effects) = hostNode.acceptInitialJoin(memberID: member, membershipID: projMembership(member),
                                                                attachmentID: 1, only: allowed, at: 0) else { continue }
            nodes[projHost] = hostNode
            let delivered = dispatch(from: projHost, effects: effects)
            check(delivered.contains { if case .accepted = $0 { return true }; return false },
                  "P5 投影夹具：成员 \(member.rawValue) 经生产汇聚器采纳初次 JoinAccept: \(delivered)")
        }
        step()
        step()
    }

    // MARK: 链路

    /// 为房主与某成员之间新增一条路径，两侧使用同一代实例号。
    @discardableResult
    func addPath(_ member: MatchRoomMemberID, _ kind: ProjKind) -> (host: ProjLinkID, member: ProjLinkID) {
        instanceCounter += 1
        let hostLink = ProjLinkID(memberID: member, kind: kind, instanceID: instanceCounter)
        let memberLink = ProjLinkID(memberID: projHost, kind: kind, instanceID: instanceCounter)
        nodes[projHost]?.registerLink(hostLink, at: now)
        nodes[member]?.registerLink(memberLink, at: now)
        return (hostLink, memberLink)
    }

    /// 只分配两侧共用的实例号，不注册。
    func reservePath(_ member: MatchRoomMemberID, _ kind: ProjKind) -> (host: ProjLinkID, member: ProjLinkID) {
        instanceCounter += 1
        return (ProjLinkID(memberID: member, kind: kind, instanceID: instanceCounter),
                ProjLinkID(memberID: projHost, kind: kind, instanceID: instanceCounter))
    }

    func hostPaths(for member: MatchRoomMemberID, kind: ProjKind) -> [ProjLinkID] {
        (nodes[projHost]?.pathSnapshots(for: member) ?? []).filter { $0.link.kind == kind }.map(\.link)
    }

    func dropPath(host: ProjLinkID) {
        nodes[projHost]?.removeLink(host, at: now)
        nodes[host.memberID]?.removeLink(ProjLinkID(memberID: projHost, kind: host.kind, instanceID: host.instanceID), at: now)
    }

    // MARK: 投递与心跳

    /// 把出站效果经内存链路交给对端；房主收到的 rejoin 在握手边界改走 acceptRejoin。
    @discardableResult
    func dispatch(from sender: MatchRoomMemberID, effects: [ProjEffect]) -> [ProjEffect] {
        var logical: [ProjEffect] = []
        for effect in effects {
            switch effect {
            case .enqueue(let outbound):
                logical += deliver(outbound, from: sender)
            default:
                logical.append(effect)
            }
        }
        return logical
    }

    private func deliver(_ outbound: MatchRoomMultilinkPath.Outbound, from sender: MatchRoomMemberID) -> [ProjEffect] {
        let receiverID = outbound.link.memberID
        guard var receiver = nodes[receiverID] else { return [] }
        let mirrored = ProjLinkID(memberID: sender, kind: outbound.link.kind, instanceID: outbound.link.instanceID)
        var received: [ProjEffect]
        if receiverID == projHost, case .success(.ordinary(let message)) = MatchRoomMultilinkCodec.decode(outbound.encoded),
           message.kind == .rejoin, !acceptedRejoins.contains(sender) {
            acceptedRejoins.insert(sender)
            received = receiver.acceptRejoin(memberID: sender, membershipID: message.key.membershipID,
                                             attachmentID: message.key.attachmentID, only: [mirrored], at: now)
            received.insert(.accepted(message), at: 0)
        } else {
            received = receiver.receive(outbound.encoded, on: mirrored, at: now)
        }
        nodes[receiverID] = receiver
        nodes[sender]?.completeOutbound(outbound.id, at: now)
        for effect in received {
            if case .emergency(let incident) = effect {
                latches[receiverID] = incident
                latestIncident = incident
            }
            if receiverID == projHost, case .rejected(let reason) = effect { hostRejections.append(reason) }
            if receiverID == projHost, case .rejected(let reason) = effect { trace.append("host<-\(sender.rawValue) rejected \(reason)") }
            if receiverID == projHost, case .accepted(let message) = effect { trace.append("host<-\(sender.rawValue) accepted \(message.key)") }
            if case .roomTerminated(let reason) = effect { terminated = reason }
        }
        if receiverID == projHost { hostReact(received) }
        return dispatch(from: receiverID, effects: received)
    }

    /// 上层房主会话层对成员命令的处理（P2 文档：Ready 的资格裁决由上层负责）。
    private func hostReact(_ effects: [ProjEffect]) {
        for effect in effects {
            switch effect {
            case .accepted(let message) where message.direction == .memberToHost:
                switch message.body {
                case .readyRequest(let want):
                    hostApply { $0.settingReady(want, for: message.key.senderID) }
                case .safetyReport(let report):
                    var input = RoomV2PeerReportInput(safetyReport: report, at: now)
                    if report.emergency == .latched, let incident = latestIncident {
                        input.emergency = RoomV2EmergencyInput(state: .latched, originMemberID: incident.originMemberID.rawValue,
                                                                incidentSequence: incident.incidentSequence)
                    }
                    reports[message.key.senderID] = input
                default:
                    break
                }
            case .clearReady(let member), .peerOffline(let member, _):
                if member != projHost { hostApply { $0.settingReady(false, for: member) } }
            default:
                break
            }
        }
    }

    @discardableResult
    func hostApply(_ transform: (ProjMSRM.State) -> ProjMSRM.State?) -> Bool {
        guard var host = nodes[projHost], let current = host.confirmedState, let next = transform(current),
              next != current else { return false }
        let applied = host.updateAuthoritativeState(next, at: now)
        nodes[projHost] = host
        if applied { broadcast() }
        return applied
    }

    func broadcast(_ kind: ProjMSRM.MessageKind = .snapshot) {
        guard var host = nodes[projHost], let message = host.makeStateMessage(kind) else { return }
        nodes[projHost] = host
        for member in members {
            guard var hostNode = nodes[projHost] else { continue }
            let effects = hostNode.send(.ordinary(message), to: member, at: now)
            nodes[projHost] = hostNode
            _ = dispatch(from: projHost, effects: effects)
        }
    }

    private func heartbeatPass() {
        for id in all where !silent.contains(id) {
            for peer in (id == projHost ? members : [projHost]) {
                guard var node = nodes[id], let heartbeat = node.makeHeartbeat(to: peer, at: now) else { continue }
                let effects = node.send(.ordinary(heartbeat), to: peer, at: now)
                nodes[id] = node
                _ = dispatch(from: id, effects: effects)
            }
        }
    }

    /// 时钟前进 0.1 秒并跑两轮心跳（首轮引出回显，次轮双方都拿到新鲜证明）。
    func step() {
        now += 0.1
        heartbeatPass()
        heartbeatPass()
    }

    func advance(_ seconds: TimeInterval) {
        let steps = max(1, Int((seconds / 0.1).rounded()))
        for _ in 0..<steps { step() }
    }

    func pollAll() {
        for id in all {
            guard var node = nodes[id] else { continue }
            let effects = node.poll(at: now)
            nodes[id] = node
            for effect in effects { if case .roomTerminated(let reason) = effect { terminated = reason } }
            if id == projHost { hostReact(effects) }
        }
    }

    // MARK: 成员动作

    /// 成员向房主发一条普通命令；返回沿途的逻辑效果（含房主一侧）。
    @discardableResult
    func memberSend(_ member: MatchRoomMemberID, _ kind: ProjMSRM.MessageKind, _ body: ProjMSRM.Body) -> [ProjEffect] {
        guard var node = nodes[member], let message = node.makeMessage(kind, body: body) else { return [] }
        let effects = node.send(.ordinary(message), to: projHost, at: now)
        nodes[member] = node
        return dispatch(from: member, effects: effects)
    }

    /// 绕过成员自己的出站校验，直接把一段字节经指定类型的链路送到房主（模拟故障或恶意对端）。
    @discardableResult
    func injectToHost(_ data: Data, from member: MatchRoomMemberID, kind: ProjKind) -> [ProjEffect] {
        guard let hostPath = hostPaths(for: member, kind: kind).max(by: { $0.instanceID < $1.instanceID }) else { return [] }
        // 出站帧的 link 指向接收方：从成员看出去就是到房主的链路。
        let memberPath = ProjLinkID(memberID: projHost, kind: kind, instanceID: hostPath.instanceID)
        return dispatch(from: member, effects: [.enqueue(MatchRoomMultilinkPath.Outbound(
            id: 0, link: memberPath, encoded: data, isCritical: true, enqueuedAt: now))])
    }

    func triggerEmergency(_ member: MatchRoomMemberID, sequence: UInt64 = 1) {
        let incident = ProjMSRM.Incident(roomID: roomID, originMemberID: member,
                                         originMembershipID: projMembership(member), incidentSequence: sequence)
        guard var node = nodes[member] else { return }
        let effects = node.send(.emergency(incident), to: projHost, at: now)
        nodes[member] = node
        _ = dispatch(from: member, effects: effects)
    }

    /// 成员重连：登记更高 attachment、换新链路实例、经房主 acceptRejoin 拿到新确认。
    @discardableResult
    func rejoin(_ member: MatchRoomMemberID, attachmentID: UInt64) -> Bool {
        guard var node = nodes[member], node.localMemberID != projHost else { return false }
        let prepared = node.prepareRejoin(attachmentID: attachmentID)
        trace.append("member \(member.rawValue) prepareRejoin -> \(prepared)")
        nodes[member] = node
        // P2 顺序：先登记期望的新链路，再注册。先注册会让"新实例号必须高于现有最高实例号"的守卫失败。
        var hostLinks: Set<ProjLinkID> = []
        var memberLinks: [ProjLinkID] = []
        for kind in ProjKind.allCases {
            let pair = reservePath(member, kind)
            hostLinks.insert(pair.host)
            memberLinks.append(pair.member)
        }
        guard var host = nodes[projHost] else { return false }
        let hostPrepared = host.preparePeerRejoin(memberID: member, membershipID: projMembership(member),
                                                  attachmentID: attachmentID, links: hostLinks, at: now)
        trace.append("host preparePeerRejoin -> \(hostPrepared)")
        nodes[projHost] = host
        guard hostPrepared else { return false }
        for link in hostLinks {
            let ok = host.registerLink(link, at: now)
            trace.append("host registerLink \(link) -> \(ok)")
        }
        nodes[projHost] = host
        for link in memberLinks {
            let ok = nodes[member]?.registerLink(link, at: now) ?? false
            trace.append("member registerLink \(link.kind)#\(link.instanceID) -> \(ok)")
        }
        guard var memberNode = nodes[member],
              let rejoinMessage = memberNode.makeRejoin(roomCode: roomCode, displayName: "DS \(member.rawValue)") else {
            trace.append("member makeRejoin -> nil")
            return false
        }
        let effects = memberNode.send(.ordinary(rejoinMessage), to: projHost, at: now)
        trace.append("member send rejoin -> \(effects)")
        nodes[member] = memberNode
        _ = dispatch(from: member, effects: effects)
        trace.append("host view after rejoin: \(String(describing: nodes[projHost]?.peerSnapshot(for: member)))")
        return true
    }
}

// MARK: - 投影辅助

private func projContext(_ net: ProjNet, viewer: MatchRoomMemberID,
                         observation: RoomLocalObservation = RoomLocalObservation(robotCommState: "idle", localEstopLatched: false, updatedAtMs: nil),
                         roomCode: String? = "000123",
                         wallClock: Bool = true,
                         identities: Bool = true,
                         localEmergency: RoomV2EmergencyInput? = nil,
                         localRobotLinkKind: RoomV2RobotInput.LinkKind? = nil,
                         reportLifetime: TimeInterval? = nil,
                         extraReports: [MatchRoomMemberID: RoomV2PeerReportInput] = [:]) -> RoomV2ProjectionContext {
    var directory: [MatchRoomMemberID: RoomV2PeerIdentity] = [:]
    if identities {
        for member in net.all where member != viewer {
            directory[member] = RoomV2PeerIdentity(displayName: "DS \(member.rawValue)", deviceID: projDeviceID(member), os: projOS(member))
        }
    }
    var reports = net.reports.filter { $0.key != viewer }
    for (member, report) in extraReports where member != viewer { reports[member] = report }
    return RoomV2ProjectionContext(
        localObservation: observation,
        localDisplayName: identities ? "DS \(viewer.rawValue)" : nil,
        localDeviceID: identities ? projDeviceID(viewer) : nil,
        localOS: identities ? projOS(viewer) : .unknown,
        roomCode: roomCode,
        wallClockMs: wallClock ? projWallBase + UInt64(net.now * 1000) : nil,
        localEmergency: localEmergency,
        localRobotLinkKind: localRobotLinkKind,
        peerDirectory: directory,
        peerReports: reports,
        reportLifetime: reportLifetime
    )
}

private func projProject(_ net: ProjNet, _ viewer: MatchRoomMemberID,
                         _ context: RoomV2ProjectionContext? = nil) -> RoomV2Projection {
    RoomV2StateProjector.project(net.nodes[viewer]!, at: net.now, context: context ?? projContext(net, viewer: viewer))
}

private func projMember(_ view: RoomStateView, _ id: UInt32) -> RoomViewMember? {
    view.members.first { $0.memberID == id }
}

private func projLinks(_ member: RoomViewMember, _ kind: String) -> [RoomViewLink] {
    member.roomLinks.filter { $0.kind == kind }
}

private func projJSON(_ view: RoomStateView) -> [String: Any] {
    guard let data = try? JSONEncoder().encode(view),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    return object
}

private func projHas(_ diagnostics: [RoomV2ProjectionDiagnostic], _ predicate: (RoomV2ProjectionDiagnostic) -> Bool) -> Bool {
    diagnostics.contains(where: predicate)
}

/// 去掉 revision 与墙钟时间后的视图：poll 会让上层清 Ready、推进 revision，这部分差异不属于投影本身。
private func projComparable(_ view: RoomStateView) -> RoomStateView {
    var copy = view
    copy.revision = ""
    copy.updatedAtMs = ""
    copy.members = view.members.map { member in
        var item = member
        item.presence.updatedAtMs = ""
        return item
    }
    return copy
}

/// 汇聚器全部可读状态的指纹，用来证明投影没有改动汇聚器。
private func projFingerprint(_ aggregator: MatchRoomMultilinkAggregator, _ memberIDs: [MatchRoomMemberID]) -> String {
    var text = "\(String(describing: aggregator.confirmedState))|\(String(describing: aggregator.terminatedReason))|\(aggregator.nextOutgoingMessageID)|\(aggregator.localAttachmentID)|\(String(describing: aggregator.localSnapshot))"
    for member in memberIDs {
        text += "|\(String(describing: aggregator.peerSnapshot(for: member)))"
        text += "|\(aggregator.pathSnapshots(for: member).map { "\($0.link)\($0.state)\(String(describing: $0.lastPacketAt))" })"
    }
    return text
}

// MARK: 1. 一房主五成员、初始未分配、多观察者星形拓扑（覆盖项 1 / 4 / 13）

func roomStatusContractP2ProjectionTopologyTests() {
    let net = ProjNet(memberCount: 5)
    let projection = projProject(net, projHost)
    let hostView = projection.view

    check(hostView.schemaVersion == 2 && hostView.protocolVersion == "msrm-v2" && hostView.source == "v2Authority",
          "P5 投影：房主视图 schemaVersion 2 / msrm-v2 / v2Authority")
    check(hostView.roomID == "81985529216486895" && hostView.roomCode == "000123",
          "P5 投影：roomID 为精确十进制字符串、房间码保留前导零（\(hostView.roomID ?? "nil")）")
    check(hostView.localMemberID == 1 && hostView.stale == false && projection.hostFresh,
          "P5 投影：房主视图 localMemberID 1、房主证据恒有效、整体不过期")
    check(hostView.members.map(\.memberID) == [1, 2, 3, 4, 5, 6], "P5 投影：一房主五成员，按权威顺序（房主在前）列出")
    check(hostView.members.filter(\.isHost).map(\.memberID) == [1], "P5 投影：只有 memberID 1 是房主，房主身份只来自权威记录")
    check(hostView.members.allSatisfy { $0.station == nil && !$0.ready },
          "P5 投影：建房与入房后全员未分配、未 Ready，station null 是正常初始态")
    check(hostView.members[0].presence.state == "online" && hostView.members[0].presence.evidence == "localDirect" && !hostView.members[0].presence.stale,
          "P5 投影：房主本机 presence 为 online / localDirect")
    check(hostView.members.dropFirst().allSatisfy { $0.presence.state == "online" && $0.presence.evidence == "freshHeartbeat" && !$0.presence.stale },
          "P5 投影：五名成员经真实心跳回显证明在线，证据为 freshHeartbeat")
    let hostLinks = hostView.members[0].roomLinks
    check(hostLinks.count == 15 && hostLinks.allSatisfy { $0.state == "available" && !$0.stale },
          "P5 投影：房主到五名成员各有以太网 / Wi-Fi / 蓝牙三条可用路径（\(hostLinks.count) 条）")
    check(hostLinks.filter { $0.peerMemberID == 3 }.map(\.kind) == ["ethernet", "wifi", "bluetooth"],
          "P5 投影：同一对端的三路按以太网、Wi-Fi、蓝牙顺序呈现")
    for member in hostView.members.dropFirst() {
        check(member.roomLinks.allSatisfy { $0.peerMemberID == 1 && $0.state == "available" }
                && member.roomLinks.map(\.kind) == ["ethernet", "wifi", "bluetooth"],
              "P5 投影：成员 \(member.memberID) 的路径只连房主，三路可用")
    }
    check(hostView.members[0].device.deviceID == projDeviceID(projHost) && hostView.members[0].device.os.family == "macOS"
            && hostView.members[2].device.displayName == "DS 3" && hostView.members[2].device.os.distribution == "ubuntu",
          "P5 投影：本机身份来自上下文，远端身份来自身份目录（不猜系统）")

    // 机器人与房间链路分开：全员房间在线，但没有任何机器人报告 → 全部 unknown / unavailable。
    check(hostView.members.dropFirst().allSatisfy {
        $0.robot.connection == "unknown" && $0.robot.evidence == "unavailable"
            && $0.emergency.state == "unknown" && $0.emergency.evidence == "unavailable"
    }, "P5 投影：房间在线不推导机器人已连接或急停状态")

    // JSON 契约：UInt64 字符串、UInt32 数字、未分配站位显式 null、消费方可见字段形状不变。
    let raw = projJSON(hostView)
    check((raw["roomID"] as? String) == "81985529216486895" && (raw["revision"] as? String) == "0",
          "P5 投影 JSON：roomID / revision 为十进制字符串（建房初态 revision 为 0）")
    check((raw["localMemberID"] as? Int) == 1, "P5 投影 JSON：localMemberID 为 UInt32 数字")
    let rawMembers = raw["members"] as? [[String: Any]] ?? []
    check(rawMembers.count == 6 && rawMembers.allSatisfy { $0["station"] is NSNull },
          "P5 投影 JSON：六名成员的 station 全部显式 null")
    if let first = rawMembers.first {
        check(Set(first.keys) == ["memberID", "device", "isHost", "station", "ready", "presence", "roomLinks", "robot", "emergency"],
              "P5 投影 JSON：成员对象键集合与既有契约一致（未新增字段）")
    }
    check(Set(raw.keys) == ["schemaVersion", "roomID", "roomCode", "protocol", "localMemberID", "revision", "source", "updatedAtMs", "stale", "members"],
          "P5 投影 JSON：顶层键集合与既有契约一致")
    check((raw["updatedAtMs"] as? String).flatMap(RoomUInt64Decimal.parse) == projWallBase + UInt64(net.now * 1000),
          "P5 投影 JSON：updatedAtMs 来自调用方的墙钟锚点，不把单调时钟当时间戳")

    // 成员端观察者：只看得到本机与房主，其余成员没有直接观测来源。
    let member3Projection = projProject(net, projMember(3))
    let member3 = member3Projection.view
    check(member3.localMemberID == 3 && member3.stale == false && member3Projection.hostFresh && member3.members.count == 6,
          "P5 投影：成员 3 视图 localMemberID 3、房主证据新鲜、六名成员齐全")
    let local3 = projMember(member3, 3)!
    check(local3.presence.state == "online" && local3.presence.evidence == "localDirect" && local3.isHost == false,
          "P5 投影：成员 3 视图中本机 online / localDirect，且不是房主")
    check(local3.roomLinks.count == 3 && local3.roomLinks.allSatisfy { $0.peerMemberID == 1 && $0.state == "available" },
          "P5 投影：成员 3 的房间路径只连房主 1，三路可用")
    let hostEntry3 = projMember(member3, 1)!
    check(hostEntry3.isHost && hostEntry3.presence.state == "online" && hostEntry3.presence.evidence == "freshHeartbeat",
          "P5 投影：成员 3 看房主为 online / freshHeartbeat（经本机到房主的真实回显证明）")
    check(hostEntry3.roomLinks.count == 3 && hostEntry3.roomLinks.allSatisfy { $0.peerMemberID == 3 },
          "P5 投影：房主条目列出同一批路径的另一端（peerMemberID = 3）")
    for other in [2, 4, 5, 6] {
        let entry = projMember(member3, UInt32(other))!
        check(entry.presence.state == "unknown" && entry.presence.evidence == "unavailable" && !entry.presence.stale
                && entry.roomLinks.isEmpty && entry.robot.connection == "unknown" && entry.emergency.state == "unknown",
              "P5 投影：成员 3 看不到成员 \(other) 的在线性 / 链路 / 机器人 / 急停来源，保持 unknown 且不虚构链路")
    }
    check(projHas(member3Projection.diagnostics) { if case .peerNotObservable(let id) = $0 { return id.rawValue == 4 }; return false },
          "P5 投影：成员端对非房主成员记 peerNotObservable 诊断")

    // 星形拓扑：六个观察者各自视角下，任何一条链路必有一端是观察者本机。
    for viewer in net.all {
        let view = projProject(net, viewer).view
        for member in view.members {
            for link in member.roomLinks {
                let endpoints = Set([member.memberID, link.peerMemberID])
                check(endpoints.contains(viewer.rawValue) && endpoints.count == 2,
                      "P5 投影：观察者 \(viewer.rawValue) 视角下链路 \(member.memberID)→\(link.peerMemberID) 必有一端是本机（不虚构成员间直连）")
            }
        }
    }

    // 权威站位：房主分配后，成员端从权威状态看到同一站位，且不会把不可观测成员推成在线。
    net.hostApply { $0.assigning(projMember(4), to: .blue2) }
    net.step()
    check(projMember(projProject(net, projHost).view, 4)?.station == 4
            && projMember(projProject(net, projMember(3)).view, 4)?.station == 4,
          "P5 投影：房主与成员 3 两个视角都从权威状态看到成员 4 = 蓝 2")
    check(projMember(projProject(net, projMember(3)).view, 4)?.presence.state == "unknown",
          "P5 投影：站位来自权威状态，不会顺带把不可观测成员推成在线")
}

// MARK: 2. 站位分配 / 更换 / 撤销，Ready / 清 Ready / 重连 / 旧身份失效（覆盖项 2 / 3）

func roomStatusContractP2ProjectionStationsReadyTests() {
    let net = ProjNet(memberCount: 2)
    let m2 = projMember(2)
    let m3 = projMember(3)

    // 分配 → 更换 → 撤销
    net.hostApply { $0.assigning(m2, to: .red2) }
    var hostView = projProject(net, projHost).view
    check(projMember(hostView, 2)?.station == 1 && projMember(hostView, 1)?.station == nil,
          "P5 投影：房主分配成员 2 = 红 2，房主自己仍未分配")
    check(projMember(projProject(net, m2).view, 2)?.station == 1, "P5 投影：成员 2 本机视图看到自己的权威站位")
    net.hostApply { $0.assigning(m2, to: .blue1) }
    hostView = projProject(net, projHost).view
    check(projMember(hostView, 2)?.station == 3, "P5 投影：换站位后成员 2 = 蓝 1")
    net.hostApply { $0.assigning(m2, to: nil) }
    hostView = projProject(net, projHost).view
    check(projMember(hostView, 2)?.station == nil, "P5 投影：撤销站位后回到 null（未分配）")

    // 未分配不能 Ready：成员发 Ready 请求，权威状态拒绝，视图不变。
    net.memberSend(m2, .ready, .readyRequest(true))
    check(projMember(projProject(net, projHost).view, 2)?.ready == false
            && projMember(projProject(net, m2).view, 2)?.ready == false,
          "P5 投影：未分配成员的 Ready 请求不进入权威状态，两个视角都仍是未 Ready")

    // 分配后 Ready：只有权威状态确认后才在视图里为真。
    net.hostApply { $0.assigning(m2, to: .red2) }
    net.step()
    net.memberSend(m2, .ready, .readyRequest(true))
    net.step()
    check(projMember(projProject(net, projHost).view, 2)?.ready == true, "P5 投影：房主视图成员 2 Ready 来自权威状态")
    check(projMember(projProject(net, m2).view, 2)?.ready == true, "P5 投影：成员 2 本机视图 Ready 与权威一致")
    check(projMember(projProject(net, m3).view, 2)?.ready == true, "P5 投影：成员 3 视图里成员 2 的 Ready 同样来自权威状态")

    // 站位变更清 Ready。
    net.hostApply { $0.assigning(m2, to: .blue2) }
    net.step()
    hostView = projProject(net, projHost).view
    check(projMember(hostView, 2)?.ready == false && projMember(hostView, 2)?.station == 4,
          "P5 投影：换站位后 Ready 被权威清除，站位 = 蓝 2")
    check(projMember(projProject(net, m2).view, 2)?.ready == false, "P5 投影：成员 2 本机视图同样不再 Ready")

    // 再次 Ready 后主动撤回。
    net.memberSend(m2, .ready, .readyRequest(true))
    net.step()
    check(projMember(projProject(net, projHost).view, 2)?.ready == true, "P5 投影夹具：成员 2 再次 Ready")
    net.memberSend(m2, .ready, .readyRequest(false))
    net.step()
    check(projMember(projProject(net, projHost).view, 2)?.ready == false, "P5 投影：撤回 Ready 后权威与视图一致为 false")

    // 重新 Ready，然后成员 2 停止心跳：不调用 poll，只读投影也必须判定离线并撤掉 Ready。
    net.memberSend(m2, .ready, .readyRequest(true))
    net.step()
    check(projMember(projProject(net, projHost).view, 2)?.ready == true, "P5 投影夹具：成员 2 重新 Ready")
    net.silent.insert(m2)
    net.advance(0.9)
    let hostBeforePoll = projProject(net, projHost)
    let offline2 = projMember(hostBeforePoll.view, 2)!
    check(offline2.presence.state == "offline" && !offline2.presence.stale && offline2.ready == false,
          "P5 投影：心跳过期后（未调用 poll）成员 2 判离线并撤掉 Ready")
    check(projHas(hostBeforePoll.diagnostics) {
        if case .peerOffline(let id, let reason) = $0 { return id == m2 && reason == .heartbeatExpired }; return false
    }, "P5 投影：诊断记录成员 2 因心跳过期离线")
    check(net.nodes[projHost]!.peerSnapshot(for: m2)?.presence == .online,
          "P5 投影：只读投影没有改动汇聚器（成员 2 的 P2 presence 仍为 online，等待 poll）")
    net.pollAll()
    let hostAfterPoll = projProject(net, projHost)
    check(projComparable(hostAfterPoll.view) == projComparable(hostBeforePoll.view),
          "P5 投影：poll 前后除权威 revision 外视图一致（只读判定与汇聚器失联规则同一套）")
    check(projMember(hostAfterPoll.view, 2)?.ready == false, "P5 投影：poll 清 Ready 后权威与视图一致")

    // 重连：保留身份与站位、换新 attachment、Ready 不恢复。
    net.silent.remove(m2)
    check(net.rejoin(m2, attachmentID: 2), "P5 投影夹具：成员 2 经生产重连流程拿到新确认\n\(net.trace.suffix(14).joined(separator: "\n"))")
    net.advance(0.3)
    check(net.nodes[m2]!.localAttachmentID == 2, "P5 投影夹具：成员 2 attachment 推进到 2")
    let rejoined2 = projMember(projProject(net, projHost).view, 2)!
    check(rejoined2.presence.state == "online" && rejoined2.presence.evidence == "freshHeartbeat"
            && rejoined2.ready == false && rejoined2.station == 4,
          "P5 投影：重连后成员 2 恢复在线，站位保留，Ready 不自动恢复")
    let rejoinedLocal2 = projMember(projProject(net, m2).view, 2)!
    check(rejoinedLocal2.ready == false && rejoinedLocal2.presence.evidence == "localDirect" && rejoinedLocal2.station == 4,
          "P5 投影：成员 2 本机视图重连后仍未 Ready、站位保留")

    // 旧身份失效：旧 attachment 的报文被房主判为迟到，视图不变。
    let staleKey = ProjMSRM.MessageKey(roomID: net.roomID, senderID: m2, membershipID: projMembership(m2), attachmentID: 1, messageID: 900)
    let stale = ProjMSRM.Message(direction: .memberToHost, key: staleKey, kind: .ready,
                                 revision: 0, stateFingerprint: 0, body: .readyRequest(true))
    let staleEffects = net.injectToHost(projEncode(.ordinary(stale)), from: m2, kind: .ethernet)
    check(staleEffects.contains { if case .late(_, let reason) = $0 { return reason == "oldAttachment" }; return false },
          "P5 投影夹具：旧 attachment 的 Ready 被生产汇聚器判为 oldAttachment 迟到")
    let hostAfterStale = projProject(net, projHost).view
    check(projMember(hostAfterStale, 2)?.ready == false && projMember(hostAfterStale, 2)?.presence.state == "online",
          "P5 投影：旧身份的报文不改变当前视图")

    p3AdapterProjectionJoinReadyAndDisplayNameTests()
}

// MARK: 3. 单路 / 双路 / 三路、单路退出、全部退出、心跳过期但普通报文持续到达（覆盖项 4 / 5 / 6）

func roomStatusContractP2ProjectionLinksTests() {
    let net = ProjNet(memberCount: 5) { member in
        switch member.rawValue {
        case 2: return [.ethernet]
        case 3: return [.ethernet, .wifi]
        case 4: return [.wifi, .bluetooth]
        case 5: return [.bluetooth]
        default: return ProjKind.allCases
        }
    }
    let hostView = projProject(net, projHost).view
    func kinds(_ id: UInt32) -> [String] { projMember(hostView, id)?.roomLinks.map(\.kind) ?? [] }
    check(kinds(2) == ["ethernet"], "P5 投影：单路成员只呈现以太网")
    check(kinds(3) == ["ethernet", "wifi"], "P5 投影：双路成员呈现以太网 + Wi-Fi")
    check(kinds(4) == ["wifi", "bluetooth"], "P5 投影：双路成员呈现 Wi-Fi + 蓝牙")
    check(kinds(5) == ["bluetooth"], "P5 投影：单路成员只呈现蓝牙")
    check(kinds(6) == ["ethernet", "wifi", "bluetooth"], "P5 投影：三路成员呈现以太网 + Wi-Fi + 蓝牙")
    check(hostView.members.dropFirst().allSatisfy { m in
        m.roomLinks.allSatisfy { $0.state == "available" } && m.presence.state == "online" && m.presence.evidence == "freshHeartbeat"
    }, "P5 投影：所有已注册路径可用，成员经心跳证明在线")
    let member4View = projProject(net, projMember(4)).view
    check(projMember(member4View, 4)?.roomLinks.map(\.kind) == ["wifi", "bluetooth"]
            && projMember(member4View, 1)?.roomLinks.map(\.kind) == ["wifi", "bluetooth"],
          "P5 投影：成员 4 视角下本机与房主条目呈现同样的两条路径")

    // 单路退出：成员 3 的 Wi-Fi 断开，以太网仍有效，成员仍在线。
    let m3 = projMember(3)
    let wifi3 = net.hostPaths(for: m3, kind: .wifi).first!
    net.dropPath(host: wifi3)
    net.advance(0.3)
    let afterOneExit = projProject(net, projHost).view
    let member3 = projMember(afterOneExit, 3)!
    check(projLinks(member3, "ethernet").first?.state == "available" && projLinks(member3, "wifi").first?.state == "down",
          "P5 投影：Wi-Fi 退出后以太网仍 available，Wi-Fi 呈现 down")
    check(member3.presence.state == "online" && member3.presence.evidence == "freshHeartbeat" && afterOneExit.stale == false,
          "P5 投影：剩余以太网链路上心跳证明仍新鲜，成员 3 保持在线")
    let member3View = projProject(net, m3).view
    let local3 = projMember(member3View, 3)!
    check(local3.presence.state == "online" && projMember(member3View, 1)?.presence.evidence == "freshHeartbeat" && member3View.stale == false,
          "P5 投影：成员 3 本机视角下房主证据仍新鲜，视图不过期")
    check(local3.roomLinks.map { "\($0.kind):\($0.state)" }.sorted() == ["ethernet:available", "wifi:down"],
          "P5 投影：成员 3 本机条目同样呈现以太网可用、Wi-Fi down")

    // 同类链路换新实例：旧实例被替换为 down，新实例可用，对外只保留一条可用以太网。
    net.addPath(m3, .ethernet)
    net.advance(0.2)
    let afterReplace = projProject(net, projHost).view
    let replaced3 = projMember(afterReplace, 3)!
    check(projLinks(replaced3, "ethernet").count == 1 && projLinks(replaced3, "ethernet").first?.state == "available",
          "P5 投影：同类链路替换后只呈现新一代可用实例，被替换的旧 down 实例不再对外呈现")
    check(net.nodes[projHost]!.pathSnapshots(for: m3).filter { $0.link.kind == .ethernet }.count == 2,
          "P5 投影夹具：注册表确实保留了两代以太网实例（旧 down、新 available）")

    // 全部链路退出：成员 5 仅有的蓝牙断开 → 路径 down、离线、Ready 撤掉。
    let m5 = projMember(5)
    net.hostApply { $0.assigning(m5, to: .red3) }
    net.memberSend(m5, .ready, .readyRequest(true))
    net.step()
    check(projMember(projProject(net, projHost).view, 5)?.ready == true, "P5 投影夹具：成员 5 已分配并 Ready")
    for path in net.hostPaths(for: m5, kind: .bluetooth) { net.dropPath(host: path) }
    let afterAllExit = projProject(net, projHost)
    let member5 = projMember(afterAllExit.view, 5)!
    check(member5.roomLinks.map(\.state) == ["down"] && member5.presence.state == "offline" && member5.ready == false,
          "P5 投影：全部链路退出后路径 down、成员离线、Ready 撤掉")
    check(projHas(afterAllExit.diagnostics) {
        if case .peerOffline(let id, let reason) = $0 { return id == m5 && reason == .allLinksLost }; return false
    }, "P5 投影：诊断记录成员 5 因全部链路丢失离线")
    check(afterAllExit.view.stale == false, "P5 投影：单个成员失联不使房主整体视图过期")
    let member5View = projProject(net, m5)
    check(member5View.view.stale == true && !member5View.hostFresh
            && projMember(member5View.view, 1)?.presence.state == "unknown"
            && projMember(member5View.view, 2)?.presence.state == "unknown"
            && projMember(member5View.view, 5)?.presence.state == "online",
          "P5 投影：成员 5 本机视角下房主证据失效 → 整体过期、远端全部 unknown，本机仍 online / localDirect")
    check(projMember(member5View.view, 1)?.roomLinks.allSatisfy { $0.state == "down" && $0.stale } == true,
          "P5 投影：房主失联时远端路径一律 down + stale")
    net.pollAll()
    check(projComparable(projProject(net, projHost).view) == projComparable(afterAllExit.view),
          "P5 投影：全部链路退出场景下 poll 前后视图一致")

    // 心跳过期但普通报文持续到达：成员 2 停止心跳、持续发日志。
    let m2 = projMember(2)
    net.silent.insert(m2)
    for _ in 0..<12 {
        net.step()
        net.memberSend(m2, .log, .data(Data("diag".utf8)))
    }
    let afterOrdinaryOnly = projProject(net, projHost)
    let member2 = projMember(afterOrdinaryOnly.view, 2)!
    check(member2.presence.state == "offline" && member2.ready == false,
          "P5 投影：普通报文持续到达不能刷新在线证明，成员 2 因心跳过期离线")
    check((net.nodes[projHost]!.pathSnapshots(for: m2).first?.lastPacketAt ?? -1) == net.now,
          "P5 投影夹具：注册表 lastPacketAt 确实被普通报文刷新到当前时刻（只用于诊断）")
    check(projHas(afterOrdinaryOnly.diagnostics) {
        if case .peerOffline(let id, let reason) = $0 { return id == m2 && reason == .heartbeatExpired }; return false
    }, "P5 投影：诊断记录成员 2 心跳过期")
    check(projLinks(member2, "ethernet").first?.state == "available",
          "P5 投影：套接字仍关联时路径保持 available，在线性只看心跳证明")

    // 状态未确认（没有任何报文）：对端状态确认期限先于失联期限到期，只读判定同样离线。
    var quiet = MatchRoomMultilinkAggregator(roomID: projRoomID, localMemberID: projHost,
                                             localMembershipID: projMembership(projHost), localAttachmentID: 1,
                                             timings: projTimings(), queueLimits: projLimits(), dedupWindow: 64)
    _ = quiet.updateAuthoritativeState(ProjMSRM.State.initial(memberIDs: [projHost, m2])!, at: 0)
    _ = quiet.addPeer(memberID: m2, membershipID: projMembership(m2), attachmentID: 1, at: 0)
    _ = quiet.registerLink(ProjLinkID(memberID: m2, kind: .ethernet, instanceID: 1), at: 0)
    let quietProjection = RoomV2StateProjector.project(quiet, at: 0.5, context: projContext(net, viewer: projHost))
    check(projMember(quietProjection.view, 2)?.presence.state == "offline"
            && projHas(quietProjection.diagnostics) {
                if case .peerOffline(_, let reason) = $0 { return reason == .stateUnconfirmed }; return false
            },
          "P5 投影：状态确认期限到期（尚无心跳过期）时只读判定为 stateUnconfirmed 离线")
    let polled = quiet.poll(at: 0.5)
    check(polled.contains { if case .peerOffline(let id, let reason) = $0 { return id == m2 && reason == .stateUnconfirmed }; return false },
          "P5 投影：汇聚器 poll 给出同一结论（只读镜像与 poll 规则一致）")

    p3AdapterProjectionLinksLossRecoveryTests()
}

// MARK: 4. protocolConflict 与状态指纹不一致（覆盖项 7）

func roomStatusContractP2ProjectionConflictTests() {
    // A. 房主已推进权威状态但成员尚未采纳：双方心跳指纹不一致，两个视角都退化。
    let mismatch = ProjNet(memberCount: 2)
    let m3 = projMember(3)
    mismatch.hostApply { $0.assigning(projMember(2), to: .red2) }
    var silentHost = mismatch.nodes[projHost]!
    _ = silentHost.updateAuthoritativeState(silentHost.confirmedState!.assigning(m3, to: .blue1)!, at: mismatch.now)
    mismatch.nodes[projHost] = silentHost
    mismatch.step()
    let hostSide = projProject(mismatch, projHost)
    let hostSide3 = projMember(hostSide.view, 3)!
    check(hostSide3.presence.state == "unknown" && hostSide3.presence.evidence == "unavailable" && hostSide3.ready == false && !hostSide3.presence.stale,
          "P5 投影：房主视角下指纹不一致的成员 3 presence 退化为 unknown，Ready 被清")
    check(projLinks(hostSide3, "ethernet").first?.state == "available",
          "P5 投影：指纹不一致只影响在线性判定，路径本身仍是真实 available")
    check(projHas(hostSide.diagnostics) { if case .presenceUnconfirmed(let id) = $0 { return id == m3 }; return false },
          "P5 投影：诊断记录成员 3 presence 无法确认")
    let memberSide = projProject(mismatch, m3)
    check(!memberSide.hostFresh && memberSide.view.stale, "P5 投影：指纹不一致时成员 3 的房主证据判为失效，视图过期")
    check(projMember(memberSide.view, 1)?.presence.state == "unknown" && projMember(memberSide.view, 1)?.presence.evidence == "staleReport"
            && projMember(memberSide.view, 1)?.presence.stale == true,
          "P5 投影：成员 3 视角下房主 presence 退化为 unknown / staleReport")
    check(projHas(memberSide.diagnostics) { if case .hostPresenceUnconfirmed = $0 { return true }; return false },
          "P5 投影：诊断记录房主 presence 无法确认")
    check(projMember(memberSide.view, 3)?.presence.state == "online" && projMember(memberSide.view, 3)?.ready == false,
          "P5 投影：指纹不一致时本机仍 online，但 Ready 已被清")
    mismatch.broadcast()
    mismatch.advance(0.3)
    let recovered = projProject(mismatch, m3)
    check(recovered.hostFresh && recovered.view.stale == false && projMember(recovered.view, 1)?.presence.state == "online",
          "P5 投影：采纳完整快照、心跳恢复一致后房主证据恢复")
    check(projMember(projProject(mismatch, projHost).view, 3)?.presence.state == "online",
          "P5 投影：房主视角下成员 3 恢复在线")

    // B. 同键不同载荷 → 协议冲突终结房间，protocolConflict 对外为 unknown。
    let conflict = ProjNet(memberCount: 2)
    let cm2 = projMember(2)
    let first = conflict.memberSend(cm2, .log, .data(Data("first".utf8)))
    guard case .accepted(let firstMessage)? = first.first(where: { if case .accepted = $0 { return true }; return false }) else {
        check(false, "P5 投影夹具：成员 2 的首份日志被房主采纳")
        return
    }
    var conflictingMessage = firstMessage
    conflictingMessage.body = .data(Data("second".utf8))
    let effects = conflict.injectToHost(projEncode(.ordinary(conflictingMessage)), from: cm2, kind: .wifi)
    check(effects.contains { if case .roomTerminated(let reason) = $0 { return reason == .messageConflict }; return false },
          "P5 投影夹具：同键不同载荷经生产汇聚器判定协议冲突并终结房间\n effects=\(effects.map { String(describing: $0) }.joined(separator: " | "))\n first=\(firstMessage.key) \(String(describing: firstMessage.body))\n trace=\(conflict.trace.suffix(6).joined(separator: " | "))")
    let conflictProjection = projProject(conflict, projHost)
    let conflictView = conflictProjection.view
    check(projMember(conflictView, 2)?.presence.state == "unknown" && projMember(conflictView, 3)?.presence.state == "unknown"
            && projMember(conflictView, 2)?.presence.stale == false,
          "P5 投影：协议冲突后成员 presence 对外为 unknown")
    check(projHas(conflictProjection.diagnostics) { if case .roomTerminated(.messageConflict) = $0 { return true }; return false },
          "P5 投影：诊断保留协议冲突原因")
    check(projHas(conflictProjection.diagnostics) { if case .presenceProtocolConflict(let id) = $0 { return id == cm2 }; return false },
          "P5 投影：诊断记录 protocolConflict → unknown 的映射")
    check(projMember(conflictView, 2)!.roomLinks.allSatisfy { $0.state == "protocolConflict" }
            && projMember(conflictView, 2)!.roomLinks.count == 3,
          "P5 投影：冲突成员的三条路径保留 protocolConflict 真实状态")
    check(conflictView.members.allSatisfy { !$0.ready }, "P5 投影：房间终结后没有任何 Ready")
    // 其余成员：终态 abort / snapshot / 终态拒绝经各路径写完后，protocolConflict 路径按 P2 排空生命周期转入 down。
    check(projMember(conflictView, 3)!.roomLinks.count == 3 && projMember(conflictView, 3)!.roomLinks.allSatisfy { $0.state == "down" },
          "P5 投影：房间终结时其余成员的路径先进入 protocolConflict，终态帧写完后排空为 down（跟随 P2 真实状态）")
    check(projHas(conflictProjection.diagnostics) {
        if case .linkProtocolConflict(let id, _, _) = $0 { return id == cm2 }; return false
    }, "P5 投影：诊断保留处于 protocolConflict 的路径（冲突成员）")
    check(projMember(conflictView, 1)?.presence.state == "online" && projMember(conflictView, 1)?.presence.evidence == "localDirect",
          "P5 投影：房间终结时房主本机 presence 仍是本机直接事实")

    // 成员 3 收到终态拒绝后自行终结：房主证据失效，全部远端 unknown。
    let member3Projection = projProject(conflict, projMember(3))
    check(!member3Projection.hostFresh && member3Projection.view.stale, "P5 投影：成员 3 终结后房主证据失效，视图过期")
    check(projHas(member3Projection.diagnostics) { if case .roomTerminated(.inconsistentState) = $0 { return true }; return false },
          "P5 投影：成员 3 侧诊断同样保留终结原因（终态拒绝 inconsistentState）")
    check(member3Projection.view.members.allSatisfy { $0.memberID == 3 || $0.presence.state == "unknown" },
          "P5 投影：成员 3 视角下除本机外全部 unknown")

    p3AdapterProjectionTerminatedAndStoppedTests()
}

// MARK: 5. 房主失联后全部远端证据退化（覆盖项 8）

func roomStatusContractP2ProjectionHostLossTests() {
    let net = ProjNet(memberCount: 2)
    let m3 = projMember(3)
    // 成员 3 曾收过房主的锁存报告（模拟经房主转发 / P4 整理的报告），之后房主静默。
    let hostReport = RoomV2PeerReportInput(
        robot: RoomV2RobotInput(connection: .connected, linkKind: .ethernet),
        emergency: RoomV2EmergencyInput(state: .latched, originMemberID: 2, incidentSequence: 4, lastKnownState: .latched),
        reportedAt: nil)
    func projectMember3() -> RoomV2Projection {
        projProject(net, m3, projContext(net, viewer: m3, extraReports: [projHost: hostReport]))
    }
    let before = projectMember3()
    let beforeHost = projMember(before.view, 1)!
    check(before.hostFresh && before.view.stale == false, "P5 投影：房主静默前成员 3 的房主证据新鲜")
    check(beforeHost.robot.connection == "connected" && beforeHost.robot.evidence == "hostReport" && !beforeHost.robot.stale
            && beforeHost.emergency.state == "latched" && beforeHost.emergency.evidence == "hostReport" && !beforeHost.emergency.stale,
          "P5 投影：房主在线时其报告按 hostReport 呈现（机器人已连接、急停已锁存）")

    net.silent.insert(projHost)
    net.advance(0.9)
    let after = projectMember3()
    let afterHost = projMember(after.view, 1)!
    let afterOther = projMember(after.view, 2)!
    check(!after.hostFresh && after.view.stale, "P5 投影：房主心跳过期后成员 3 的房主证据失效（未调用 poll）")
    check(afterHost.presence.state == "unknown" && afterHost.presence.evidence == "staleReport" && afterHost.presence.stale,
          "P5 投影：房主 presence 退化为 unknown / staleReport，绝不保持绿色在线")
    check(afterOther.presence.state == "unknown" && afterOther.presence.evidence == "staleReport" && afterOther.presence.stale,
          "P5 投影：房主失联后其他远端成员一律退化，不保留在线")
    check(afterHost.robot.connection == "unknown" && afterHost.robot.linkKind == "unknown"
            && afterHost.robot.evidence == "staleReport" && afterHost.robot.stale,
          "P5 投影：房主失联后其机器人连接退化为 unknown / staleReport")
    check(afterHost.emergency.state == "unknown" && afterHost.emergency.evidence == "staleReport" && afterHost.emergency.stale
            && afterHost.emergency.lastKnownState == "latched" && afterHost.emergency.originMemberID == 2
            && afterHost.emergency.incidentSequence == "4",
          "P5 投影：房主失联后急停只能显示 unknown + 最后已知 latched，事件键保留，绝不写成已解除")
    check(afterHost.roomLinks.allSatisfy { $0.state == "down" && $0.stale }, "P5 投影：房主失联时成员 3 到房主的路径全部 down + stale")
    let local3 = projMember(after.view, 3)!
    check(local3.presence.state == "online" && local3.presence.evidence == "localDirect" && !local3.presence.stale,
          "P5 投影：房主失联不影响本机 presence（online / localDirect）")
    check(projHas(after.diagnostics) { if case .hostUnreachable(let reason) = $0 { return reason == .heartbeatExpired }; return false },
          "P5 投影：诊断记录房主因心跳过期不可达")

    // 本机直接事实不随房主失联退化。
    let latchedObservation = RoomLocalObservation(robotCommState: "connected", localEstopLatched: true, updatedAtMs: nil)
    let latchedView = projProject(net, m3, projContext(net, viewer: m3, observation: latchedObservation,
                                                       extraReports: [projHost: hostReport])).view
    let localLatched = projMember(latchedView, 3)!
    check(localLatched.robot.connection == "connected" && localLatched.robot.evidence == "localDirect" && !localLatched.robot.stale,
          "P5 投影：房主失联时本机机器人连接仍是本机直接事实")
    check(localLatched.emergency.state == "latched" && localLatched.emergency.evidence == "localDirect"
            && !localLatched.emergency.stale && localLatched.emergency.originMemberID == 3,
          "P5 投影：房主失联时本机急停锁存仍是本机直接事实（失联不解释为解除）")
    check(latchedView.stale == true, "P5 投影：本机事实清晰不代表房主证据恢复，整体仍过期")

    net.pollAll()
    check(projComparable(projectMember3().view) == projComparable(after.view), "P5 投影：房主失联场景下 poll 前后视图一致")

    // 重连后恢复：经生产重连流程拿回身份，房主证据重新有效，Ready 仍不恢复。
    net.silent.remove(projHost)
    check(net.rejoin(m3, attachmentID: 2), "P5 投影夹具：成员 3 经生产重连流程拿回身份")
    net.advance(0.3)
    let rejoined = projProject(net, m3)
    check(rejoined.hostFresh && rejoined.view.stale == false && projMember(rejoined.view, 1)?.presence.state == "online",
          "P5 投影：重连后房主证据恢复、视图不过期")
    check(projMember(rejoined.view, 3)?.ready == false, "P5 投影：重连后本机仍未 Ready")
}

// MARK: 6. 机器人状态独立（覆盖项 9）

func roomStatusContractP2ProjectionRobotTests() {
    let net = ProjNet(memberCount: 3)
    let m2 = projMember(2)
    let m3 = projMember(3)

    // 本机机器人：只来自本机直接观测；物理介质没有可信来源时保持 unknown。
    let idleHost = projMember(projProject(net, projHost).view, 1)!
    check(idleHost.robot.connection == "disconnected" && idleHost.robot.evidence == "localDirect" && idleHost.robot.linkKind == "unknown",
          "P5 投影：本机机器人未连接来自本机观测，介质 unknown")
    let connectedObservation = RoomLocalObservation(robotCommState: "connected", localEstopLatched: false, updatedAtMs: nil)
    let connectedHost = projMember(projProject(net, projHost, projContext(net, viewer: projHost, observation: connectedObservation)).view, 1)!
    check(connectedHost.robot.connection == "connected" && connectedHost.robot.linkKind == "unknown" && connectedHost.robot.evidence == "localDirect" && !connectedHost.robot.stale,
          "P5 投影：本机机器人已连接来自本机观测，介质没有来源就保持 unknown")
    let withMedium = projMember(projProject(net, projHost, projContext(net, viewer: projHost, observation: connectedObservation,
                                                                        localRobotLinkKind: .wifi)).view, 1)!
    check(withMedium.robot.linkKind == "wifi", "P5 投影：本机介质只在调用方给出可信来源时输出")

    // 房间在线、已分配、Ready、三路链路齐全，但没有机器人报告 → 仍是 unknown。
    net.hostApply { $0.assigning(m2, to: .red2) }
    net.memberSend(m2, .ready, .readyRequest(true))
    net.step()
    let readyProjection = projProject(net, projHost)
    let ready2 = projMember(readyProjection.view, 2)!
    check(ready2.ready == true && ready2.presence.state == "online" && ready2.roomLinks.count == 3
            && ready2.robot.connection == "unknown" && ready2.robot.evidence == "unavailable",
          "P5 投影：房间在线 + Ready + 三路链路不能推导机器人已连接")
    check(projHas(readyProjection.diagnostics) { if case .peerReportUnavailable(let id) = $0 { return id == m2 }; return false },
          "P5 投影：诊断指出在线对端尚无安全报告")

    // 远端报告：成员 2 报告机器人已连接（Wi-Fi）。
    net.memberSend(m2, .safetyState, .safetyReport(ProjMSRM.SafetyReport(robotConnection: .connected, robotLinkKind: .wifi, emergency: .notLatched)))
    var reported2 = projMember(projProject(net, projHost).view, 2)!
    check(reported2.robot.connection == "connected" && reported2.robot.linkKind == "wifi"
            && reported2.robot.evidence == "hostReport" && !reported2.robot.stale,
          "P5 投影：远端机器人已连接按实际报告呈现为 hostReport")
    net.memberSend(m2, .safetyState, .safetyReport(ProjMSRM.SafetyReport(robotConnection: .disconnected, robotLinkKind: .unknown, emergency: .notLatched)))
    reported2 = projMember(projProject(net, projHost).view, 2)!
    check(reported2.robot.connection == "disconnected" && reported2.robot.linkKind == "unknown" && reported2.robot.evidence == "hostReport",
          "P5 投影：远端报告断开后按报告呈现 disconnected，介质 unknown")
    net.memberSend(m2, .safetyState, .safetyReport(ProjMSRM.SafetyReport(robotConnection: .unknown, robotLinkKind: .ethernet, emergency: .notLatched)))
    reported2 = projMember(projProject(net, projHost).view, 2)!
    check(reported2.robot.connection == "unknown" && reported2.robot.linkKind == "unknown" && reported2.robot.evidence == "unavailable",
          "P5 投影：对端自报 unknown 时不拿介质字段补出连接状态")

    // 对端失联后报告过期 → staleReport。
    net.memberSend(m2, .safetyState, .safetyReport(ProjMSRM.SafetyReport(robotConnection: .connected, robotLinkKind: .ethernet, emergency: .notLatched)))
    net.silent.insert(m2)
    net.advance(0.9)
    let expired2 = projMember(projProject(net, projHost).view, 2)!
    check(expired2.presence.state == "offline" && expired2.robot.connection == "unknown" && expired2.robot.evidence == "staleReport" && expired2.robot.stale,
          "P5 投影：对端失联后其机器人报告退化为 unknown / staleReport")

    // 报告时效：调用方显式给出时效上限时，对端仍在线但报告超期同样过期；不给上限则只看在线性。
    net.silent.remove(m2)
    net.pollAll()   // 房主会话层先确认失联并清 Ready，重连确认才被生产汇聚器接受
    _ = net.rejoin(m2, attachmentID: 2)
    net.advance(0.3)
    net.memberSend(m3, .safetyState, .safetyReport(ProjMSRM.SafetyReport(robotConnection: .connected, robotLinkKind: .ethernet, emergency: .notLatched)))
    let freshReport = projProject(net, projHost, projContext(net, viewer: projHost, reportLifetime: 0.5)).view
    check(projMember(freshReport, 3)?.robot.connection == "connected" && projMember(freshReport, 3)?.robot.evidence == "hostReport",
          "P5 投影：时效内的报告按 hostReport 呈现")
    net.advance(0.6)
    let agedWithLifetime = projProject(net, projHost, projContext(net, viewer: projHost, reportLifetime: 0.5))
    check(projMember(agedWithLifetime.view, 3)?.presence.state == "online"
            && projMember(agedWithLifetime.view, 3)?.robot.connection == "unknown"
            && projMember(agedWithLifetime.view, 3)?.robot.evidence == "staleReport",
          "P5 投影：显式时效上限到期后，对端仍在线但报告已过期")
    check(projHas(agedWithLifetime.diagnostics) { if case .peerReportExpired(let id) = $0 { return id == m3 }; return false },
          "P5 投影：诊断记录报告过期")
    let agedNoLifetime = projProject(net, projHost).view
    check(projMember(agedNoLifetime, 3)?.robot.connection == "connected" && projMember(agedNoLifetime, 3)?.robot.evidence == "hostReport",
          "P5 投影：不给时效上限时只按对端在线性判定（没有擅自设置默认时效）")

    // 成员 3 的视角：成员 2 已分配、Ready、在线，机器人依然没有来源。
    let member3View = projProject(net, m3).view
    let seenFrom3 = projMember(member3View, 2)!
    check(seenFrom3.robot.connection == "unknown" && seenFrom3.robot.linkKind == "unknown",
          "P5 投影：成员端对非房主成员的机器人没有可核实的来源，保持 unknown（不因其在线 / Ready 推导）")
}

// MARK: 7. 全场急停：本机锁存 / 远端报告 / 过期报告 / 完全未知（覆盖项 10）

func roomStatusContractP2ProjectionEmergencyTests() {
    let net = ProjNet(memberCount: 3)
    let m2 = projMember(2)
    let m3 = projMember(3)
    let m4 = projMember(4)
    let latchedObservation = RoomLocalObservation(robotCommState: "idle", localEstopLatched: true, updatedAtMs: nil)

    // 1) 完全未知：没有任何来源。
    let initial = projProject(net, projHost).view
    check(projMember(initial, 1)?.emergency.state == "notLatched" && projMember(initial, 1)?.emergency.evidence == "localDirect",
          "P5 投影：本机未锁存是本机直接事实")
    check([2, 3, 4].allSatisfy { id in
        let entry = projMember(initial, UInt32(id))!
        return entry.emergency.state == "unknown" && entry.emergency.evidence == "unavailable"
            && entry.emergency.lastKnownState == nil && entry.emergency.originMemberID == nil
            && entry.emergency.incidentSequence == nil && !entry.emergency.stale
    }, "P5 投影：没有报告的远端急停完全未知，不编造 lastKnownState 或事件键")

    // 2) 本机直接锁存（CoreBridge 事实），没有安全适配层的事件键。
    let localLatched = projMember(projProject(net, projHost, projContext(net, viewer: projHost, observation: latchedObservation)).view, 1)!
    check(localLatched.emergency.state == "latched" && localLatched.emergency.evidence == "localDirect"
            && localLatched.emergency.originMemberID == 1 && localLatched.emergency.incidentSequence == nil && !localLatched.emergency.stale,
          "P5 投影：本机锁存为 latched / localDirect，发起成员是本机，没有事件键就保持 nil")

    // 3) 本机锁存 + 安全适配层给出的事件键（UInt64 极值原样保留）。
    let keyInput = RoomV2EmergencyInput(state: .latched, originMemberID: 2, incidentSequence: UInt64.max, lastKnownState: .latched)
    let keyed = projMember(projProject(net, projHost, projContext(net, viewer: projHost, observation: latchedObservation,
                                                                  localEmergency: keyInput)).view, 1)!
    check(keyed.emergency.state == "latched" && keyed.emergency.evidence == "localDirect"
            && keyed.emergency.originMemberID == 2 && keyed.emergency.incidentSequence == "18446744073709551615",
          "P5 投影：originMemberID / incidentSequence 来自已验证的事件键，UInt64 极值用十进制字符串保真")

    // 4) 远端报告：成员 3 发起全场急停，真实 Incident 经生产汇聚器验证、房主锁存并转发。
    net.triggerEmergency(m3, sequence: 7)
    guard let hostLatch = net.latches[projHost], net.latches[m4] == hostLatch else {
        check(false, "P5 投影夹具：房主与成员 4 都收到同一有效急停事件")
        return
    }
    check(hostLatch.originMemberID == m3 && hostLatch.incidentSequence == 7, "P5 投影夹具：事件键为（成员 3，序号 7）")
    // 上下文每次重建：报告目录是值拷贝，必须包含此后到达的成员报告。
    func hostContext() -> RoomV2ProjectionContext {
        projContext(net, viewer: projHost, observation: latchedObservation,
                    localEmergency: RoomV2EmergencyInput(state: .latched, originMemberID: 3, incidentSequence: 7, lastKnownState: .latched),
                    extraReports: [m3: RoomV2PeerReportInput(
                        robot: nil,
                        emergency: RoomV2EmergencyInput(state: .latched, originMemberID: 3, incidentSequence: 7, lastKnownState: .latched),
                        reportedAt: net.now)])
    }
    let hostView = projProject(net, projHost, hostContext()).view
    let hostLocal = projMember(hostView, 1)!
    let origin3 = projMember(hostView, 3)!
    check(hostLocal.emergency.state == "latched" && hostLocal.emergency.evidence == "localDirect"
            && hostLocal.emergency.originMemberID == 3 && hostLocal.emergency.incidentSequence == "7",
          "P5 投影：房主本机锁存保留事件来源成员与序号")
    check(origin3.emergency.state == "latched" && origin3.emergency.evidence == "hostReport" && !origin3.emergency.stale
            && origin3.emergency.lastKnownState == "latched" && origin3.emergency.originMemberID == 3 && origin3.emergency.incidentSequence == "7",
          "P5 投影：发起端成员 3 的锁存报告按 hostReport 呈现并带事件键")
    check([2, 4].allSatisfy { id in
        let entry = projMember(hostView, UInt32(id))!
        return entry.emergency.state == "unknown" && entry.emergency.evidence == "unavailable"
    }, "P5 投影：尚未报告的其他成员保持 unknown（收到急停不等于已确认别人锁存）")

    // 成员 4 的视角：本机经房主转发锁存（事件键来自转发的事件），对房主没有报告。
    let member4View = projProject(net, m4, projContext(net, viewer: m4, observation: latchedObservation,
                                                       localEmergency: RoomV2EmergencyInput(state: .latched, originMemberID: 3, incidentSequence: 7))).view
    check(projMember(member4View, 4)?.emergency.state == "latched" && projMember(member4View, 4)?.emergency.evidence == "localDirect"
            && projMember(member4View, 4)?.emergency.originMemberID == 3,
          "P5 投影：成员 4 本机锁存是直接事实，来源成员 3")
    check(projMember(member4View, 3)?.emergency.state == "unknown" && projMember(member4View, 3)?.emergency.evidence == "unavailable",
          "P5 投影：成员端对非房主成员没有报告来源时保持 unknown，不因转发事件推断对方已锁存")

    // 5) 对端未锁存报告不得改变本机锁存。
    net.memberSend(m2, .safetyState, .safetyReport(ProjMSRM.SafetyReport(robotConnection: .connected, robotLinkKind: .ethernet, emergency: .notLatched)))
    let afterNotLatched = projProject(net, projHost, hostContext()).view
    check(projMember(afterNotLatched, 1)?.emergency.state == "latched" && projMember(afterNotLatched, 1)?.emergency.evidence == "localDirect",
          "P5 投影：对端 notLatched 报告不改变本机锁存")
    check(projMember(afterNotLatched, 2)?.emergency.state == "notLatched" && projMember(afterNotLatched, 2)?.emergency.evidence == "hostReport",
          "P5 投影：对端自报未锁存只作展示数据（hostReport）")

    // 6) 过期报告：发起端失联 → 只能显示 unknown + 最后已知 latched，事件键保留。
    for kind in ProjKind.allCases { for path in net.hostPaths(for: m3, kind: kind) { net.dropPath(host: path) } }
    let expired = projProject(net, projHost, hostContext()).view
    let expired3 = projMember(expired, 3)!
    check(expired3.emergency.state == "unknown" && expired3.emergency.evidence == "staleReport" && expired3.emergency.stale
            && expired3.emergency.lastKnownState == "latched" && expired3.emergency.originMemberID == 3 && expired3.emergency.incidentSequence == "7",
          "P5 投影：对端失联后急停退化为 unknown / staleReport，最后已知 latched 与事件键保留")
    check(projMember(expired, 1)?.emergency.state == "latched", "P5 投影：对端失联同样不解除本机锁存")
    let raw = projJSON(expired)
    let rawMembers = raw["members"] as? [[String: Any]] ?? []
    if let raw3 = rawMembers.first(where: { ($0["memberID"] as? Int) == 3 }), let rawEmergency = raw3["emergency"] as? [String: Any] {
        check((rawEmergency["state"] as? String) == "unknown" && (rawEmergency["stale"] as? Bool) == true
                && (rawEmergency["lastKnownState"] as? String) == "latched" && (rawEmergency["incidentSequence"] as? String) == "7",
              "P5 投影 JSON：过期急停为 unknown + stale，不出现 notLatched")
        check(Set(rawEmergency.keys) == ["state", "evidence", "originMemberID", "incidentSequence", "updatedAtMs", "stale", "lastKnownState"],
              "P5 投影 JSON：急停对象键集合与既有契约一致（无远程复位 / 清除字段）")
    } else {
        check(false, "P5 投影 JSON：成员 3 的急停对象存在")
    }
}

// MARK: 8. UInt64 极值、成员 ID 边界、空房间、身份切换、缺来源输入（覆盖项 11）

func roomStatusContractP2ProjectionBoundaryTests() {
    let context = projContext(ProjNet(memberCount: 0), viewer: projHost)

    // A. UInt64 极值与 UInt32 成员号上界：房间标识 / revision / 事件序号 / 墙钟锚点都无损。
    let extremeRoom = MatchRoomID(rawValue: UInt64.max)
    let extremeMember = MatchRoomMemberID(rawValue: UInt32.max)
    var extreme = MatchRoomMultilinkAggregator(roomID: extremeRoom, localMemberID: projHost,
                                               localMembershipID: projMembership(projHost), localAttachmentID: UInt64.max - 1,
                                               timings: projTimings(), queueLimits: projLimits(), dedupWindow: 64)
    _ = extreme.updateAuthoritativeState(ProjMSRM.State.initial(memberIDs: [projHost, extremeMember], revision: UInt64.max)!, at: 0)
    _ = extreme.addPeer(memberID: extremeMember, membershipID: projMembership(extremeMember), attachmentID: UInt64.max, at: 0)
    _ = extreme.registerLink(ProjLinkID(memberID: extremeMember, kind: .ethernet, instanceID: 1), at: 0)
    let extremeReport = RoomV2PeerReportInput(
        robot: nil, emergency: RoomV2EmergencyInput(state: .latched, originMemberID: UInt32.max, incidentSequence: UInt64.max, lastKnownState: .latched),
        reportedAt: 0)
    var extremeContext = projContext(ProjNet(memberCount: 0), viewer: projHost, wallClock: false)
    extremeContext = RoomV2ProjectionContext(
        localObservation: context.localObservation,
        localDisplayName: "Host", localDeviceID: projDeviceID(projHost), localOS: projOS(projHost), roomCode: "999999",
        wallClockMs: UInt64.max - 1000,
        peerDirectory: [extremeMember: RoomV2PeerIdentity(displayName: "Edge", deviceID: projDeviceID(extremeMember))],
        peerReports: [extremeMember: extremeReport])
    let extremeProjection = RoomV2StateProjector.project(extreme, at: 0, context: extremeContext)
    let extremeView = extremeProjection.view
    check(extremeView.roomID == "18446744073709551615" && extremeView.revision == "18446744073709551615",
          "P5 投影：UInt64.max 房间标识与 revision 原样输出为十进制字符串")
    check(extremeView.updatedAtMs == "18446744073709550615", "P5 投影：接近 UInt64.max 的墙钟锚点无损")
    let edge = projMember(extremeView, UInt32.max)!
    check(edge.memberID == UInt32.max && edge.roomLinks.map(\.peerMemberID) == [1] && edge.presence.state == "online"
            && extremeView.members[0].roomLinks.map(\.peerMemberID) == [UInt32.max],
          "P5 投影：UInt32.max 成员号在成员条目与链路对端上都保真")
    check(edge.emergency.state == "latched" && edge.emergency.originMemberID == UInt32.max
            && edge.emergency.incidentSequence == "18446744073709551615",
          "P5 投影：UInt32.max 发起成员号与 UInt64.max 事件序号保真")
    check(edge.presence.updatedAtMs == "18446744073709550615", "P5 投影：对端最后新鲜证明时刻按墙钟锚点换算（t = now）")
    let raw = projJSON(extremeView)
    check((raw["roomID"] as? String) == "18446744073709551615" && (raw["updatedAtMs"] as? String) == "18446744073709550615"
            && ((raw["members"] as? [[String: Any]])?.last?["memberID"] as? NSNumber)?.uint32Value == UInt32.max,
          "P5 投影 JSON：极值经 JSON 往返后仍是精确字符串与 UInt32 数字")

    // B. 没有墙钟锚点：所有 updatedAtMs 为 null，不把单调时钟当时间戳。
    let noClockNet = ProjNet(memberCount: 1)
    let noClockProjection = projProject(noClockNet, projHost, projContext(noClockNet, viewer: projHost, wallClock: false))
    let noClockRaw = projJSON(noClockProjection.view)
    check(noClockRaw["updatedAtMs"] is NSNull
            && noClockProjection.view.members.allSatisfy { $0.presence.updatedAtMs == nil }
            && projHas(noClockProjection.diagnostics) { if case .wallClockUnavailable = $0 { return true }; return false },
          "P5 投影：没有墙钟锚点时 updatedAtMs 一律 null 并记诊断")
    check(noClockNet.nodes[projHost]!.localSnapshot.lastFreshPeerAt == nil
            && noClockNet.nodes[projHost]!.peerSnapshot(for: projMember(2))!.lastFreshPeerAt == noClockNet.now,
          "P5 投影夹具：汇聚器确实持有单调时钟读数，但投影没有把它当成时间戳输出")

    // C. 空房间：只有房主一人，没有链路，也没有过期。
    let empty = projProject(ProjNet(memberCount: 0), projHost)
    check(empty.view.members.map(\.memberID) == [1] && empty.view.members[0].roomLinks.isEmpty
            && empty.view.stale == false && empty.view.members[0].isHost,
          "P5 投影：空房间只有房主一条成员记录，没有链路")

    // D. 尚无权威状态 / 时钟非法：视图退回 idle，不编造任何成员。
    let virgin = MatchRoomMultilinkAggregator(roomID: projRoomID, localMemberID: projHost,
                                              localMembershipID: projMembership(projHost), localAttachmentID: 1,
                                              timings: projTimings(), queueLimits: projLimits(), dedupWindow: 64)
    let noState = RoomV2StateProjector.project(virgin, at: 0, context: context)
    check(noState.view == .idle && noState.input == nil && noState.diagnostics == [.noAuthoritativeState],
          "P5 投影：没有权威状态时视图为 idle，input 为 nil，并记 noAuthoritativeState")
    let badClock = RoomV2StateProjector.project(virgin, at: .nan, context: context)
    check(badClock.view == .idle && badClock.diagnostics == [.invalidClock], "P5 投影：时钟读数非法时视图为 idle 并记 invalidClock")

    // E. 身份切换：同一台电脑先后在两个房间担当不同身份，视图只反映当前房间。
    let roomA = ProjNet(memberCount: 2)
    let roomB = ProjNet(roomID: MatchRoomID(rawValue: 42), memberCount: 3)
    let asHost = projProject(roomA, projHost).view
    let asMember = projProject(roomB, projMember(4)).view
    check(asHost.roomID == "81985529216486895" && asHost.localMemberID == 1 && asHost.members.count == 3
            && asMember.roomID == "42" && asMember.localMemberID == 4 && asMember.members.count == 4,
          "P5 投影：身份切换后视图只反映当前房间与当前成员号")
    check(asMember.members.filter { $0.presence.evidence == "localDirect" }.map(\.memberID) == [4]
            && asHost.members.filter { $0.presence.evidence == "localDirect" }.map(\.memberID) == [1],
          "P5 投影：身份切换后各视图里只有当前成员号是本机")
    // 同一成员号换新 membership 重新入房：旧身份的 Ready 不带入。
    let m2 = projMember(2)
    roomA.hostApply { $0.assigning(m2, to: .red2) }
    roomA.memberSend(m2, .ready, .readyRequest(true))
    roomA.step()
    check(projMember(projProject(roomA, projHost).view, 2)?.ready == true, "P5 投影夹具：成员 2 旧身份已 Ready")
    var hostA = roomA.nodes[projHost]!
    _ = hostA.updateAuthoritativeState(hostA.confirmedState!.settingReady(false, for: m2)!, at: roomA.now)
    _ = hostA.removePeer(memberID: m2)
    _ = hostA.addPeer(memberID: m2, membershipID: ProjMSRM.MembershipID(uuidString: "20000000-0000-4000-8000-00000000beef")!,
                      attachmentID: 1, at: roomA.now)
    roomA.nodes[projHost] = hostA
    let replaced = projMember(projProject(roomA, projHost).view, 2)!
    check(replaced.ready == false && replaced.station == 1 && replaced.presence.state == "offline"
            && roomA.nodes[projHost]!.peerSnapshot(for: m2)?.presence == .online,
          "P5 投影：同一成员号换新身份后沿用权威站位、不继承旧 Ready；旧路径已随旧身份摘除，尚无路径时不显示在线")
    _ = roomA.addPath(m2, .ethernet)
    let replacedWithPath = projMember(projProject(roomA, projHost).view, 2)!
    check(replacedWithPath.presence.state == "online" && replacedWithPath.ready == false
            && replacedWithPath.roomLinks.map(\.kind) == ["ethernet"],
          "P5 投影：新身份注册路径后恢复在线，Ready 仍为 false")

    // F. 房间码与身份缺来源：房间码输出 null，显示名用占位，设备标识与系统保持未知。
    let plainNet = ProjNet(memberCount: 1)
    let plain = projProject(plainNet, projHost, projContext(plainNet, viewer: projHost, roomCode: nil, identities: false))
    check(plain.view.roomCode == nil && projJSON(plain.view)["roomCode"] is NSNull, "P5 投影：没有房间码来源时输出 null，不补造")
    check(plain.view.members[0].device.displayName == "#1" && plain.view.members[0].device.deviceID == nil
            && plain.view.members[1].device.displayName == "#2" && plain.view.members[1].device.os == .unknown,
          "P5 投影：身份缺来源时显示名用 #<memberID> 占位，设备标识与系统保持未知")
    check(projHas(plain.diagnostics) { if case .localIdentityUnavailable = $0 { return true }; return false }
            && projHas(plain.diagnostics) { if case .peerIdentityUnavailable(let id) = $0 { return id.rawValue == 2 }; return false },
          "P5 投影：诊断指出本机与远端身份都缺来源")

    // G. 权威站位表里没有本机：按本机快照补入并记诊断。
    let absentNet = ProjNet(memberCount: 2)
    let m3 = projMember(3)
    let hostRevision = absentNet.nodes[projHost]!.confirmedState!.revision
    let withoutLocal = ProjMSRM.State.initial(memberIDs: [projHost, projMember(2)], revision: hostRevision + 5)!
    let absentMessage = ProjMSRM.Message(
        direction: .hostToMember,
        key: ProjMSRM.MessageKey(roomID: absentNet.roomID, senderID: projHost, membershipID: projMembership(projHost), attachmentID: 1, messageID: 500),
        kind: .snapshot, revision: withoutLocal.revision, stateFingerprint: withoutLocal.fingerprint, body: .state(withoutLocal))
    let link = absentNet.nodes[m3]!.availableLinks(for: projHost).first!
    _ = absentNet.nodes[m3]!.receive(projEncode(.ordinary(absentMessage)), on: link, at: absentNet.now)
    let absent = projProject(absentNet, m3)
    check(absent.view.members.map(\.memberID) == [1, 2, 3] && absent.view.localMemberID == 3
            && projHas(absent.diagnostics) { if case .localIdentityAbsentFromAuthority = $0 { return true }; return false },
          "P5 投影：权威站位表缺本机时补入本机条目并记诊断")

    // __P5_PART3D__
    p3AdapterProjectionWallClockAndBoundaryTests()
}

// MARK: 9. 同一快照重复投影稳定、状态读取不改变汇聚器行为（覆盖项 14）

func roomStatusContractP2ProjectionReadOnlyTests() {
    let net = ProjNet(memberCount: 3)
    let m2 = projMember(2)
    net.hostApply { $0.assigning(m2, to: .red2) }
    net.memberSend(m2, .ready, .readyRequest(true))
    net.memberSend(m2, .safetyState, .safetyReport(ProjMSRM.SafetyReport(robotConnection: .connected, robotLinkKind: .wifi, emergency: .notLatched)))
    net.step()

    // 值语义：以常量持有汇聚器（编译期保证投影无法调用任何 mutating 接口）。
    let probed = net.nodes[projHost]!
    let control = net.nodes[projHost]!
    let context = projContext(net, viewer: projHost)
    let before = projFingerprint(probed, net.all)
    var first: RoomV2Projection?
    for _ in 0..<8 {
        let projection = RoomV2StateProjector.project(probed, at: net.now, context: context)
        if let first {
            check(projection.view == first.view && projection.input == first.input
                    && projection.diagnostics == first.diagnostics && projection.hostFresh == first.hostFresh,
                  "P5 投影：同一快照重复投影的 input / view / diagnostics 完全一致")
        } else {
            first = projection
        }
    }
    check(projFingerprint(probed, net.all) == before, "P5 投影：反复读取后汇聚器全部可读状态逐字段不变")

    // 之后的同一段输入，投影过的副本与未投影的副本产生相同效果。
    let frame = projEncode(.ordinary(ProjMSRM.Message(
        direction: .memberToHost,
        key: ProjMSRM.MessageKey(roomID: net.roomID, senderID: m2, membershipID: projMembership(m2), attachmentID: 1, messageID: 9_000_000),
        kind: .log, revision: 0, stateFingerprint: 0, body: .data(Data("after".utf8)))))
    let hostLink = net.hostPaths(for: m2, kind: .ethernet).first!
    var probedCopy = probed
    var controlCopy = control
    let probedEffects = probedCopy.receive(frame, on: hostLink, at: net.now)
    let controlEffects = controlCopy.receive(frame, on: hostLink, at: net.now)
    check(probedEffects == controlEffects && projFingerprint(probedCopy, net.all) == projFingerprint(controlCopy, net.all),
          "P5 投影：被投影过的汇聚器对后续输入的行为与未投影副本完全一致")

    // 六个观察者各自重复投影同样稳定，且不推进任何节点的时钟相关状态。
    let networkBefore = net.all.map { projFingerprint(net.nodes[$0]!, net.all) }
    for viewer in net.all {
        let a = projProject(net, viewer)
        let b = projProject(net, viewer)
        check(a.view == b.view && a.diagnostics == b.diagnostics, "P5 投影：观察者 \(viewer.rawValue) 重复投影稳定")
    }
    check(net.all.map { projFingerprint(net.nodes[$0]!, net.all) } == networkBefore,
          "P5 投影：读取全部观察者视图后，六个节点的可读状态都不变")

    p3AdapterProjectionReadOnlyAndReentrancyTests()
}

// MARK: 10. 静态守卫：投影层只读、无网络 / 控制 / 桥接依赖

func roomStatusContractP2ProjectionGuardTests() {
    let root = dsTestsRepoRoot()
    guard let source = try? String(contentsOf: root.appendingPathComponent("Sources/DSCoreFFI/RoomV2StateProjection.swift"),
                                   encoding: .utf8) else {
        check(false, "RoomV2StateProjection.swift is readable")
        return
    }
    for line in source.split(whereSeparator: \.isNewline) where line.hasPrefix("import ") {
        check(["import Foundation", "import DSCore"].contains(String(line)),
              "RoomV2StateProjection.swift only imports Foundation and DSCore (found \(line))")
    }
    let code = source
        .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        .map { line -> String in
            let text = String(line)
            return text.range(of: "//").map { String(text[..<$0.lowerBound]) } ?? text
        }
        .joined(separator: "\n")
    // 远程控制 / 本机控制 / 桥接 / 网络与线程：投影层一律不得出现。
    let forbidden = [
        "resetEmergency", "clearEmergency", "setEnabled", "forceEnable", "triggerEstop", "clearEstop",
        "DSClient", "SafetyGate", "ControlWord", "RadioProbe", "CoreBridge", "MatchRoomBridge", "MatchRoomSafetyAdapter",
        "import AppKit", "import SwiftUI", "DispatchQueue", "Thread", "URLSession", "NWPath", "socket",
    ]
    for symbol in forbidden {
        check(!code.contains(symbol), "RoomV2StateProjection.swift must never reference `\(symbol)`")
    }
    // 汇聚器与 P3 适配器的全部 mutating / 写入入口：投影只读，一个都不许调用。
    let mutatingAPIs = [
        "poll(", "receive(", "send(", "updateAuthoritativeState(", "registerLink(", "removeLink(", "addPeer(", "removePeer(",
        "prepareRejoin(", "cancelRejoin(", "acknowledgeLocalReady(", "acceptRejoin(", "preparePeerRejoin(", "makeRejoin(",
        "makeMessage(", "makeStateMessage(", "makeHeartbeat(", "recordResult(", "failOutbound(", "completeOutbound(",
        "incidentReplayBatch(", "markProtocolConflict(", "registerConnecting(", "markAvailable(", "notePacket(",
        "attach(", "update(", "sendLog(", "sendEmergency(", "replayIncidents(", "stop(",
    ]
    for api in mutatingAPIs {
        check(!code.contains(api), "RoomV2StateProjection.swift must never call the mutating aggregator/adapter API `\(api)`")
    }
    check(code.contains(".projectionSnapshot()"), "RoomV2StateProjection.swift reads P3 adapters strictly via projectionSnapshot()")
    check(!code.contains("mutating") && !code.contains("inout MatchRoomMultilinkAggregator"),
          "RoomV2StateProjection.swift declares no mutating func and never takes the aggregator inout")
    check(code.contains("RoomStateViewBuilder.buildFromV2("), "RoomV2StateProjection.swift builds the view through RoomStateViewBuilder.buildFromV2 only")
    check(!code.contains("RoomViewMember(") && !code.contains("RoomStateView("),
          "RoomV2StateProjection.swift never constructs RoomStateView / RoomViewMember directly (single invariant-enforcing builder)")

    // 静态核对 P3 适配器两个 projectionSnapshot() 只走 engine.read，绝不调用 perform / poll / 断链或写动作。
    if let adapterSource = try? String(contentsOf: root.appendingPathComponent("Sources/DSCore/MatchRoomMultilinkAdapter.swift"),
                                       encoding: .utf8) {
        let adapterLines = adapterSource
            .split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" })
            .map { line -> String in
                let text = String(line)
                return text.range(of: "//").map { String(text[..<$0.lowerBound]) } ?? text
            }
        var bodies: [String] = []
        var idx = 0
        while idx < adapterLines.count {
            if adapterLines[idx].contains("func projectionSnapshot()") {
                var depth = 0
                var sawOpen = false
                var collected: [String] = []
                while idx < adapterLines.count {
                    let line = adapterLines[idx]
                    collected.append(line)
                    for ch in line {
                        if ch == "{" { depth += 1; sawOpen = true }
                        else if ch == "}" { depth -= 1 }
                    }
                    idx += 1
                    if sawOpen && depth == 0 { break }
                }
                bodies.append(collected.joined(separator: "\n"))
            } else {
                idx += 1
            }
        }
        check(bodies.count == 2, "MatchRoomMultilinkAdapter.swift defines exactly 2 projectionSnapshot() methods (host + member, found \(bodies.count))")
        for (offset, body) in bodies.enumerated() {
            check(body.contains("engine.read"), "projectionSnapshot() #\(offset + 1) acquires the single adapter lock via engine.read")
            for forbiddenOp in ["perform(", "poll(", "closeLocked(", "removeLocked(", "enqueueRawLocked(", "closeAll("] {
                check(!body.contains(forbiddenOp),
                      "projectionSnapshot() #\(offset + 1) must stay strictly read-only and never call `\(forbiddenOp)`")
            }
        }
    } else {
        check(false, "MatchRoomMultilinkAdapter.swift is readable")
    }
}

// MARK: 11. v1 旧消费者兼容守卫（覆盖项 12）：固定输入钉住 buildFromV1 的规范化 JSON

/// 规范化 JSON：键排序后的紧凑文本，三平台字节一致，适合做金样本。
private func projCanonicalJSON<T: Encodable>(_ value: T) -> String {
    guard let data = try? JSONEncoder().encode(value),
          let object = try? JSONSerialization.jsonObject(with: data),
          let sorted = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          let text = String(data: sorted, encoding: .utf8) else { return "" }
    return text
}

func roomStatusContractV1CompatGuardTests() {
    let snapshot = MatchRoomSnapshot(
        roomCode: MatchRoomCode("004218")!,
        state: .lobby,
        schedule: MatchRoomSchedule(),
        members: [
            MatchRoomMemberInfo(id: .host, name: "HostMac", station: .red1, isHost: true, isReady: false, editGrants: [], isConnected: true),
            MatchRoomMemberInfo(id: MatchRoomMemberID(rawValue: 2), name: "MemberWin11", station: .red2, isHost: false, isReady: true, editGrants: [], isConnected: true),
            MatchRoomMemberInfo(id: MatchRoomMemberID(rawValue: 3), name: "MemberUbuntu", station: .blue1, isHost: false, isReady: false, editGrants: [], isConnected: false),
        ]
    )
    let observation = RoomLocalObservation(robotCommState: "connected", localEstopLatched: false, updatedAtMs: 9000)
    func v1(role: String, stage: String, link: String, localMemberID: UInt32?) -> RoomStateView {
        RoomStateViewBuilder.buildFromV1(
            roomID: 123, roomCode: "004218", revision: 5, role: role, stage: stage, link: link,
            localMemberID: localMemberID, localDeviceID: "7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f31",
            localOS: RoomViewOS(family: "macOS", version: "15.2", distribution: nil),
            snapshot: snapshot, roomUpdatedAtMs: 5000, localObservation: observation)
    }
    let hostJSON = projCanonicalJSON(v1(role: "host", stage: "hosting", link: "idle", localMemberID: 1))
    let memberLostJSON = projCanonicalJSON(v1(role: "member", stage: "hostLost", link: "waiting", localMemberID: 2))
    check(hostJSON == RoomV2V1Golden.v1Host, "P5 兼容：v1 房主视图规范化 JSON 与基线一致\nACTUAL: \(hostJSON)")
    check(memberLostJSON == RoomV2V1Golden.v1MemberHostLost, "P5 兼容：v1 成员 hostLost 视图规范化 JSON 与基线一致\nACTUAL: \(memberLostJSON)")
    check(v1(role: "none", stage: "idle", link: "idle", localMemberID: nil) == .idle, "P5 兼容：不在房间时 v1 视图仍是 idle")

    // 既有 v2 输入默认行为不变：不带 remoteEvidenceStale 的调用方得到与基线相同的输出。
    let legacyInput = RoomV2StateInput(
        roomID: 777, roomCode: "009900", hostMemberID: 1, localMemberID: 1, revision: 3, updatedAtMs: 1000, hostFresh: true,
        members: [
            RoomV2MemberInput(memberID: 1, deviceID: nil, displayName: "Host", os: .unknown, station: nil, ready: false, presenceState: .online),
            RoomV2MemberInput(memberID: 2, deviceID: nil, displayName: "Peer", os: .unknown, station: .red1, ready: false, presenceState: .offline,
                              emergency: RoomV2EmergencyInput(state: .unknown, lastKnownState: .latched)),
        ],
        localObservation: observation)
    let legacyJSON = projCanonicalJSON(RoomStateViewBuilder.buildFromV2(legacyInput))
    check(legacyJSON == RoomV2V1Golden.legacyV2, "P5 兼容：默认 remoteEvidenceStale = false 时 buildFromV2 规范化 JSON 与基线一致\nACTUAL: \(legacyJSON)")
    let emptyCode = RoomStateViewBuilder.buildFromV2(RoomV2StateInput(
        roomID: 1, roomCode: "", hostMemberID: 1, localMemberID: 1, revision: 0, updatedAtMs: nil, hostFresh: true,
        members: [], localObservation: observation))
    check(emptyCode.roomCode == nil && emptyCode.protocolVersion == "msrm-v2" && emptyCode.source == "v2Authority",
          "P5 兼容：空房间码只在 v2 输入里映射为 null，协议与来源不变")
}

/// 基线：`buildFromV1` 与默认 `buildFromV2` 路径未被 P5 投影改动触及（见提交 diff），这里钉住同一输入的规范化 JSON。
private enum RoomV2V1Golden {
    static let v1Host =
        "{\"localMemberID\":1,\"members\":[{\"device\":{\"deviceID\":\"7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f31\",\"displayName\":\"HostMac\",\"os\":{\"distribution\":null,\"family\":\"macOS\",\"version\":\"15.2\"}},\"emergency\":{\"evidence\":\"localDirect\",\"incidentSequence\":null,\"lastKnownState\":\"notLatched\",\"originMemberID\":null,\"stale\":false,\"state\":\"notLatched\",\"updatedAtMs\":\"9000\"},\"isHost\":true,\"memberID\":1,\"presence\":{\"evidence\":\"localDirect\",\"stale\":false,\"state\":\"online\",\"updatedAtMs\":\"5000\"},\"ready\":false,\"robot\":{\"connection\":\"connected\",\"evidence\":\"localDirect\",\"linkKind\":\"unknown\",\"stale\":false,\"updatedAtMs\":\"9000\"},\"roomLinks\":[{\"kind\":\"lan\",\"peerMemberID\":2,\"stale\":false,\"state\":\"available\",\"updatedAtMs\":\"5000\"},{\"kind\":\"lan\",\"peerMemberID\":3,\"stale\":false,\"state\":\"down\",\"updatedAtMs\":\"5000\"}],\"station\":0},{\"device\":{\"deviceID\":null,\"displayName\":\"MemberWin11\",\"os\":{\"distribution\":null,\"family\":\"unknown\",\"version\":null}},\"emergency\":{\"evidence\":\"unavailable\",\"incidentSequence\":null,\"lastKnownState\":null,\"originMemberID\":null,\"stale\":false,\"state\":\"unknown\",\"updatedAtMs\":null},\"isHost\":false,\"memberID\":2,\"presence\":{\"evidence\":\"hostReport\",\"stale\":false,\"state\":\"online\",\"updatedAtMs\":\"5000\"},\"ready\":true,\"robot\":{\"connection\":\"unknown\",\"evidence\":\"unavailable\",\"linkKind\":\"unknown\",\"stale\":false,\"updatedAtMs\":null},\"roomLinks\":[{\"kind\":\"lan\",\"peerMemberID\":1,\"stale\":false,\"state\":\"available\",\"updatedAtMs\":\"5000\"}],\"station\":1},{\"device\":{\"deviceID\":null,\"displayName\":\"MemberUbuntu\",\"os\":{\"distribution\":null,\"family\":\"unknown\",\"version\":null}},\"emergency\":{\"evidence\":\"unavailable\",\"incidentSequence\":null,\"lastKnownState\":null,\"originMemberID\":null,\"stale\":false,\"state\":\"unknown\",\"updatedAtMs\":null},\"isHost\":false,\"memberID\":3,\"presence\":{\"evidence\":\"hostReport\",\"stale\":false,\"state\":\"offline\",\"updatedAtMs\":\"5000\"},\"ready\":false,\"robot\":{\"connection\":\"unknown\",\"evidence\":\"unavailable\",\"linkKind\":\"unknown\",\"stale\":false,\"updatedAtMs\":null},\"roomLinks\":[{\"kind\":\"lan\",\"peerMemberID\":1,\"stale\":false,\"state\":\"down\",\"updatedAtMs\":\"5000\"}],\"station\":3}],\"protocol\":\"msrm-v1\",\"revision\":\"5\",\"roomCode\":\"004218\",\"roomID\":\"123\",\"schemaVersion\":2,\"source\":\"v1Bridge\",\"stale\":false,\"updatedAtMs\":\"5000\"}"
    static let v1MemberHostLost =
        "{\"localMemberID\":2,\"members\":[{\"device\":{\"deviceID\":null,\"displayName\":\"HostMac\",\"os\":{\"distribution\":null,\"family\":\"unknown\",\"version\":null}},\"emergency\":{\"evidence\":\"staleReport\",\"incidentSequence\":null,\"lastKnownState\":null,\"originMemberID\":null,\"stale\":true,\"state\":\"unknown\",\"updatedAtMs\":\"5000\"},\"isHost\":true,\"memberID\":1,\"presence\":{\"evidence\":\"staleReport\",\"stale\":true,\"state\":\"unknown\",\"updatedAtMs\":\"5000\"},\"ready\":false,\"robot\":{\"connection\":\"unknown\",\"evidence\":\"staleReport\",\"linkKind\":\"unknown\",\"stale\":true,\"updatedAtMs\":\"5000\"},\"roomLinks\":[{\"kind\":\"lan\",\"peerMemberID\":2,\"stale\":true,\"state\":\"down\",\"updatedAtMs\":\"5000\"},{\"kind\":\"lan\",\"peerMemberID\":3,\"stale\":true,\"state\":\"down\",\"updatedAtMs\":\"5000\"}],\"station\":0},{\"device\":{\"deviceID\":\"7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f31\",\"displayName\":\"MemberWin11\",\"os\":{\"distribution\":null,\"family\":\"macOS\",\"version\":\"15.2\"}},\"emergency\":{\"evidence\":\"localDirect\",\"incidentSequence\":null,\"lastKnownState\":\"notLatched\",\"originMemberID\":null,\"stale\":false,\"state\":\"notLatched\",\"updatedAtMs\":\"9000\"},\"isHost\":false,\"memberID\":2,\"presence\":{\"evidence\":\"localDirect\",\"stale\":false,\"state\":\"online\",\"updatedAtMs\":\"5000\"},\"ready\":false,\"robot\":{\"connection\":\"connected\",\"evidence\":\"localDirect\",\"linkKind\":\"unknown\",\"stale\":false,\"updatedAtMs\":\"9000\"},\"roomLinks\":[{\"kind\":\"lan\",\"peerMemberID\":1,\"stale\":true,\"state\":\"down\",\"updatedAtMs\":\"5000\"}],\"station\":1},{\"device\":{\"deviceID\":null,\"displayName\":\"MemberUbuntu\",\"os\":{\"distribution\":null,\"family\":\"unknown\",\"version\":null}},\"emergency\":{\"evidence\":\"staleReport\",\"incidentSequence\":null,\"lastKnownState\":null,\"originMemberID\":null,\"stale\":true,\"state\":\"unknown\",\"updatedAtMs\":\"5000\"},\"isHost\":false,\"memberID\":3,\"presence\":{\"evidence\":\"staleReport\",\"stale\":true,\"state\":\"unknown\",\"updatedAtMs\":\"5000\"},\"ready\":false,\"robot\":{\"connection\":\"unknown\",\"evidence\":\"staleReport\",\"linkKind\":\"unknown\",\"stale\":true,\"updatedAtMs\":\"5000\"},\"roomLinks\":[{\"kind\":\"lan\",\"peerMemberID\":1,\"stale\":true,\"state\":\"down\",\"updatedAtMs\":\"5000\"}],\"station\":3}],\"protocol\":\"msrm-v1\",\"revision\":\"5\",\"roomCode\":\"004218\",\"roomID\":\"123\",\"schemaVersion\":2,\"source\":\"v1Bridge\",\"stale\":true,\"updatedAtMs\":\"5000\"}"
    static let legacyV2 =
        "{\"localMemberID\":1,\"members\":[{\"device\":{\"deviceID\":null,\"displayName\":\"Host\",\"os\":{\"distribution\":null,\"family\":\"unknown\",\"version\":null}},\"emergency\":{\"evidence\":\"localDirect\",\"incidentSequence\":null,\"lastKnownState\":\"notLatched\",\"originMemberID\":null,\"stale\":false,\"state\":\"notLatched\",\"updatedAtMs\":\"9000\"},\"isHost\":true,\"memberID\":1,\"presence\":{\"evidence\":\"localDirect\",\"stale\":false,\"state\":\"online\",\"updatedAtMs\":\"1000\"},\"ready\":false,\"robot\":{\"connection\":\"connected\",\"evidence\":\"localDirect\",\"linkKind\":\"unknown\",\"stale\":false,\"updatedAtMs\":\"9000\"},\"roomLinks\":[],\"station\":null},{\"device\":{\"deviceID\":null,\"displayName\":\"Peer\",\"os\":{\"distribution\":null,\"family\":\"unknown\",\"version\":null}},\"emergency\":{\"evidence\":\"unavailable\",\"incidentSequence\":null,\"lastKnownState\":\"latched\",\"originMemberID\":null,\"stale\":false,\"state\":\"unknown\",\"updatedAtMs\":\"1000\"},\"isHost\":false,\"memberID\":2,\"presence\":{\"evidence\":\"hostReport\",\"stale\":false,\"state\":\"offline\",\"updatedAtMs\":\"1000\"},\"ready\":false,\"robot\":{\"connection\":\"unknown\",\"evidence\":\"unavailable\",\"linkKind\":\"unknown\",\"stale\":false,\"updatedAtMs\":null},\"roomLinks\":[],\"station\":0}],\"protocol\":\"msrm-v2\",\"revision\":\"3\",\"roomCode\":\"009900\",\"roomID\":\"777\",\"schemaVersion\":2,\"source\":\"v2Authority\",\"stale\":false,\"updatedAtMs\":\"1000\"}"
}

// MARK: 12. #611：房主证据失效后不再把旧 Ready 输出为当前 Ready（覆盖项 1–8）

/// 视图里逐人的「成员号:ready」，便于比较与失败信息。
private func projReadyMap(_ view: RoomStateView) -> String {
    view.members.map { "\($0.memberID):\($0.ready)" }.joined(separator: " ")
}

/// JSON 里逐人的 ready。SwiftUI 与 Tauri 两个界面都直接读这个键，不另算。
private func projReadyFlags(_ view: RoomStateView) -> [Bool?]? {
    (projJSON(view)["members"] as? [[String: Any]])?.map { $0["ready"] as? Bool }
}

/// 房主证据有效时，成员观察者的 Ready 与房主权威逐人一致；房主证据失效时全部为 false。
/// 只在状态已稳定的时刻调用（poll 之后、重连握手完成之后）；poll 之前房主自己还没清 Ready，各视角允许暂时不同。
private func checkReadyAgainstAuthority(_ net: ProjNet, _ label: String) {
    let authority = projProject(net, projHost).view.members.map(\.ready)
    for viewer in net.members {
        let projection = projProject(net, viewer)
        let expected = projection.hostFresh ? authority : authority.map { _ in false }
        check(projection.view.members.map(\.ready) == expected,
              "\(label)：观察者 \(viewer.rawValue) 的 Ready 与房主权威一致（房主证据\(projection.hostFresh ? "有效" : "失效")；实际 \(projReadyMap(projection.view))，房主权威 \(authority)）")
    }
}

func roomStatusContractP2ProjectionHostLossReadyTests() {
    let m2 = projMember(2)
    let m3 = projMember(3)

    /// 按 #611 原始复现步骤搭网：成员 2 = 红 2、成员 3 = 蓝 2，两人先后 Ready。
    /// 第二项是成员 3 Ready 那一刻房主广播快照所用的 messageID，后面原样重放这份旧快照。
    func readyNet() -> (net: ProjNet, oldSnapshotMessageID: UInt64) {
        let net = ProjNet(memberCount: 2)
        net.hostApply { $0.assigning(m2, to: .red2) }
        net.hostApply { $0.assigning(m3, to: .blue2) }
        net.step()
        net.memberSend(m2, .ready, .readyRequest(true))
        net.step()
        let oldSnapshotMessageID = net.nodes[projHost]!.nextOutgoingMessageID
        net.memberSend(m3, .ready, .readyRequest(true))
        net.step()
        return (net, oldSnapshotMessageID)
    }

    // ───── A. 房主正常、多名成员 Ready（覆盖项 1 / 8）
    let (net, _) = readyNet()
    check(projReadyMap(projProject(net, projHost).view) == "1:false 2:true 3:true",
          "#611 夹具：房主视角成员 2、3 都 Ready（\(projReadyMap(projProject(net, projHost).view))）")
    check(net.nodes[m3]!.peerSnapshot(for: m2) == nil && net.nodes[m2]!.peerSnapshot(for: m3) == nil,
          "#611 夹具：成员之间没有对方的 peerSnapshot（星形拓扑，成员只连房主）")
    let view3 = projProject(net, m3)
    check(view3.hostFresh && view3.view.stale == false && projReadyMap(view3.view) == "1:false 2:true 3:true",
          "#611 房主正常：成员 3 视角下成员 2 的 Ready 来自房主权威（没有本地快照也成立），本机 Ready 与权威一致（\(projReadyMap(view3.view))）")
    check(projMember(view3.view, 2)!.presence.state == "unknown" && projMember(view3.view, 2)!.ready,
          "#611 房主正常：第三方成员的 presence 仍是 unknown（没有观测来源），但 Ready 取自房主权威")
    check(projReadyMap(projProject(net, m2).view) == "1:false 2:true 3:true",
          "#611 房主正常：成员 2 视角与成员 3 一致（\(projReadyMap(projProject(net, m2).view))）")
    check(projReadyFlags(view3.view) == [false, true, true],
          "#611 JSON：两个界面直接读取的 members[].ready 与视图一致")
    checkReadyAgainstAuthority(net, "#611 房主正常")

    // ───── B. 房主心跳已过期、尚未 poll（覆盖项 2 / 4；#611 步骤 2–3）
    net.silent.insert(projHost)
    net.advance(0.9)
    let before = projProject(net, m3)
    check(!before.hostFresh && before.view.stale == true
              && projHas(before.diagnostics) { if case .hostUnreachable(.heartbeatExpired) = $0 { return true }; return false },
          "#611 夹具：房主心跳过期、尚未 poll，成员 3 的房主证据已失效")
    check(projReadyMap(before.view) == "1:false 2:false 3:false",
          "#611 未 poll：房主证据失效后没有任何成员仍显示 Ready（本机与没有本地快照的成员 2 都不再沿用旧权威；实际 \(projReadyMap(before.view))）")
    check(before.input?.members.map(\.ready) == [false, false, false],
          "#611 未 poll：交给 buildFromV2 的输入同样不带旧 Ready")
    check(projReadyFlags(before.view) == [false, false, false] && (projJSON(before.view)["stale"] as? Bool) == true,
          "#611 JSON：stale = true 时 members[].ready 全为 false（实际 \(String(describing: projReadyFlags(before.view)))）")
    check(net.nodes[m3]!.localSnapshot.isReady
              && net.nodes[m3]!.confirmedState!.readyMembers.contains(m2)
              && net.nodes[m3]!.confirmedState!.readyMembers.contains(m3)
              && net.nodes[m3]!.peerSnapshot(for: projHost)?.presence == .online,
          "#611 只读：投影没有替汇聚器清 Ready（本机 localReady、权威 readyMembers 与房主的 P2 presence 都还是旧值，留给 poll 处理）")
    check(projReadyMap(projProject(net, m2).view) == "1:false 2:false 3:false",
          "#611 未 poll：成员 2 视角同样不保留旧 Ready（实际 \(projReadyMap(projProject(net, m2).view))）")

    // ───── C. poll 后确认房主失联（覆盖项 3；#611 步骤 4）
    net.pollAll()
    let after = projProject(net, m3)
    check(net.nodes[m3]!.localSnapshot.isReady == false && net.nodes[m3]!.peerSnapshot(for: projHost)?.presence == .offline,
          "#611 夹具：poll 后汇聚器确认房主失联并清了本机 Ready")
    check(projReadyMap(after.view) == "1:false 2:false 3:false",
          "#611 poll 后：确认房主失联后，没有本地快照的成员 2 不再显示旧 Ready（实际 \(projReadyMap(after.view))）")
    check(projComparable(after.view) == projComparable(before.view),
          "#611 poll 前后视图一致：只读判定与汇聚器的失联规则是同一套（poll 前 \(projReadyMap(before.view))，poll 后 \(projReadyMap(after.view))）")
    check(projReadyFlags(after.view) == [false, false, false], "#611 JSON：poll 后 members[].ready 仍全为 false")
    checkReadyAgainstAuthority(net, "#611 poll 后")

    // ───── D. 断线 → poll → 重连 → 旧消息迟到 → 重新确认（覆盖项 5 / 6 / 7 / 8）
    let (rejoinNet, oldSnapshotMessageID) = readyNet()
    check(projReadyMap(projProject(rejoinNet, projHost).view) == "1:false 2:true 3:true",
          "#611 夹具：断线前房主视角两人 Ready")
    let oldState = rejoinNet.nodes[projHost]!.confirmedState!
    check(oldState.readyMembers.contains(m2) && oldState.readyMembers.contains(m3), "#611 夹具：断线前权威状态里两人都 Ready")
    // 断线前那份「两人都 Ready」的房主快照，按房主当时的键与载荷重建，稍后原样重放。
    let oldSnapshot = ProjMSRM.Message(
        direction: .hostToMember,
        key: ProjMSRM.MessageKey(roomID: rejoinNet.roomID, senderID: projHost, membershipID: projMembership(projHost),
                                 attachmentID: 1, messageID: oldSnapshotMessageID),
        kind: .snapshot, revision: oldState.revision, stateFingerprint: oldState.fingerprint, body: .state(oldState))
    let oldFrame = projEncode(.ordinary(oldSnapshot))

    // 成员 3 到房主的全部路径断开：只读投影立即判定房主证据失效（未 poll）。
    for kind in ProjKind.allCases { for path in rejoinNet.hostPaths(for: m3, kind: kind) { rejoinNet.dropPath(host: path) } }
    let cut = projProject(rejoinNet, m3)
    check(!cut.hostFresh && cut.view.stale == true
              && projHas(cut.diagnostics) { if case .hostUnreachable(.allLinksLost) = $0 { return true }; return false },
          "#611 断线：到房主的路径全部断开，成员 3 的房主证据失效（未 poll）")
    check(projReadyMap(cut.view) == "1:false 2:false 3:false",
          "#611 断线：成员 3 视角下没有任何 Ready（实际 \(projReadyMap(cut.view))）")
    let hostCut = projProject(rejoinNet, projHost).view
    check(projReadyMap(hostCut) == "1:false 2:true 3:false" && hostCut.stale == false
              && projMember(hostCut, 3)!.presence.state == "offline",
          "#611 房主视角：只有断线的成员 3 离线并撤掉 Ready，成员 2 仍 Ready，房主自己的视图不过期（实际 \(projReadyMap(hostCut))）")

    rejoinNet.pollAll()
    let cutAfter = projProject(rejoinNet, m3)
    check(projReadyMap(cutAfter.view) == "1:false 2:false 3:false"
              && projComparable(cutAfter.view) == projComparable(cut.view),
          "#611 断线后 poll：视图与 poll 前一致（\(projReadyMap(cutAfter.view))）")
    check(!rejoinNet.nodes[m3]!.localSnapshot.isReady
              && !rejoinNet.nodes[projHost]!.confirmedState!.readyMembers.contains(m3)
              && rejoinNet.nodes[projHost]!.confirmedState!.readyMembers.contains(m2),
          "#611 夹具：poll 后房主权威只清了成员 3 的 Ready，成员 2 不受影响")
    checkReadyAgainstAuthority(rejoinNet, "#611 断线后 poll")

    // 重连：经生产重连流程接回，房主证据恢复，但 Ready 不自动恢复。
    check(rejoinNet.rejoin(m3, attachmentID: 2),
          "#611 夹具：成员 3 经生产重连流程接回\n\(rejoinNet.trace.suffix(14).joined(separator: "\n"))")
    rejoinNet.advance(0.3)
    let rejoined = projProject(rejoinNet, m3)
    check(rejoined.hostFresh && rejoined.view.stale == false, "#611 夹具：重连后房主证据恢复")
    check(projReadyMap(rejoined.view) == "1:false 2:true 3:false",
          "#611 重连后未重新确认：本机不恢复 Ready；成员 2 的 Ready 来自重连后新采纳的权威状态（实际 \(projReadyMap(rejoined.view))）")
    check(projReadyFlags(rejoined.view) == [false, true, false], "#611 JSON：重连后本机 ready = false、成员 2 为 true")
    checkReadyAgainstAuthority(rejoinNet, "#611 重连后")

    // 旧消息迟到（房主 → 成员）：断线前那份「两人都 Ready」的旧快照原样重放，不复活 Ready。
    guard let hostLink = rejoinNet.hostPaths(for: m3, kind: .ethernet).max(by: { $0.instanceID < $1.instanceID }) else {
        check(false, "#611 夹具：重连后房主到成员 3 有以太网路径")
        return
    }
    let adoptedRevision = rejoinNet.nodes[m3]!.confirmedState!.revision
    let replayEffects = rejoinNet.dispatch(from: projHost, effects: [.enqueue(MatchRoomMultilinkPath.Outbound(
        id: 0, link: hostLink, encoded: oldFrame, isCritical: true, enqueuedAt: rejoinNet.now))])
    let replayAccepted = replayEffects.contains { if case .accepted = $0 { return true }; return false }
    let replayDiscarded = replayEffects.contains {
        if case .duplicate = $0 { return true }
        if case .late = $0 { return true }
        return false
    }
    check(!replayAccepted && replayDiscarded
              && projReadyMap(projProject(rejoinNet, m3).view) == "1:false 2:true 3:false"
              && rejoinNet.nodes[m3]!.confirmedState!.revision == adoptedRevision,
          "#611 旧消息迟到：断线前的旧快照被生产汇聚器按重复 / 迟到丢弃，视图与已采纳的权威状态都不变（效果 \(replayEffects.map { String(describing: $0) }.prefix(3))）")

    // 旧消息迟到（成员 → 房主）：成员 3 旧 attachment 的 Ready 被判迟到，房主权威与视图不变。
    let staleKey = ProjMSRM.MessageKey(roomID: rejoinNet.roomID, senderID: m3, membershipID: projMembership(m3),
                                       attachmentID: 1, messageID: 900)
    let staleReady = ProjMSRM.Message(direction: .memberToHost, key: staleKey, kind: .ready,
                                      revision: 0, stateFingerprint: 0, body: .readyRequest(true))
    let lateEffects = rejoinNet.injectToHost(projEncode(.ordinary(staleReady)), from: m3, kind: .ethernet)
    check(lateEffects.contains { if case .late(_, let reason) = $0 { return reason == "oldAttachment" }; return false }
              && projReadyMap(projProject(rejoinNet, projHost).view) == "1:false 2:true 3:false",
          "#611 旧消息迟到：旧 attachment 的 Ready 不改变房主权威与视图（效果 \(lateEffects.map { String(describing: $0) }.prefix(3))）")

    // 重新确认：本机重新确认之前，即使房主权威里有本机也不算 Ready；确认后跟随权威恢复。
    check(projMember(projProject(rejoinNet, m3).view, 3)!.ready == false, "#611 重新确认前：本机仍未 Ready")
    var node3 = rejoinNet.nodes[m3]!
    check(node3.acknowledgeLocalReady(), "#611 夹具：成员 3 本机重新确认 Ready 资格")
    rejoinNet.nodes[m3] = node3
    check(projReadyMap(projProject(rejoinNet, m3).view) == "1:false 2:true 3:false",
          "#611 重新确认后、房主尚未采纳之前：本机仍未 Ready")
    rejoinNet.memberSend(m3, .ready, .readyRequest(true))
    rejoinNet.step()
    let confirmed = projProject(rejoinNet, m3)
    check(confirmed.hostFresh && confirmed.view.stale == false && projReadyMap(confirmed.view) == "1:false 2:true 3:true",
          "#611 新鲜权威状态恢复后：重新确认的 Ready 正常显示（实际 \(projReadyMap(confirmed.view))）")
    check(projReadyFlags(confirmed.view) == [false, true, true], "#611 JSON：恢复后的 Ready 与视图一致")
    checkReadyAgainstAuthority(rejoinNet, "#611 重新确认后")

    p3AdapterProjectionHostLossReadyTests()
}

// MARK: 13. #611 契约层：buildFromV2 在房主证据失效时不输出 Ready

/// 成员 3 的视角、房主证据已失效：成员 2 与本机在上一次权威状态里都是 Ready，到房主的路径已 down。
/// 固定输入、不带时钟；它产出的规范化 JSON 同时钉在 SwiftUI 与 Tauri 两个界面的测试里（RoomV2HostLostReadyGolden）。
private func projHostLostReadyInput() -> RoomV2StateInput {
    let idle = RoomLocalObservation(robotCommState: "idle", localEstopLatched: false, updatedAtMs: 21_000)
    return RoomV2StateInput(
        roomID: 777, roomCode: "009900", hostMemberID: 1, localMemberID: 3, revision: 19, updatedAtMs: 20_000,
        hostFresh: false,
        members: [
            RoomV2MemberInput(
                memberID: 1, deviceID: "11111111-1111-4111-8111-111111111111", displayName: "Host",
                os: RoomViewOS(family: "macOS", version: "15.2", distribution: nil), station: .red1, ready: false,
                presenceState: .online, freshHeartbeat: true,
                links: [RoomV2LinkInput(peerMemberID: 3, kind: .ethernet, state: .down)],
                robot: nil, emergency: nil),
            RoomV2MemberInput(
                memberID: 2, deviceID: "22222222-2222-4222-8222-222222222222", displayName: "Peer",
                os: .unknown, station: .blue1, ready: true, presenceState: .unknown),
            RoomV2MemberInput(
                memberID: 3, deviceID: "33333333-3333-4333-8333-333333333333", displayName: "Local Member",
                os: RoomViewOS(family: "linux", version: "24.04", distribution: "ubuntu"), station: .blue2,
                ready: true, presenceState: .online,
                links: [RoomV2LinkInput(peerMemberID: 1, kind: .ethernet, state: .down)]),
        ],
        localObservation: idle)
}

func roomStatusContractV2HostLostReadyInvariantTests() {
    // 成员视角、房主证据失效：调用方即使仍把 ready 传成 true，契约也不输出任何 Ready。
    let lost = RoomStateViewBuilder.buildFromV2(projHostLostReadyInput())
    check(lost.stale == true && projReadyMap(lost) == "1:false 2:false 3:false",
          "#611 契约兜底：hostFresh = false 时 buildFromV2 不输出 Ready，即使输入里 ready 仍为 true（实际 \(projReadyMap(lost))）")
    check(projReadyFlags(lost) == [false, false, false] && (projJSON(lost)["stale"] as? Bool) == true,
          "#611 契约兜底：JSON 里 stale = true 且 members[].ready 全为 false")
    check(lost.members[2].presence.state == "online" && lost.members[2].presence.evidence == "localDirect"
              && lost.members[2].robot.connection == "disconnected" && lost.members[2].emergency.state == "notLatched",
          "#611 契约兜底：只降 Ready，本机的在线 / 机器人 / 急停仍是本机直接事实")
    check(lost.members[0].presence.state == "unknown" && lost.members[1].presence.state == "unknown"
              && lost.members[0].roomLinks.allSatisfy { $0.state == "down" && $0.stale },
          "#611 契约兜底：既有的过期降级（presence unknown、路径 down + stale）不变");
    check(projCanonicalJSON(lost) == RoomV2HostLostReadyGolden.json,
          "#611 契约兜底：房主证据失效视图的规范化 JSON 与三处共用的金样本一致\nACTUAL: \(projCanonicalJSON(lost))")
    if let rawMembers = projJSON(lost)["members"] as? [[String: Any]], let first = rawMembers.first {
        check(rawMembers.count == 3 && Set(first.keys) == ["memberID", "device", "isHost", "station", "ready", "presence", "roomLinks", "robot", "emergency"],
              "#611 契约兜底：成员对象键集合与既有契约一致（未新增字段，两个界面的解析器不用改）")
    } else {
        check(false, "#611 契约兜底：成员数组可解析")
    }

    // 同一组输入、房主证据有效：来自房主的第三方 Ready 与本机 Ready 照常输出。
    var fresh = projHostLostReadyInput()
    fresh.hostFresh = true
    fresh.members[0].links = [RoomV2LinkInput(peerMemberID: 3, kind: .ethernet, state: .available)]
    fresh.members[2].links = [RoomV2LinkInput(peerMemberID: 1, kind: .ethernet, state: .available)]
    let freshView = RoomStateViewBuilder.buildFromV2(fresh)
    check(freshView.stale == false && projReadyMap(freshView) == "1:false 2:true 3:true",
          "#611 契约兜底：hostFresh = true 时 Ready 原样输出，不因本次修复被隐藏（实际 \(projReadyMap(freshView))）")

    // 房主视角：权威在本机，不看 hostFresh。
    var hostSide = projHostLostReadyInput()
    hostSide.localMemberID = 1
    hostSide.hostFresh = false
    hostSide.members[1].presenceState = .online
    hostSide.members[2].presenceState = .online
    let hostView = RoomStateViewBuilder.buildFromV2(hostSide)
    check(hostView.stale == false && projReadyMap(hostView) == "1:false 2:true 3:true",
          "#611 契约兜底：房主端的权威在本机，hostFresh 不影响 Ready（实际 \(projReadyMap(hostView))）")
}

/// 房主证据失效视图的规范化 JSON 金样本。同一份文本钉在 SwiftUI 与 Tauri 两个界面的测试里：
/// 三处读的是同一份契约，`members[].ready` 在 `stale = true` 时必须全为 false。
private enum RoomV2HostLostReadyGolden {
    static let json =
        "{\"localMemberID\":3,\"members\":[{\"device\":{\"deviceID\":\"11111111-1111-4111-8111-111111111111\",\"displayName\":\"Host\",\"os\":{\"distribution\":null,\"family\":\"macOS\",\"version\":\"15.2\"}},\"emergency\":{\"evidence\":\"staleReport\",\"incidentSequence\":null,\"lastKnownState\":null,\"originMemberID\":null,\"stale\":true,\"state\":\"unknown\",\"updatedAtMs\":\"20000\"},\"isHost\":true,\"memberID\":1,\"presence\":{\"evidence\":\"staleReport\",\"stale\":true,\"state\":\"unknown\",\"updatedAtMs\":\"20000\"},\"ready\":false,\"robot\":{\"connection\":\"unknown\",\"evidence\":\"staleReport\",\"linkKind\":\"unknown\",\"stale\":true,\"updatedAtMs\":\"20000\"},\"roomLinks\":[{\"kind\":\"ethernet\",\"peerMemberID\":3,\"stale\":true,\"state\":\"down\",\"updatedAtMs\":\"20000\"}],\"station\":0},{\"device\":{\"deviceID\":\"22222222-2222-4222-8222-222222222222\",\"displayName\":\"Peer\",\"os\":{\"distribution\":null,\"family\":\"unknown\",\"version\":null}},\"emergency\":{\"evidence\":\"staleReport\",\"incidentSequence\":null,\"lastKnownState\":null,\"originMemberID\":null,\"stale\":true,\"state\":\"unknown\",\"updatedAtMs\":\"20000\"},\"isHost\":false,\"memberID\":2,\"presence\":{\"evidence\":\"staleReport\",\"stale\":true,\"state\":\"unknown\",\"updatedAtMs\":\"20000\"},\"ready\":false,\"robot\":{\"connection\":\"unknown\",\"evidence\":\"staleReport\",\"linkKind\":\"unknown\",\"stale\":true,\"updatedAtMs\":\"20000\"},\"roomLinks\":[],\"station\":3},{\"device\":{\"deviceID\":\"33333333-3333-4333-8333-333333333333\",\"displayName\":\"Local Member\",\"os\":{\"distribution\":\"ubuntu\",\"family\":\"linux\",\"version\":\"24.04\"}},\"emergency\":{\"evidence\":\"localDirect\",\"incidentSequence\":null,\"lastKnownState\":\"notLatched\",\"originMemberID\":null,\"stale\":false,\"state\":\"notLatched\",\"updatedAtMs\":\"21000\"},\"isHost\":false,\"memberID\":3,\"presence\":{\"evidence\":\"localDirect\",\"stale\":false,\"state\":\"online\",\"updatedAtMs\":\"20000\"},\"ready\":false,\"robot\":{\"connection\":\"disconnected\",\"evidence\":\"localDirect\",\"linkKind\":\"unknown\",\"stale\":false,\"updatedAtMs\":\"21000\"},\"roomLinks\":[{\"kind\":\"ethernet\",\"peerMemberID\":1,\"stale\":false,\"state\":\"down\",\"updatedAtMs\":\"20000\"}],\"station\":4}],\"protocol\":\"msrm-v2\",\"revision\":\"19\",\"roomCode\":\"009900\",\"roomID\":\"777\",\"schemaVersion\":2,\"source\":\"v2Authority\",\"stale\":true,\"updatedAtMs\":\"20000\"}"
}

// MARK: 14. P3 适配器单锁原子快照 → P5 投影端到端回归（真实 MatchRoomMultilinkHostAdapter + MemberAdapter）

private final class ProjAdapterLink: MatchRoomMultilinkLinkConnection {
    var onFrame: ((Data) -> Void)?
    var onClose: ((String) -> Void)?
    weak var peer: ProjAdapterLink?
    var dropOutgoing = false
    var writes: [Data] = []
    private(set) var closeCount = 0

    func write(_ data: Data, completion: @escaping (MatchRoomMultilinkWriteOutcome) -> Void) {
        writes.append(data)
        if !dropOutgoing {
            peer?.onFrame?(data)
        }
        completion(.completed)
    }

    func close() { closeCount += 1 }

    func drop() {
        onClose?("injectedLinkLoss")
        peer?.onClose?("injectedLinkLoss")
    }
}

private final class ProjAdapterRig {
    let clock = MatchRoomLoopbackClock()
    let roomID: MatchRoomID
    let roomCode: MatchRoomCode
    let host: MatchRoomMultilinkHostAdapter
    var members: [MatchRoomMultilinkMemberAdapter] = []
    var linkPairs: [(member: MatchRoomMultilinkMemberAdapter, kind: ProjKind,
                     client: ProjAdapterLink, server: ProjAdapterLink)] = []

    init(roomID: MatchRoomID = projRoomID,
         roomCode: MatchRoomCode = MatchRoomCode("000123")!,
         hostDisplayName: String? = "HostMac") {
        self.roomID = roomID
        self.roomCode = roomCode
        self.clock.time = 0
        self.host = MatchRoomMultilinkHostAdapter(
            roomID: roomID,
            roomCode: roomCode,
            localMembershipID: projMembership(projHost),
            timings: projTimings(),
            queueLimits: projLimits(),
            dedupWindow: 32,
            clock: clock,
            localDisplayName: hostDisplayName
        )
    }

    @discardableResult
    func addMember(seed: UInt32, displayName: String,
                   kinds: [ProjKind] = [.ethernet, .wifi],
                   instance: UInt64 = 1) -> MatchRoomMultilinkMemberAdapter {
        let member = MatchRoomMultilinkMemberAdapter(
            roomCode: roomCode,
            displayName: displayName,
            localMembershipID: projMembership(projMember(seed)),
            timings: projTimings(),
            queueLimits: projLimits(),
            dedupWindow: 32,
            clock: clock
        )
        members.append(member)
        for kind in kinds {
            _ = attach(member, kind: kind, instance: instance)
        }
        return member
    }

    @discardableResult
    func attach(_ member: MatchRoomMultilinkMemberAdapter, kind: ProjKind,
                instance: UInt64) -> (client: ProjAdapterLink, server: ProjAdapterLink) {
        let client = ProjAdapterLink()
        let server = ProjAdapterLink()
        client.peer = server
        server.peer = client
        linkPairs.append((member: member, kind: kind, client: client, server: server))
        host.attach(server, kind: kind, instanceID: instance, at: clock.time)
        member.attach(client, kind: kind, instanceID: instance, at: clock.time)
        return (client, server)
    }

    func links(for member: MatchRoomMultilinkMemberAdapter,
               kind: ProjKind? = nil) -> [(client: ProjAdapterLink, server: ProjAdapterLink)] {
        linkPairs.filter { pair in
            pair.member === member && (kind == nil || pair.kind == kind)
        }.map { ($0.client, $0.server) }
    }

    func heartbeatPass(step: TimeInterval = 0.1, pollHost: Bool = true, pollMembers: Bool = true) {
        clock.time += step
        for _ in 0..<2 {
            if pollHost { host.poll(at: clock.time) }
            if pollMembers {
                for member in members { member.poll(at: clock.time) }
            }
        }
    }

    func totalWrites() -> Int {
        linkPairs.reduce(0) { $0 + $1.client.writes.count + $1.server.writes.count }
    }
}

private let projIdleObs = RoomLocalObservation(robotCommState: "idle", localEstopLatched: false, updatedAtMs: nil)

private func p3AdapterProjectionJoinReadyAndDisplayNameTests() {
    let rig = ProjAdapterRig(hostDisplayName: "HostMac")
    let member2 = rig.addMember(seed: 2, displayName: "MemberWin11", kinds: [.ethernet, .wifi])
    let member3 = rig.addMember(seed: 3, displayName: "MemberLinux", kinds: [.ethernet, .bluetooth])
    rig.heartbeatPass()

    // 1) 单锁原子快照字段核对（房主端 + 成员端）
    let hostSnap = rig.host.projectionSnapshot()
    let m2Snap = member2.projectionSnapshot()
    let m3Snap = member3.projectionSnapshot()
    check(hostSnap.role == .host && hostSnap.roomID == rig.roomID && hostSnap.roomCode == rig.roomCode
            && hostSnap.localMemberID == .host && hostSnap.now == rig.clock.time
            && hostSnap.timings == projTimings() && hostSnap.terminationReason == nil && !hostSnap.terminated
            && !hostSnap.isStopped && hostSnap.localSnapshot != nil,
          "P3→P5 快照：房主单锁原子快照完整捕获 role / roomID / roomCode / now / timings / 终结态 / localSnapshot")
    check(hostSnap.peerSnapshots.keys.sorted() == [projMember(2), projMember(3)]
            && hostSnap.pathSnapshots(for: projMember(2)).count == 2
            && hostSnap.pathSnapshots(for: projMember(3)).count == 2,
          "P3→P5 快照：房主快照捕获全部成员的 peerSnapshot 与多路 pathSnapshots")
    check(hostSnap.localDisplayName == "HostMac"
            && hostSnap.memberDisplayNames == [.host: "HostMac", projMember(2): "MemberWin11", projMember(3): "MemberLinux"],
          "P3→P5 快照：房主快照捕获本机显示名与握手阶段登记的全部远端显示名")

    check(m2Snap.role == .member && m2Snap.roomID == rig.roomID && m2Snap.roomCode == rig.roomCode
            && m2Snap.localMemberID == projMember(2) && m2Snap.now == rig.clock.time
            && m2Snap.timings == projTimings() && m2Snap.terminationReason == nil && !m2Snap.terminated
            && !m2Snap.isStopped && m2Snap.localSnapshot != nil
            && m2Snap.peerSnapshots.keys.sorted() == [.host]
            && m2Snap.pathSnapshots(for: .host).count == 2,
          "P3→P5 快照：成员单锁原子快照捕获 .host 对端快照、路径快照与本机元数据")
    check(m2Snap.localDisplayName == "MemberWin11" && m2Snap.memberDisplayNames == [projMember(2): "MemberWin11"]
            && m3Snap.localDisplayName == "MemberLinux" && m3Snap.memberDisplayNames == [projMember(3): "MemberLinux"],
          "P3→P5 快照：成员快照捕获本机显示名")

    // 2) 显示名传播：调用方不传 localDisplayName / peerDirectory，P3 握手显示名自动流入 P5 视图，且绝不猜 OS 或 deviceID。
    let wallMs = projWallBase + 100
    let hostAutoProj = RoomV2StateProjector.project(
        hostAdapter: rig.host,
        localObservation: projIdleObs,
        localDeviceID: projDeviceID(projHost),
        localOS: projOS(projHost),
        wallClockMs: wallMs
    )
    check(hostAutoProj.hostFresh && !hostAutoProj.view.stale && hostAutoProj.view.roomCode == "000123",
          "P3→P5 投影：房主适配器直投 P5 视图新鲜且保留带前导零的房间码")
    check(projMember(hostAutoProj.view, 1)?.device.displayName == "HostMac"
            && projMember(hostAutoProj.view, 2)?.device.displayName == "MemberWin11"
            && projMember(hostAutoProj.view, 3)?.device.displayName == "MemberLinux",
          "P3→P5 投影：房主端自动传播本机与全部握手成员的 displayName")
    check(projMember(hostAutoProj.view, 2)?.device.deviceID == nil
            && projMember(hostAutoProj.view, 2)?.device.os == .unknown
            && projMember(hostAutoProj.view, 3)?.device.os == .unknown,
          "P3→P5 投影：未提供远端 deviceID / os 时保持 nil / unknown，绝不按 MemberWin11 / MemberLinux 猜测系统")
    check(!projHas(hostAutoProj.diagnostics) { if case .localIdentityUnavailable = $0 { return true }; return false }
            && !projHas(hostAutoProj.diagnostics) { if case .peerIdentityUnavailable = $0 { return true }; return false },
          "P3→P5 投影：握手显示名已就位时不误报 identityUnavailable")

    // 调用方显式 peerDirectory 可补齐 deviceID / os（空 displayName 时仍沿用 P3 握手名，非空则以调用方为准）。
    let enriched = RoomV2StateProjector.project(
        hostAdapter: rig.host,
        localObservation: projIdleObs,
        wallClockMs: wallMs,
        peerDirectory: [
            projMember(2): RoomV2PeerIdentity(displayName: "", deviceID: projDeviceID(projMember(2)), os: projOS(projMember(2))),
            projMember(3): RoomV2PeerIdentity(displayName: "Custom Linux", deviceID: projDeviceID(projMember(3)), os: projOS(projMember(3))),
        ]
    )
    check(projMember(enriched.view, 2)?.device.displayName == "MemberWin11"
            && projMember(enriched.view, 2)?.device.deviceID == projDeviceID(projMember(2))
            && projMember(enriched.view, 2)?.device.os == projOS(projMember(2))
            && projMember(enriched.view, 3)?.device.displayName == "Custom Linux",
          "P3→P5 投影：peerDirectory 可补充 deviceID / os，并在空名时保留 P3 握手名、非空时优先调用方")

    // 成员端自动传播本机 displayName；未提供远端目录时房主与第三方成员诚实回退为 #<id>。
    let m2AutoProj = RoomV2StateProjector.project(
        memberAdapter: member2,
        localObservation: projIdleObs,
        localDeviceID: projDeviceID(projMember(2)),
        localOS: projOS(projMember(2)),
        wallClockMs: wallMs
    )
    check(m2AutoProj.hostFresh && !m2AutoProj.view.stale
            && projMember(m2AutoProj.view, 2)?.device.displayName == "MemberWin11"
            && projMember(m2AutoProj.view, 1)?.device.displayName == "#1"
            && projMember(m2AutoProj.view, 3)?.device.displayName == "#3",
          "P3→P5 投影：成员端自动传播本机显示名，无远端目录时其他成员诚实回退为 #<id>")
    check(projHas(m2AutoProj.diagnostics) { if case .peerIdentityUnavailable(.host) = $0 { return true }; return false },
          "P3→P5 投影：成员端缺少房主目录项时记 peerIdentityUnavailable(.host)")

    // 房主未传 localDisplayName 时回退 #1 并记 localIdentityUnavailable。
    let unnamedRig = ProjAdapterRig(hostDisplayName: nil)
    let unnamedProj = RoomV2StateProjector.project(hostAdapter: unnamedRig.host, localObservation: projIdleObs, wallClockMs: wallMs)
    check(projMember(unnamedProj.view, 1)?.device.displayName == "#1"
            && projHas(unnamedProj.diagnostics) { if case .localIdentityUnavailable = $0 { return true }; return false },
          "P3→P5 投影：未提供房主 localDisplayName 时回退 #1 并记诊断")

    // 失败 / 被拒绝的握手不得污染房主 memberDisplayNames。
    let intruder = MatchRoomMultilinkMemberAdapter(
        roomCode: MatchRoomCode("999999")!,
        displayName: "Intruder",
        localMembershipID: projMembership(projMember(6)),
        timings: projTimings(),
        queueLimits: projLimits(),
        dedupWindow: 32,
        clock: rig.clock
    )
    let badClient = ProjAdapterLink()
    let badServer = ProjAdapterLink()
    badClient.peer = badServer
    badServer.peer = badClient
    rig.host.attach(badServer, kind: .ethernet, instanceID: 1, at: rig.clock.time)
    intruder.attach(badClient, kind: .ethernet, instanceID: 1, at: rig.clock.time)
    check(!rig.host.projectionSnapshot().memberDisplayNames.values.contains("Intruder"),
          "P3→P5 投影：被拒绝的错误房间码握手不会污染 memberDisplayNames")

    // 3) 站位分配 + 多成员 Ready 端到端通过真实 P3 适配器同步并投影
    guard let s1 = rig.host.confirmedState?.assigning(projMember(2), to: .red2),
          let s2 = s1.assigning(projMember(3), to: .blue2) else {
        check(false, "P3→P5 夹具：房主为成员 2、3 分配站位")
        return
    }
    check(rig.host.update(s2, kind: .station, at: rig.clock.time), "P3→P5 夹具：房主广播站位")
    check(member2.send(.ready, body: .readyRequest(true), at: rig.clock.time), "P3→P5 夹具：成员 2 发送 Ready")
    check(member3.send(.ready, body: .readyRequest(true), at: rig.clock.time), "P3→P5 夹具：成员 3 发送 Ready")
    rig.heartbeatPass()

    let hostReadyView = RoomV2StateProjector.project(hostAdapter: rig.host, localObservation: projIdleObs, wallClockMs: projWallBase + 200).view
    let m2ReadyView = RoomV2StateProjector.project(memberAdapter: member2, localObservation: projIdleObs, wallClockMs: projWallBase + 200).view
    let m3ReadyView = RoomV2StateProjector.project(memberAdapter: member3, localObservation: projIdleObs, wallClockMs: projWallBase + 200).view
    check(projReadyMap(hostReadyView) == "1:false 2:true 3:true"
            && projReadyMap(m2ReadyView) == "1:false 2:true 3:true"
            && projReadyMap(m3ReadyView) == "1:false 2:true 3:true",
          "P3→P5 投影：多成员经真实 P3 适配器 Ready 后，房主与各成员投影的 Ready 与权威一致")
    check(projMember(hostReadyView, 2)?.station == 1 && projMember(hostReadyView, 3)?.station == 4
            && projMember(m2ReadyView, 2)?.station == 1 && projMember(m3ReadyView, 3)?.station == 4,
          "P3→P5 投影：站位分配在房主与成员适配器投影中一致")

    // 4) removePeer 后，memberDisplayNames / peerSnapshots / pathSnapshots 同步清理
    rig.host.removePeer(projMember(3))
    let afterRemoveSnap = rig.host.projectionSnapshot()
    check(afterRemoveSnap.peerSnapshots[projMember(3)] == nil
            && afterRemoveSnap.pathSnapshots[projMember(3)] == nil
            && afterRemoveSnap.memberDisplayNames[projMember(3)] == nil
            && afterRemoveSnap.confirmedState?.assignments.map(\.memberID) == [.host, projMember(2)],
          "P3→P5 快照：removePeer 后成员快照、路径与显示名目录同步移除")
}

private func p3AdapterProjectionHostLossReadyTests() {
    let rig = ProjAdapterRig(hostDisplayName: "HostMac")
    let member2 = rig.addMember(seed: 2, displayName: "Member2", kinds: [.ethernet, .wifi])
    let member3 = rig.addMember(seed: 3, displayName: "Member3", kinds: [.ethernet, .wifi])
    rig.heartbeatPass()

    guard let s1 = rig.host.confirmedState?.assigning(projMember(2), to: .red2),
          let s2 = s1.assigning(projMember(3), to: .blue2) else {
        check(false, "P3→P5 #611 夹具：站位分配")
        return
    }
    check(rig.host.update(s2, kind: .station, at: rig.clock.time), "P3→P5 #611 夹具：广播站位")
    check(member2.send(.ready, body: .readyRequest(true), at: rig.clock.time), "P3→P5 #611 夹具：成员 2 Ready")
    check(member3.send(.ready, body: .readyRequest(true), at: rig.clock.time), "P3→P5 #611 夹具：成员 3 Ready")
    rig.heartbeatPass()

    let freshM3 = RoomV2StateProjector.project(memberAdapter: member3, localObservation: projIdleObs, wallClockMs: projWallBase + 200)
    check(freshM3.hostFresh && !freshM3.view.stale && projReadyMap(freshM3.view) == "1:false 2:true 3:true",
          "P3→P5 #611：房主正常时真实成员适配器投影输出成员 2 与本机均为 Ready")

    // 房主停止发送心跳，推进单调时钟越过 peerTimeout，且暂不调用 member3.poll：
    for pair in rig.linkPairs { pair.server.dropOutgoing = true }
    rig.clock.time += 0.9
    let beforePoll = RoomV2StateProjector.project(memberAdapter: member3, localObservation: projIdleObs, wallClockMs: projWallBase + 1100)
    check(!beforePoll.hostFresh && beforePoll.view.stale
            && projReadyMap(beforePoll.view) == "1:false 2:false 3:false"
            && projReadyFlags(beforePoll.view) == [false, false, false],
          "P3→P5 #611 未 poll：房主心跳过期后成员适配器投影立即清除全部 Ready（含本机与第三方成员）")
    check(projHas(beforePoll.diagnostics) {
        if case .hostUnreachable(.heartbeatExpired) = $0 { return true }; return false
    }, "P3→P5 #611 未 poll：诊断记录 hostUnreachable(.heartbeatExpired)")
    check(projMember(beforePoll.view, 1)?.presence.state == "unknown"
            && projMember(beforePoll.view, 1)?.presence.evidence == "staleReport"
            && projMember(beforePoll.view, 3)?.presence.state == "online"
            && projMember(beforePoll.view, 3)?.presence.evidence == "localDirect",
          "P3→P5 #611 未 poll：房主退化为 unknown / staleReport，本机仍为 online / localDirect")
    // 严格只读：poll 前适配器内部状态未被投影改动
    let snapBeforePoll = member3.projectionSnapshot()
    check(snapBeforePoll.peerSnapshots[.host]?.presence == .online
            && snapBeforePoll.localSnapshot?.isReady == true
            && snapBeforePoll.confirmedState?.readyMembers == [projMember(2), projMember(3)],
          "P3→P5 #611 只读：投影未修改真实成员适配器的 peer presence、localReady 或权威状态")

    // 调用 member3.poll 后：汇聚器确认房主离线并清本机 Ready，投影结果与 poll 前一致
    member3.poll(at: rig.clock.time)
    let snapAfterPoll = member3.projectionSnapshot()
    check(snapAfterPoll.peerSnapshots[.host]?.presence == .offline && snapAfterPoll.localSnapshot?.isReady == false,
          "P3→P5 #611 夹具：member3.poll 后汇聚器确认房主离线并清本机 Ready")
    let afterPoll = RoomV2StateProjector.project(memberAdapter: member3, localObservation: projIdleObs, wallClockMs: projWallBase + 1100)
    check(!afterPoll.hostFresh && afterPoll.view.stale
            && projReadyMap(afterPoll.view) == "1:false 2:false 3:false"
            && projComparable(afterPoll.view) == projComparable(beforePoll.view),
          "P3→P5 #611 poll 后：成员适配器投影与 poll 前视图完全一致")
}

private func p3AdapterProjectionLinksLossRecoveryTests() {
    let rig = ProjAdapterRig(hostDisplayName: "HostMac")
    let member2 = rig.addMember(seed: 2, displayName: "Member2", kinds: [.ethernet, .wifi])
    rig.heartbeatPass()

    guard let assigned = rig.host.confirmedState?.assigning(projMember(2), to: .red2) else {
        check(false, "P3→P5 链路夹具：分配站位")
        return
    }
    check(rig.host.update(assigned, kind: .station, at: rig.clock.time), "P3→P5 链路夹具：广播站位")
    check(member2.send(.ready, body: .readyRequest(true), at: rig.clock.time), "P3→P5 链路夹具：成员 2 Ready")
    rig.heartbeatPass()

    // 1) 单路 Wi-Fi 断开：以太网仍健康，双方投影保持在线、Ready、以太网 available + Wi-Fi down
    rig.links(for: member2, kind: .wifi).first?.client.drop()
    rig.heartbeatPass()
    let hostOneDown = RoomV2StateProjector.project(hostAdapter: rig.host, localObservation: projIdleObs, wallClockMs: projWallBase + 300)
    let m2OneDown = RoomV2StateProjector.project(memberAdapter: member2, localObservation: projIdleObs, wallClockMs: projWallBase + 300)
    check(projMember(hostOneDown.view, 2)?.presence.state == "online"
            && projMember(hostOneDown.view, 2)?.ready == true
            && projLinks(projMember(hostOneDown.view, 2)!, "ethernet").first?.state == "available"
            && projLinks(projMember(hostOneDown.view, 2)!, "wifi").first?.state == "down",
          "P3→P5 链路：单路 Wi-Fi 断开后房主端投影保持在线与 Ready，Wi-Fi 呈现 down")
    check(m2OneDown.hostFresh && !m2OneDown.view.stale
            && projMember(m2OneDown.view, 2)?.ready == true
            && projLinks(projMember(m2OneDown.view, 1)!, "ethernet").first?.state == "available"
            && projLinks(projMember(m2OneDown.view, 1)!, "wifi").first?.state == "down",
          "P3→P5 链路：单路 Wi-Fi 断开后成员端投影保持房主新鲜、以太网可用、Wi-Fi down")

    // 2) 最后一路以太网也断开：双方全部链路 down，房主端判离线并撤 Ready，成员端 hostFresh = false / stale = true / Ready 全清
    rig.links(for: member2, kind: .ethernet).first?.client.drop()
    let hostAllDown = RoomV2StateProjector.project(hostAdapter: rig.host, localObservation: projIdleObs, wallClockMs: projWallBase + 400)
    let m2AllDown = RoomV2StateProjector.project(memberAdapter: member2, localObservation: projIdleObs, wallClockMs: projWallBase + 400)
    check(projMember(hostAllDown.view, 2)?.presence.state == "offline"
            && projMember(hostAllDown.view, 2)?.ready == false
            && projMember(hostAllDown.view, 2)!.roomLinks.allSatisfy { $0.state == "down" },
          "P3→P5 链路：全链路断开后房主端投影判成员 2 离线、撤 Ready 且路径全 down")
    check(!m2AllDown.hostFresh && m2AllDown.view.stale
            && projMember(m2AllDown.view, 2)?.ready == false
            && projMember(m2AllDown.view, 1)!.roomLinks.allSatisfy { $0.state == "down" && $0.stale },
          "P3→P5 链路：全链路断开后成员端投影 hostFresh = false、stale = true、Ready 清零、路径 down + stale")

    // 3) 经真实 P3 适配器以新 instanceID 重连并恢复心跳：路径折叠为新一代 available、站位保留、Ready 须显式重新确认
    rig.heartbeatPass()
    _ = rig.attach(member2, kind: .ethernet, instance: 2)
    rig.heartbeatPass()
    let hostRejoined = RoomV2StateProjector.project(hostAdapter: rig.host, localObservation: projIdleObs, wallClockMs: projWallBase + 600)
    let m2Rejoined = RoomV2StateProjector.project(memberAdapter: member2, localObservation: projIdleObs, wallClockMs: projWallBase + 600)
    check(projMember(hostRejoined.view, 2)?.presence.state == "online"
            && projMember(hostRejoined.view, 2)?.station == 1
            && projMember(hostRejoined.view, 2)?.ready == false
            && projLinks(projMember(hostRejoined.view, 2)!, "ethernet").count == 1
            && projLinks(projMember(hostRejoined.view, 2)!, "ethernet").first?.state == "available",
          "P3→P5 链路恢复：重连后房主端恢复在线、以太网折叠为单条新一代 available、保留站位且不自动恢复 Ready")
    check(m2Rejoined.hostFresh && !m2Rejoined.view.stale
            && projMember(m2Rejoined.view, 2)?.station == 1
            && projMember(m2Rejoined.view, 2)?.ready == false
            && projLinks(projMember(m2Rejoined.view, 1)!, "ethernet").count == 1
            && projLinks(projMember(m2Rejoined.view, 1)!, "ethernet").first?.state == "available",
          "P3→P5 链路恢复：重连后成员端恢复房主新鲜、以太网折叠为新一代 available、Ready 仍为 false")

    check(member2.acknowledgeLocalReady(), "P3→P5 链路恢复：成员显式重新确认 Ready 资格")
    check(member2.send(.ready, body: .readyRequest(true), at: rig.clock.time), "P3→P5 链路恢复：成员重新发 Ready")
    rig.heartbeatPass()
    let m2ReadyAgain = RoomV2StateProjector.project(memberAdapter: member2, localObservation: projIdleObs, wallClockMs: projWallBase + 700)
    check(projMember(m2ReadyAgain.view, 2)?.ready == true,
          "P3→P5 链路恢复：显式重新确认并经权威采纳后 Ready 正常恢复")
}

private func p3AdapterProjectionTerminatedAndStoppedTests() {
    // A. 协议冲突终结房间：注入同键异载荷帧，核对房主与健康成员的终结快照与投影
    let rig = ProjAdapterRig(hostDisplayName: "HostMac")
    let member2 = rig.addMember(seed: 2, displayName: "Member2", kinds: [.ethernet, .wifi])
    let member3 = rig.addMember(seed: 3, displayName: "Member3", kinds: [.ethernet])
    rig.heartbeatPass()

    guard let assigned = rig.host.confirmedState?.assigning(projMember(2), to: .red2)?.assigning(projMember(3), to: .blue2) else {
        check(false, "P3→P5 终结夹具：站位分配")
        return
    }
    _ = rig.host.update(assigned, kind: .station, at: rig.clock.time)
    _ = member2.send(.ready, body: .readyRequest(true), at: rig.clock.time)
    _ = member3.send(.ready, body: .readyRequest(true), at: rig.clock.time)
    rig.heartbeatPass()

    check(member2.send(.log, body: .data(Data("first-log".utf8)), at: rig.clock.time),
          "P3→P5 终结夹具：成员 2 发送首份日志")
    guard let ethPair = rig.links(for: member2, kind: .ethernet).first,
          let wifiPair = rig.links(for: member2, kind: .wifi).first,
          let rawLog = ethPair.client.writes.last,
          case .success(.ordinary(var forged)) = MatchRoomMultilinkCodec.decode(rawLog),
          forged.kind == .log else {
        check(false, "P3→P5 终结夹具：捕获成员 2 的日志帧以构造同键异载荷冲突")
        return
    }
    forged.body = .data(Data("conflicting-log".utf8))
    wifiPair.server.onFrame?(projEncode(.ordinary(forged)))

    let hostTermSnap = rig.host.projectionSnapshot()
    let m3TermSnap = member3.projectionSnapshot()
    check(hostTermSnap.terminated && hostTermSnap.terminationReason == .messageConflict,
          "P3→P5 终结快照：房主原子快照准确记录 terminationReason == .messageConflict")
    check(m3TermSnap.terminated && m3TermSnap.terminationReason == .inconsistentState,
          "P3→P5 终结快照：健康成员 3 收到终态拒绝后原子快照准确记录 terminationReason == .inconsistentState")

    let hostTermProj = RoomV2StateProjector.project(hostAdapter: rig.host, localObservation: projIdleObs, wallClockMs: projWallBase + 500)
    check(projHas(hostTermProj.diagnostics) { if case .roomTerminated(.messageConflict) = $0 { return true }; return false }
            && projHas(hostTermProj.diagnostics) { if case .presenceProtocolConflict(let id) = $0 { return id == projMember(2) }; return false }
            && hostTermProj.view.members.allSatisfy { !$0.ready }
            && projMember(hostTermProj.view, 2)?.presence.state == "unknown"
            && projMember(hostTermProj.view, 2)!.roomLinks.allSatisfy { $0.state == "protocolConflict" },
          "P3→P5 终结投影：房主侧保留 roomTerminated / presenceProtocolConflict / 路径 protocolConflict 且全员无 Ready")

    let m3TermProj = RoomV2StateProjector.project(memberAdapter: member3, localObservation: projIdleObs, wallClockMs: projWallBase + 500)
    check(!m3TermProj.hostFresh && m3TermProj.view.stale
            && projHas(m3TermProj.diagnostics) { if case .roomTerminated(.inconsistentState) = $0 { return true }; return false }
            && m3TermProj.view.members.allSatisfy { !$0.ready }
            && m3TermProj.view.members.allSatisfy { $0.memberID == 3 || $0.presence.state == "unknown" },
          "P3→P5 终结投影：成员 3 侧 hostFresh = false、stale = true、保留 roomTerminated(.inconsistentState) 且远端全 unknown")

    // B. stop() 终态门闩：停止后 projectionSnapshot() 仍可安全只读调用且标记 isStopped = true
    let stopRig = ProjAdapterRig(hostDisplayName: "StopHost")
    let stopMember = stopRig.addMember(seed: 2, displayName: "StopMember", kinds: [.ethernet])
    stopRig.heartbeatPass()
    stopMember.stop()
    stopRig.host.stop()
    let stoppedHostSnap = stopRig.host.projectionSnapshot()
    let stoppedMemberSnap = stopMember.projectionSnapshot()
    check(stoppedHostSnap.isStopped && !stoppedHostSnap.terminated
            && stoppedMemberSnap.isStopped && !stoppedMemberSnap.terminated,
          "P3→P5 停止快照：stop() 后 isStopped = true 且与协议冲突 terminated 区分")
    let stoppedMemberProj = RoomV2StateProjector.project(memberAdapter: stopMember, localObservation: projIdleObs, wallClockMs: projWallBase + 600)
    check(!stoppedMemberProj.hostFresh && stoppedMemberProj.view.stale
            && stoppedMemberProj.view.members.allSatisfy { !$0.ready },
          "P3→P5 停止投影：stop() 后成员视图退化为 stale、无 Ready，不崩溃")
}

private func p3AdapterProjectionWallClockAndBoundaryTests() {
    // 1) 未收到 JoinAccept 的成员适配器：返回 idle + noAuthoritativeState，保留 localDisplayName 与 roomCode
    let clock = MatchRoomLoopbackClock()
    clock.time = 12.5
    let pending = MatchRoomMultilinkMemberAdapter(
        roomCode: MatchRoomCode("004218")!,
        displayName: "PendingDS",
        localMembershipID: projMembership(projMember(2)),
        timings: projTimings(),
        queueLimits: projLimits(),
        dedupWindow: 16,
        clock: clock
    )
    let pendingSnap = pending.projectionSnapshot()
    check(pendingSnap.role == .member && pendingSnap.roomID == nil && pendingSnap.localMemberID == nil
            && pendingSnap.roomCode.rawValue == "004218" && pendingSnap.now == 12.5
            && pendingSnap.confirmedState == nil && pendingSnap.localSnapshot == nil
            && pendingSnap.peerSnapshots.isEmpty && pendingSnap.pathSnapshots.isEmpty
            && pendingSnap.terminationReason == nil && !pendingSnap.terminated && !pendingSnap.isStopped
            && pendingSnap.localDisplayName == "PendingDS" && pendingSnap.memberDisplayNames.isEmpty,
          "P3→P5 边界：未完成初次入房的成员快照字段诚实为 nil / 空")
    let pendingProj = RoomV2StateProjector.project(memberAdapter: pending, localObservation: projIdleObs, wallClockMs: projWallBase)
    check(pendingProj.view == .idle && pendingProj.input == nil && !pendingProj.hostFresh
            && pendingProj.diagnostics == [.noAuthoritativeState],
          "P3→P5 边界：未完成初次入房的成员投影退回 idle 并记 noAuthoritativeState")

    // 2) #583 单调时钟与墙钟严格分离：单调时间绝不泄漏进 updatedAtMs；传入墙钟锚点时按差值换算
    let rig = ProjAdapterRig(hostDisplayName: "ClockHost")
    rig.clock.time = 4321.5
    let member2 = rig.addMember(seed: 2, displayName: "ClockMember", kinds: [.ethernet])
    rig.heartbeatPass(step: 0.1) // clock.time == 4321.6, lastFreshPeerAt == 4321.6
    rig.clock.time += 0.2        // clock.time == 4321.8, delta == 0.2s == 200ms

    let noWallHost = RoomV2StateProjector.project(hostAdapter: rig.host, localObservation: projIdleObs, wallClockMs: nil)
    let noWallMember = RoomV2StateProjector.project(memberAdapter: member2, localObservation: projIdleObs, wallClockMs: nil)
    check(noWallHost.view.updatedAtMs == nil && noWallHost.view.members.allSatisfy { $0.presence.updatedAtMs == nil }
            && projHas(noWallHost.diagnostics) { if case .wallClockUnavailable = $0 { return true }; return false },
          "P3→P5 #583：房主端未传墙钟时所有 updatedAtMs 为 nil，绝不把单调时钟 4321.8s 写进时间戳")
    check(noWallMember.view.updatedAtMs == nil && noWallMember.view.members.allSatisfy { $0.presence.updatedAtMs == nil }
            && projHas(noWallMember.diagnostics) { if case .wallClockUnavailable = $0 { return true }; return false },
          "P3→P5 #583：成员端未传墙钟时所有 updatedAtMs 为 nil，绝不把单调时钟写进时间戳")

    let anchorMs: UInt64 = projWallBase + 5_000
    let peerReport = RoomV2PeerReportInput(
        robot: RoomV2RobotInput(connection: .connected, linkKind: .wifi),
        emergency: RoomV2EmergencyInput(state: .latched, originMemberID: 2, incidentSequence: 9, lastKnownState: .latched),
        reportedAt: rig.clock.time - 0.05
    )
    let localEmg = RoomV2EmergencyInput(state: .latched, originMemberID: 2, incidentSequence: 9,
                                        updatedAtMs: anchorMs, lastKnownState: .latched)
    let latchedObs = RoomLocalObservation(robotCommState: "connected", localEstopLatched: true, updatedAtMs: anchorMs)
    let withWallHost = RoomV2StateProjector.project(
        hostAdapter: rig.host,
        localObservation: latchedObs,
        localDeviceID: projDeviceID(projHost),
        localOS: projOS(projHost),
        wallClockMs: anchorMs,
        localEmergency: localEmg,
        localRobotLinkKind: .ethernet,
        peerReports: [projMember(2): peerReport],
        reportLifetime: 0.5
    )
    check(withWallHost.view.updatedAtMs == String(anchorMs)
            && projMember(withWallHost.view, 2)?.presence.updatedAtMs == String(anchorMs - 200),
          "P3→P5 #583：提供墙钟锚点时按单调差值换算对端 presence.updatedAtMs（期望 \(anchorMs - 200)，实际 \(projMember(withWallHost.view, 2)?.presence.updatedAtMs ?? "nil")）")
    check(projMember(withWallHost.view, 1)?.robot.connection == "connected"
            && projMember(withWallHost.view, 1)?.robot.linkKind == "ethernet"
            && projMember(withWallHost.view, 1)?.emergency.state == "latched"
            && projMember(withWallHost.view, 1)?.emergency.originMemberID == 2
            && projMember(withWallHost.view, 1)?.emergency.incidentSequence == "9"
            && projMember(withWallHost.view, 1)?.emergency.updatedAtMs == String(anchorMs)
            && projMember(withWallHost.view, 2)?.robot.connection == "connected"
            && projMember(withWallHost.view, 2)?.robot.linkKind == "wifi"
            && projMember(withWallHost.view, 2)?.emergency.state == "latched",
          "P3→P5 投影：localObservation / localEmergency / localRobotLinkKind / peerReports / reportLifetime 全字段穿透一致")

    // snapshot / context 入口与 adapter 快捷入口逐字段一致
    let viaContext = RoomV2StateProjector.project(
        hostAdapter: rig.host,
        context: RoomV2ProjectionContext(
            localObservation: latchedObs,
            localDeviceID: projDeviceID(projHost),
            localOS: projOS(projHost),
            wallClockMs: anchorMs,
            localEmergency: localEmg,
            localRobotLinkKind: .ethernet,
            peerReports: [projMember(2): peerReport],
            reportLifetime: 0.5
        )
    )
    let viaSnapshot = RoomV2StateProjector.project(
        rig.host.projectionSnapshot(),
        context: RoomV2ProjectionContext(
            localObservation: latchedObs,
            localDeviceID: projDeviceID(projHost),
            localOS: projOS(projHost),
            wallClockMs: anchorMs,
            localEmergency: localEmg,
            localRobotLinkKind: .ethernet,
            peerReports: [projMember(2): peerReport],
            reportLifetime: 0.5
        )
    )
    check(viaContext.view == withWallHost.view && viaContext.input == withWallHost.input
            && viaSnapshot.view == withWallHost.view && viaSnapshot.diagnostics == withWallHost.diagnostics,
          "P3→P5 投影：project(hostAdapter:...) / project(hostAdapter:context:) / project(snapshot, context:) 输出逐字段一致")

    // 3) 非法时钟读数（NaN）：房主与成员适配器投影都退回 idle + invalidClock
    rig.clock.time = .nan
    let nanHost = RoomV2StateProjector.project(hostAdapter: rig.host, localObservation: projIdleObs, wallClockMs: anchorMs)
    let nanMember = RoomV2StateProjector.project(memberAdapter: member2, localObservation: projIdleObs, wallClockMs: anchorMs)
    check(nanHost.view == .idle && nanHost.diagnostics == [.invalidClock]
            && nanMember.view == .idle && nanMember.diagnostics == [.invalidClock],
          "P3→P5 边界：适配器时钟为 NaN 时房主与成员投影均退回 idle 并记 invalidClock")
}

private func p3AdapterProjectionReadOnlyAndReentrancyTests() {
    let rig = ProjAdapterRig(hostDisplayName: "ReadOnlyHost")
    let member2 = rig.addMember(seed: 2, displayName: "ReadOnlyMember", kinds: [.ethernet, .wifi])
    rig.heartbeatPass()
    if let assigned = rig.host.confirmedState?.assigning(projMember(2), to: .red2) {
        _ = rig.host.update(assigned, kind: .station, at: rig.clock.time)
        _ = member2.send(.ready, body: .readyRequest(true), at: rig.clock.time)
        rig.heartbeatPass()
    }

    // 推进到心跳过期之后（未 poll）：重复投影最容易暴露误调 poll 或误改状态
    rig.clock.time += 0.9
    var hostEffectsFired = 0
    var memberEffectsFired = 0
    rig.host.onEffects = { hostEffectsFired += $0.count }
    member2.onEffects = { memberEffectsFired += $0.count }

    let hostSnapBefore = rig.host.projectionSnapshot()
    let memberSnapBefore = member2.projectionSnapshot()
    let writesBefore = rig.totalWrites()
    let hostConnBefore = rig.host.activeConnectionCount
    let memberConnBefore = member2.activeConnectionCount

    var firstHostProj: RoomV2Projection?
    var firstMemberProj: RoomV2Projection?
    for _ in 0..<10 {
        let hp = RoomV2StateProjector.project(hostAdapter: rig.host, localObservation: projIdleObs, wallClockMs: projWallBase + 1000)
        let mp = RoomV2StateProjector.project(memberAdapter: member2, localObservation: projIdleObs, wallClockMs: projWallBase + 1000)
        if let firstHostProj {
            check(hp.view == firstHostProj.view && hp.input == firstHostProj.input
                    && hp.hostFresh == firstHostProj.hostFresh && hp.diagnostics == firstHostProj.diagnostics,
                  "P3→P5 只读稳定性：房主适配器连续 10 次投影结果逐字段一致")
        } else {
            firstHostProj = hp
        }
        if let firstMemberProj {
            check(mp.view == firstMemberProj.view && mp.input == firstMemberProj.input
                    && mp.hostFresh == firstMemberProj.hostFresh && mp.diagnostics == firstMemberProj.diagnostics,
                  "P3→P5 只读稳定性：成员适配器连续 10 次投影结果逐字段一致")
        } else {
            firstMemberProj = mp
        }
        check(rig.host.projectionSnapshot() == hostSnapBefore && member2.projectionSnapshot() == memberSnapBefore,
              "P3→P5 只读不变性：反复投影前后房主与成员的原子快照逐字段不变")
    }
    check(rig.totalWrites() == writesBefore && hostEffectsFired == 0 && memberEffectsFired == 0
            && rig.host.activeConnectionCount == hostConnBefore && member2.activeConnectionCount == memberConnBefore,
          "P3→P5 只读不变性：反复投影零网络写入、零 onEffects 触发、活跃连接数不变")

    // 重入安全：在 onEffects 回调内同步调用 projectionSnapshot() 与 project(...) 绝不死锁
    let reentrantRig = ProjAdapterRig(hostDisplayName: "ReentrantHost")
    let reentrantMember = reentrantRig.addMember(seed: 2, displayName: "ReentrantMember", kinds: [.ethernet])
    reentrantRig.heartbeatPass()
    var hostCallbackViews = 0
    var memberCallbackViews = 0
    reentrantRig.host.onEffects = { _ in
        let proj = RoomV2StateProjector.project(hostAdapter: reentrantRig.host, localObservation: projIdleObs, wallClockMs: projWallBase)
        if proj.view.protocolVersion == "msrm-v2" { hostCallbackViews += 1 }
    }
    reentrantMember.onEffects = { _ in
        let proj = RoomV2StateProjector.project(memberAdapter: reentrantMember, localObservation: projIdleObs, wallClockMs: projWallBase)
        if proj.view.protocolVersion == "msrm-v2" { memberCallbackViews += 1 }
    }
    if let next = reentrantRig.host.confirmedState?.assigning(projMember(2), to: .blue1) {
        _ = reentrantRig.host.update(next, kind: .station, at: reentrantRig.clock.time)
    }
    check(hostCallbackViews > 0 && memberCallbackViews > 0,
          "P3→P5 锁安全：在 onEffects 回调内读取 projectionSnapshot() 与投影无死锁且视图有效（host=\(hostCallbackViews), member=\(memberCallbackViews)）")
}
