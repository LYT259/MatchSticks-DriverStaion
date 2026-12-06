import Foundation
import DSCore

// MARK: 内存回环传输（测试专用；ADR-0017 验证手段）
//
// 不绑 socket、不占端口，macOS / Linux / Windows 同一套断言。
// 每条「成员 ↔ 房主」链路的两个方向可以单独切断、扣留与恢复；时间由手动时钟推进，没有任何真实等待。
// 每一帧都真的经过 MatchRoomFrame 编码与解码，所以这里同时也是端到端的线上字节验证。
// 只回给当事人的帧（入房确认、拒绝）按真实传输层的做法单播给发出那条命令的成员，别的成员看不到；
// 要验证「单播帧泄漏给别人」时，再用 inject 直接塞给别的成员。

final class MatchRoomLoopbackClock: MatchRoomClock, @unchecked Sendable {
    var time: TimeInterval = 0
    func now() -> TimeInterval { time }
}

final class MatchRoomLoopback {
    /// 测试用时间参数：短周期、短超时，场景几秒内走完。
    static let timings = MatchRoomTimings(heartbeatInterval: 1, armingInterval: 0.2, memberTimeout: 3, hostTimeout: 3,
                                          roomLostTimeout: 20, reservationRetention: 10, startLead: 2, joinTimeout: 2)

    final class Node {
        let key: String
        var client: MatchRoomClient
        var toHost = true
        var toClient = true
        var holdHostFrames = false
        /// 丢弃发给该成员的这几种房主帧，其余照常：模拟「这一帧丢了」。
        var droppedFrameTypes: Set<UInt8> = []
        /// 模拟本机卡顿：暂停期间不轮询该成员（收帧照常）。
        var paused = false
        /// 最近一次在房间里时的成员身份（离房命令投递时用）。
        var lastMemberID: MatchRoomMemberID?
        var held: [Data] = []
        var outbox: [MatchRoomMessage] = []
        var notices: [MatchRoomOutput] = []
        var sent: [MatchRoomCommand] = []
        var received: [MatchRoomEvent] = []
        var revisions: [UInt64] = []

        init(key: String, seed: UInt64, clock: MatchRoomLoopbackClock, timings: MatchRoomTimings) {
            self.key = key
            client = MatchRoomClient(random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: seed)),
                                     clock: clock, timings: timings)
        }
    }

    private struct Outgoing {
        let message: MatchRoomMessage
        /// nil = 广播给全体；否则只发给发出那条命令的成员。
        let target: Node?
        /// 场景故意让传输层把来源认错（冒充测试）：房主的回帧会写给被冒充的那位，这是场景要的结果，不算夹具出错。
        var forgedAssociation = false
    }

    let clock = MatchRoomLoopbackClock()
    let timings: MatchRoomTimings
    var host: MatchRoomHost
    private(set) var nodes: [Node] = []
    /// 可以让某个成员收不到的那几种房主帧。
    enum FrameKind {
        /// 开赛帧。
        case start
        /// 结束帧。
        case end
        /// 权威快照。
        case snapshots
    }

    /// 各种帧在线上的类型码：从一帧真实的编码结果里读，测试不依赖内部常量。
    private static let frameTypeCodes: [FrameKind: UInt8] = {
        let header = MatchRoomEventHeader(roomID: MatchRoomID(rawValue: 1), revision: 1, hostNowMs: 0, audience: .broadcast)
        let probes: [(FrameKind, MatchRoomEvent)] = [
            (.start, .matchStarted(
                header: header,
                match: MatchRoomMatch(id: roomMatch(1), startAtMs: 1_000, participants: [
                    MatchRoomParticipant(id: .host, name: "DS H", station: .red1),
                ]), schedule: MatchRoomSchedule())),
            (.end, .matchEnded(header: header, matchID: roomMatch(1), reason: .completed)),
            (.snapshots, .snapshot(
                header: header,
                value: MatchRoomSnapshot(roomCode: MatchRoomCode("000000")!, state: .lobby,
                                         schedule: MatchRoomSchedule(), members: [
                    MatchRoomMemberInfo(id: .host, name: "DS H", station: .red1, isHost: true, isReady: false),
                ]))),
        ]
        var codes: [FrameKind: UInt8] = [:]
        for (kind, event) in probes {
            let frame = (try? MatchRoomFrame.encode(.event(event))) ?? Data()
            codes[kind] = frame.count > 6 ? frame[6] : 0
        }
        return codes
    }()

    private var hostOutbox: [Outgoing] = []
    private var hostNoticeBox: [MatchRoomOutput] = []
    private(set) var framesDelivered = 0
    private(set) var framesDropped = 0
    private(set) var snapshots: [MatchRoomSnapshot] = []
    private(set) var failures: [String] = []
    private(set) var largestFrame = 0

    init(timings: MatchRoomTimings = MatchRoomLoopback.timings, seed: UInt64 = 0x1000) {
        self.timings = timings
        host = MatchRoomHost(random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: seed)),
                             clock: clock, timings: timings)
    }

    var now: TimeInterval { clock.time }

    // MARK: 夹具自检

    /// 每个场景末尾调用：回环本身没有出过错，房主发过的每一份快照都自洽，成员看到的版本号从不倒退。
    func assertConsistent() {
        check(failures.isEmpty, "the loopback harness stayed healthy: \(failures.prefix(3))")
        check(snapshots.allSatisfy(\.isValid), "every snapshot the host ever emitted is self-consistent")
        check(largestFrame <= MatchRoomProtocol.maxFrameSize,
              "no frame ever approached the size limit (largest \(largestFrame) bytes)")
        check(framesDelivered > 0, "the scenario really moved frames through the encoder and the decoder")
        for node in nodes {
            check(node.revisions == node.revisions.sorted(), "\(node.key) only ever saw non-decreasing revisions")
            check(node.held.isEmpty, "\(node.key) has no held frames left at the end of the scenario")
        }
    }

    // MARK: 操作入口

    func hostCall(_ body: (inout MatchRoomHost, TimeInterval) -> [MatchRoomOutput]) {
        var inbox: [MatchRoomMessage] = []
        collect(body(&host, clock.time), into: &inbox, notices: &hostNoticeBox)
        hostOutbox += inbox.map { Outgoing(message: $0, target: nil) }
        pump()
    }

    func nodeCall(_ key: String, _ body: (inout MatchRoomClient, TimeInterval) -> [MatchRoomOutput]) {
        guard let node = node(key) else {
            failures.append("no node named \(key)")
            return
        }
        noteIdentity(node)
        collect(body(&node.client, clock.time), into: &node.outbox, notices: &node.notices)
        pump()
    }

    @discardableResult
    func createRoom(name: String = "DS H") -> MatchRoomLoopback {
        hostCall { host, now in host.createRoom(name: name, at: now) }
        return self
    }

    func addNode(_ key: String) {
        nodes.append(Node(key: key, seed: UInt64(nodes.count + 1), clock: clock, timings: timings))
    }

    @discardableResult
    func join(_ key: String, code: MatchRoomCode? = nil) -> MatchRoomLoopback {
        if node(key) == nil { addNode(key) }
        guard let roomCode = code ?? host.roomCode else {
            failures.append("join(\(key)) without a room code")
            return self
        }
        nodeCall(key) { client, now in client.join(code: roomCode, name: "DS \(key.uppercased())", at: now) }
        return self
    }

    func setReady(_ key: String, _ ready: Bool = true) {
        nodeCall(key) { client, _ in client.setReady(ready) }
    }

    func setDuration(_ key: String, _ seconds: Int, _ phase: MatchRoomPhase) {
        nodeCall(key) { client, _ in client.setDuration(seconds, for: phase) }
    }

    func startMatch() { hostCall { host, now in host.startMatch(at: now) } }
    func abortMatch() { hostCall { host, now in host.abortMatch(at: now) } }
    func returnToLobby() { hostCall { host, now in host.returnToLobby(at: now) } }
    func closeRoom() { hostCall { host, now in host.closeRoom(at: now) } }

    func cut(_ key: String, toHost: Bool, toClient: Bool) {
        guard let node = node(key) else {
            failures.append("cut(\(key)) on a missing node")
            return
        }
        node.toHost = toHost
        node.toClient = toClient
    }

    func hold(_ key: String, _ holding: Bool) {
        node(key)?.holdHostFrames = holding
    }

    /// 让某成员收不到某一种房主帧（其余帧照常投递），或恢复。
    func dropFrames(_ key: String, _ kind: FrameKind, _ dropping: Bool) {
        guard let node = node(key) else {
            failures.append("dropFrames(\(key)) on a missing node")
            return
        }
        let type = Self.frameTypeCodes[kind] ?? 0
        if dropping {
            node.droppedFrameTypes.insert(type)
        } else {
            node.droppedFrameTypes.remove(type)
        }
    }

    /// 把时钟按固定步长往前推，每一步房主与每个成员各轮询一次。
    func advance(_ seconds: TimeInterval, step: TimeInterval = 0.1) {
        for _ in 0..<Int((seconds / step).rounded()) {
            clock.time += step
            tick()
        }
    }

    /// 把一段外部字节直接交给成员端（绕过编码，用来注入损坏、过期或伪造的帧）。
    func inject(_ key: String, raw data: Data) {
        guard let node = node(key) else {
            failures.append("inject into missing node \(key)")
            return
        }
        noteIdentity(node)
        collect(node.client.receive(data, at: clock.time), into: &node.outbox, notices: &node.notices)
        pump()
    }

    /// 成员绕过本地接口，直接向房主发一条命令。返回房主因此发出的事件。
    @discardableResult
    func wireCommand(from key: String, sender override: MatchRoomSender? = nil,
                     _ command: MatchRoomCommand) -> [MatchRoomEvent] {
        guard let node = node(key) else {
            failures.append("wireCommand from missing node \(key)")
            return []
        }
        guard let data = try? MatchRoomFrame.encode(.command(command)) else {
            failures.append("wireCommand could not encode \(command)")
            return []
        }
        return deliverToHost(data, from: node, sender: override ?? sender(for: node))
    }

    // MARK: 观测

    func client(_ key: String) -> MatchRoomClient? { node(key)?.client }

    func memberID(_ key: String) -> MatchRoomMemberID {
        guard let id = node(key)?.client.memberID else {
            failures.append("\(key) has no member ID")
            return MatchRoomMemberID(rawValue: 0)
        }
        return id
    }

    /// 取走并清空某成员自上次以来的本机输出（不含待发消息）。
    func notices(_ key: String) -> [MatchRoomOutput] {
        guard let node = node(key) else {
            failures.append("notices from missing node \(key)")
            return []
        }
        let taken = node.notices
        node.notices = []
        return taken
    }

    func localEvents(_ key: String) -> [MatchRoomLocalEvent] {
        notices(key).compactMap { output in
            if case .local(let event) = output { return event }
            return nil
        }
    }

    func safetyEvents(_ key: String) -> [MatchRoomSafetyReason] {
        notices(key).compactMap { output in
            if case .disableAndAbort(let reason, _) = output { return reason }
            return nil
        }
    }

    func takeHostNotices() -> [MatchRoomOutput] {
        let taken = hostNoticeBox
        hostNoticeBox = []
        return taken
    }

    func hostLocalEvents() -> [MatchRoomLocalEvent] {
        takeHostNotices().compactMap { output in
            if case .local(let event) = output { return event }
            return nil
        }
    }

    func hostSafetyEvents() -> [MatchRoomSafetyReason] {
        takeHostNotices().compactMap { output in
            if case .disableAndAbort(let reason, _) = output { return reason }
            return nil
        }
    }

    func heartbeatCount(_ key: String) -> Int {
        node(key)?.sent.filter { if case .heartbeat = $0 { return true }; return false }.count ?? 0
    }

    func commandCount(_ key: String) -> Int { node(key)?.sent.count ?? 0 }

    // MARK: 投递

    private func node(_ key: String) -> Node? { nodes.first { $0.key == key } }

    private func collect(_ outputs: [MatchRoomOutput], into inbox: inout [MatchRoomMessage],
                         notices: inout [MatchRoomOutput]) {
        for output in outputs {
            switch output {
            case .transmit(let message): inbox.append(message)
            default: notices.append(output)
            }
        }
    }

    private func tick() {
        let now = clock.time
        var inbox: [MatchRoomMessage] = []
        collect(host.poll(at: now), into: &inbox, notices: &hostNoticeBox)
        hostOutbox += inbox.map { Outgoing(message: $0, target: nil) }
        for node in nodes where !node.paused {
            noteIdentity(node)
            collect(node.client.poll(at: now), into: &node.outbox, notices: &node.notices)
        }
        pump()
    }

    /// 模拟本机卡顿：暂停期间成员端不轮询，时间照走。
    func pause(_ key: String, _ paused: Bool) {
        node(key)?.paused = paused
    }

    /// 某成员到目前为止发出过的全部命令。
    func sentCommands(_ key: String) -> [MatchRoomCommand] { node(key)?.sent ?? [] }

    /// 清空所有成员与房主已累积的本机输出，让场景从干净的观测点开始。
    func drainAll() {
        for node in nodes { node.notices = [] }
        hostNoticeBox = []
    }

    /// 传输层视角的成员身份：入房 / 重连途中来源还没关联成员；
    /// 成员刚离房时，它队列里还没发出的命令仍按它刚才的身份投递（入口阶段只会发出离房命令）。
    private func sender(for node: Node) -> MatchRoomSender {
        let id = node.client.memberID ?? node.lastMemberID
        switch node.client.stage {
        case .inRoom, .hostLost, .entry:
            return id.map { .member($0) } ?? .unassociated
        case .joining, .rejoining:
            return .unassociated
        }
    }

    private func frame(_ message: MatchRoomMessage) -> Data? {
        do {
            let data = try MatchRoomFrame.encode(message)
            largestFrame = max(largestFrame, data.count)
            return data
        } catch {
            failures.append("the room core refused to encode its own message: \(error)")
            return nil
        }
    }

    private func pump() {
        for _ in 0..<200 {
            let outgoing = hostOutbox
            hostOutbox = []
            for item in outgoing {
                // 只回给当事人的帧不该从广播口出来——那等于把别人的重连凭证发给了全房间。
                if item.target == nil, case .event(let event) = item.message, event.header.audience == .sender {
                    failures.append("the host broadcast a sender-only event: \(event.header)")
                }
                guard let data = frame(item.message) else { continue }
                for node in nodes where item.target == nil || item.target === node {
                    if data.count > 6, node.droppedFrameTypes.contains(data[6]) {
                        framesDropped += 1
                        continue
                    }
                    if node.holdHostFrames {
                        node.held.append(data)
                    } else if node.toClient {
                        deliverToNode(data, node, checkAddress: !item.forgedAssociation)
                    } else {
                        framesDropped += 1
                    }
                }
            }
            var sentAnything = false
            for node in nodes {
                let commands = node.outbox
                node.outbox = []
                guard !commands.isEmpty else { continue }
                // 这批命令按成员发出它们时的身份投递：刚离房的成员此刻已在入口，身份取它离房前的记录。
                let sender = sender(for: node)
                for message in commands {
                    sentAnything = true
                    if case .command(let command) = message { node.sent.append(command) }
                    guard let data = frame(message) else { continue }
                    if node.toHost {
                        _ = deliverToHost(data, from: node, sender: sender)
                    } else {
                        framesDropped += 1
                    }
                }
            }
            if outgoing.isEmpty, !sentAnything { return }
        }
        failures.append("the loopback did not settle within 200 rounds")
    }

    /// 释放某成员被扣留的房主帧，按扣留顺序投递，之后的帧恢复正常投递。
    func releaseHeld(_ key: String) {
        guard let node = node(key) else { return }
        node.holdHostFrames = false
        let held = node.held
        node.held = []
        for data in held { deliverToNode(data, node) }
        pump()
    }

    /// 调用成员端之前记下它此刻的身份：离房命令是在客户端放弃身份的同一步里发出的，
    /// 传输层投递这条命令时仍要知道它来自哪个成员。
    private func noteIdentity(_ node: Node) {
        if let id = node.client.memberID { node.lastMemberID = id }
    }

    private func deliverToNode(_ data: Data, _ node: Node, checkAddress: Bool = true) {
        framesDelivered += 1
        guard case .success(let message) = MatchRoomFrame.decode(data) else {
            failures.append("a frame the host emitted failed to decode on \(node.key)")
            return
        }
        if case .event(let event) = message {
            node.received.append(event)
            node.revisions.append(event.header.revision)
            if case .snapshot(_, let value) = event { snapshots.append(value) }
            if checkAddress { checkAddressed(node, event) }
        }
        noteIdentity(node)
        collect(node.client.receive(message, at: clock.time), into: &node.outbox, notices: &node.notices)
    }

    /// 只回给当事人的帧必须真的只发给当事人：收件的成员若已有身份，帧上写的就得是它。
    /// 回给入房 / 重连发送者的帧还没有成员身份可对，由场景用 inject 另行验证（见 LeakedReply 一节）。
    private func checkAddressed(_ node: Node, _ event: MatchRoomEvent) {
        guard event.header.audience == .sender else { return }
        let written: MatchRoomMemberID?
        switch event {
        case .joined(_, let memberID, _, _, _): written = memberID
        case .rejected(_, let memberID, _, _): written = memberID.rawValue == 0 ? nil : memberID
        default:
            failures.append("\(node.key) received a sender-only frame of an unexpected kind: \(event)")
            return
        }
        if let known = node.client.memberID, let written, written != known {
            failures.append("\(node.key) received a reply addressed to \(written)")
        }
    }

    private func deliverToHost(_ data: Data, from node: Node, sender: MatchRoomSender) -> [MatchRoomEvent] {
        framesDelivered += 1
        guard case .success(.command(let command)) = MatchRoomFrame.decode(data) else {
            failures.append("a frame \(node.key) emitted is not a decodable command")
            return []
        }
        var events: [MatchRoomEvent] = []
        // 既记入返回值供断言，也照常进入投递队列——成员必须真的收到房主的回帧。
        // 只回给当事人的帧（audience == .sender）单播给发出这条命令的成员，其余广播。
        var replies: [Outgoing] = []
        let misassociated = sender != self.sender(for: node)
        for output in host.receive(command, from: sender, at: clock.time) {
            switch output {
            case .transmit(.event(let event)):
                events.append(event)
                if event.header.audience == .sender {
                    var reply = Outgoing(message: .event(event), target: node)
                    reply.forgedAssociation = misassociated
                    replies.append(reply)
                } else {
                    replies.append(Outgoing(message: .event(event), target: nil))
                }
            case .transmit: failures.append("the host tried to emit something that is not an event")
            default: hostNoticeBox.append(output)
            }
        }
        hostOutbox += replies
        pump()
        return events
    }
}

// MARK: - 场景夹具

/// 建一间房（Auto 2 / Transition 1 / Teleop 30），并让若干成员入房。
/// Teleop 留得长，是为了让「比赛中途掉线」的场景不会撞上比赛自然结束。
func roomNet(_ keys: [String], timings: MatchRoomTimings = MatchRoomLoopback.timings) -> MatchRoomLoopback {
    let net = MatchRoomLoopback(timings: timings)
    net.createRoom()
    for (phase, seconds) in [(MatchRoomPhase.auto, 2), (.transition, 1), (.teleop, 30)] {
        net.hostCall { host, now in host.setDuration(seconds, for: phase, at: now) }
    }
    for key in keys { net.join(key) }
    net.drainAll()
    return net
}

let roomTestSchedule = MatchRoomSchedule(autoSeconds: 2, transitionSeconds: 1, teleopSeconds: 30)

/// 建房、入房、房主与指定成员 Ready，然后开赛（局次 1）。时钟停在 0，统一开赛时刻在 2 秒后。
func roomNetStarted(ready: [String], waiting: [String] = []) -> MatchRoomLoopback {
    let net = roomNet((ready + waiting).sorted())
    net.hostCall { host, now in host.setReady(true, at: now) }
    for key in ready { net.setReady(key) }
    net.startMatch()
    net.drainAll()
    return net
}

func roomMatch(_ value: UInt32) -> MatchRoomMatchID { MatchRoomMatchID(rawValue: value) }

func roomRejection(_ events: [MatchRoomEvent], requestID: UInt32) -> MatchRoomRejectReason? {
    for event in events {
        if case .rejected(_, _, let id, let reason) = event, id == requestID { return reason }
    }
    return nil
}

func roomEventFrame(_ event: MatchRoomEvent) -> Data {
    (try? MatchRoomFrame.encode(.event(event))) ?? Data()
}
