import Foundation
import DSCore

// ADR-0031 P1 独立测试参考模型：按 docs/protocol/msrm-v2.md 与 ADR-0031 正文独立实现线格式、
// CRC32C、语义校验和心跳新鲜度账本。参考模型不调用 P1 的 encode/decode、isWellFormed、sealed、HeartbeatLedger，
// 只用共享基础类型的公开约束（MatchRoomCode / MatchRoomText / AllianceStation）。

enum P1IndHex {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    private static let nibbleTable: [UInt8] = {
        var t = [UInt8](repeating: 0xFF, count: 256)
        for i in 0..<10 { t[48 + i] = UInt8(i) }
        for i in 0..<6 { t[97 + i] = UInt8(10 + i); t[65 + i] = UInt8(10 + i) }
        return t
    }()

    static func bytes(_ hex: String) -> [UInt8] {
        let utf8 = hex.utf8
        var out: [UInt8] = []
        out.reserveCapacity(utf8.count / 2)
        var it = utf8.makeIterator()
        while let b0 = it.next() {
            let hi = nibbleTable[Int(b0)]
            guard hi != 0xFF else { break }
            guard let b1 = it.next() else {
                out.append(hi)
                break
            }
            let lo = nibbleTable[Int(b1)]
            guard lo != 0xFF else { break }
            out.append((hi << 4) | lo)
        }
        return out
    }

    static func hex(_ bytes: [UInt8]) -> String {
        if bytes.isEmpty { return "" }
        var out = [UInt8](repeating: 0, count: bytes.count &* 2)
        hexDigits.withUnsafeBufferPointer { tbl in
            bytes.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    guard let tp = tbl.baseAddress, let sp = src.baseAddress, let dp = dst.baseAddress else { return }
                    var i = 0
                    let n = src.count
                    while i < n {
                        let b = Int(sp[i])
                        let o = i &* 2
                        dp[o] = tp[b >> 4]
                        dp[o &+ 1] = tp[b & 0x0F]
                        i &+= 1
                    }
                }
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func dataHex(_ data: Data) -> String { hex(Array(data)) }
}

struct P1IndPRNG {
    private(set) var state: UInt64

    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(_ lower: Int, _ upper: Int) -> Int {
        guard upper > lower else { return lower }
        return lower + Int(next() % UInt64(upper - lower))
    }

    mutating func chance(_ numerator: UInt64, _ denominator: UInt64) -> Bool {
        guard denominator > 0 else { return false }
        return next() % denominator < numerator
    }

    mutating func bytes(_ count: Int) -> [UInt8] {
        (0..<count).map { _ in UInt8(truncatingIfNeeded: next() >> 32) }
    }
}

enum P1IndCRC {
    // 独立 256 项反射 CRC32C 查表（多项式 0x82F63B78，初值/终值 0xFFFFFFFF），与生产 DSCore.CRC32C 独立交叉验证。
    private static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? ((c >> 1) ^ 0x82F6_3B78) : (c >> 1)
            }
            t[i] = c
        }
        return t
    }()

    static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        table.withUnsafeBufferPointer { tbl in
            bytes.withUnsafeBufferPointer { src in
                guard let tp = tbl.baseAddress, let sp = src.baseAddress else { return }
                var i = 0
                let n = src.count
                while i < n {
                    crc = (crc >> 8) ^ tp[Int((crc ^ UInt32(sp[i])) & 0xFF)]
                    i &+= 1
                }
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}

enum P1IndSHA {
    static func gitSHA() -> String? {
        liveSHA
    }

    private static let liveIdentity: (sha: String, source: String)? = {
        let env = ProcessInfo.processInfo.environment
        if let forced = env["MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA"] {
            let t = forced.trimmingCharacters(in: .whitespacesAndNewlines)
            if isHex40(t) { return (t.lowercased(), "env-explicit") }
        }
        if let gh = env["GITHUB_SHA"] {
            let t = gh.trimmingCharacters(in: .whitespacesAndNewlines)
            if isHex40(t) { return (t.lowercased(), "github-actions-env") }
        }
        // 复用 IndRunIdentity 同进程只扫一次的源码树身份（同属 Tests/DSCoreTests），避免重复全仓库 SHA-1。
        let tree = IndRunIdentity.cachedSourceTreeGitSHA()
        if tree.source == "git-source-tree", isHex40(tree.sha) {
            return (tree.sha.lowercased(), tree.source)
        }
        return nil
    }()

    private static let liveSHA: String? = liveIdentity?.sha

    private static func isHex40(_ s: String) -> Bool {
        s.count == 40 && s.allSatisfy { $0.isHexDigit } && s != String(repeating: "0", count: 40)
    }

    /// #585：与 IndRunIdentity 完全同源——显式环境变量优先，其次源码树（#filePath 上溯，含构建后 HEAD/dirty 门禁），绝不回退 cwd。
    /// P1/P2 证据只收 40 位非全零十六进制提交号；源码身份不可信或不可用返回 nil，由 evidenceSHA() 走显式夹具并如实标注 originLabel。
    static func gitSHA(sourceFilePath: String, cwd: String, env: [String: String],
                       executablePath: String? = nil) -> String? {
        resolveIdentity(sourceFilePath: sourceFilePath, cwd: cwd, env: env, executablePath: executablePath)?.sha
    }

    private static func resolveIdentity(sourceFilePath: String, cwd: String, env: [String: String],
                                        executablePath: String? = nil) -> (sha: String, source: String)? {
        if let forced = env["MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA"] {
            let t = forced.trimmingCharacters(in: .whitespacesAndNewlines)
            if isHex40(t) { return (t.lowercased(), "env-explicit") }
        }
        if let gh = env["GITHUB_SHA"] {
            let t = gh.trimmingCharacters(in: .whitespacesAndNewlines)
            if isHex40(t) { return (t.lowercased(), "github-actions-env") }
        }
        let tree = IndRunIdentity.resolveSourceTreeGitSHA(sourceFilePath: sourceFilePath, executablePath: executablePath)
        if tree.source == "git-source-tree", isHex40(tree.sha) {
            return (tree.sha.lowercased(), tree.source)
        }
        return nil
    }

    // git archive 无 .git 时的显式测试夹具 SHA：仅用于在 Linux 无 .git 树测试 allowsClaiming 门禁逻辑，
    // manifest 的 runSHAOrigin 会明确标为 explicit-test-fixture-for-git-archive，绝不冒充真实提交。
    static let archiveFixtureSHA = "0123456789abcdef0123456789abcdef01234567"

    static func evidenceSHA() -> String {
        if let real = gitSHA() { return real }
        return archiveFixtureSHA
    }

    static func originLabel(for sha: String) -> String {
        originLabel(for: sha, identity: liveIdentity)
    }

    /// originLabel 与 IndRunIdentity.source 口径一致：只有确实命中当前可信身份才标 git-source-tree / env-explicit / github-actions-env，
    /// 否则对调用方传入值标 caller-or-env-supplied-sha，对无 git 夹具标 explicit-test-fixture-for-git-archive，绝不伪造来源。
    static func originLabel(for sha: String, sourceFilePath: String, cwd: String, env: [String: String],
                            executablePath: String? = nil) -> String {
        originLabel(for: sha, identity: resolveIdentity(sourceFilePath: sourceFilePath, cwd: cwd, env: env, executablePath: executablePath))
    }

    private static func originLabel(for sha: String, identity: (sha: String, source: String)?) -> String {
        let normalized = sha.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let identity, identity.sha == normalized {
            return identity.source
        }
        return normalized == archiveFixtureSHA ? "explicit-test-fixture-for-git-archive" : "caller-or-env-supplied-sha"
    }
}

private struct P1ByteWriter {
    var data: [UInt8] = []
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { data.append(UInt8(v >> 8)); data.append(UInt8(v & 0xFF)) }
    mutating func u32(_ v: UInt32) {
        data.append(UInt8((v >> 24) & 0xFF)); data.append(UInt8((v >> 16) & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF)); data.append(UInt8(v & 0xFF))
    }
    mutating func u64(_ v: UInt64) {
        u32(UInt32((v >> 32) & 0xFFFF_FFFF)); u32(UInt32(v & 0xFFFF_FFFF))
    }
    mutating func raw(_ bytes: [UInt8]) { data.append(contentsOf: bytes) }
}

private struct P1ByteReader {
    let bytes: [UInt8]
    var offset: Int = 0
    var remaining: Int { bytes.count - offset }

    mutating func take(_ n: Int) -> [UInt8]? {
        guard n >= 0, offset + n <= bytes.count else { return nil }
        defer { offset += n }
        return Array(bytes[offset..<offset + n])
    }
    mutating func u8() -> UInt8? { take(1)?.first }
    mutating func u16() -> UInt16? {
        guard let b = take(2) else { return nil }
        return UInt16(b[0]) << 8 | UInt16(b[1])
    }
    mutating func u32() -> UInt32? {
        guard let b = take(4) else { return nil }
        return UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
    }
    mutating func u64() -> UInt64? {
        guard let hi = u32(), let lo = u32() else { return nil }
        return UInt64(hi) << 32 | UInt64(lo)
    }
}

// MARK: - 独立值模型

struct P1RStation: Hashable {
    var member: UInt32
    var station: UInt8?
}

struct P1RState: Hashable {
    var revision: UInt64
    var fingerprint: UInt32
    var matchID: UInt32?
    var assignments: [P1RStation]
    var ready: [UInt32]
    var participants: [UInt32]
    var phaseRaw: UInt8?

    var contentBytes: [UInt8]? {
        guard assignments.count <= 6, ready.count <= 6, participants.count <= 6 else { return nil }
        var w = P1ByteWriter()
        w.u32(matchID ?? 0)
        w.u8(UInt8(assignments.count))
        for a in assignments {
            w.u32(a.member)
            w.u8(a.station ?? 0xFF)
        }
        w.u8(UInt8(ready.count))
        for m in ready { w.u32(m) }
        w.u8(UInt8(participants.count))
        for m in participants { w.u32(m) }
        w.u8(phaseRaw ?? 0xFF)
        return w.data
    }

    var calculatedFingerprint: UInt32? {
        contentBytes.map { P1IndCRC.checksum($0) }
    }

    var hasValidStructure: Bool {
        guard assignments.count >= 1, assignments.count <= 6, assignments.first?.member == 1 else { return false }
        let memberIDs = assignments.map(\.member)
        guard zip(memberIDs, memberIDs.dropFirst()).allSatisfy({ $0 < $1 }) else { return false }
        for a in assignments {
            if let st = a.station, st > 5 { return false }
        }
        let stations = assignments.compactMap(\.station)
        guard Set(stations).count == stations.count else { return false }
        guard zip(ready, ready.dropFirst()).allSatisfy({ $0 < $1 }),
              zip(participants, participants.dropFirst()).allSatisfy({ $0 < $1 }) else { return false }
        let assigned = Set(assignments.filter { $0.station != nil }.map(\.member))
        guard ready.allSatisfy({ assigned.contains($0) }), participants.allSatisfy({ assigned.contains($0) }) else { return false }
        guard ready.isEmpty || phaseRaw == nil else { return false }
        if let p = phaseRaw, p > 4 { return false }
        switch (matchID, phaseRaw) {
        case (nil, nil):
            return participants.isEmpty
        case (let id?, _?):
            return id != 0 && participants.contains(1)
        default:
            return false
        }
    }

    var isValid: Bool {
        hasValidStructure && calculatedFingerprint == fingerprint
    }

    func sealed() -> P1RState? {
        guard let fp = calculatedFingerprint else { return nil }
        var c = self
        c.fingerprint = fp
        return c
    }

    func assigning(_ member: UInt32, to station: UInt8?) -> P1RState? {
        guard phaseRaw == nil, matchID == nil, participants.isEmpty, revision < UInt64.max,
              let idx = assignments.firstIndex(where: { $0.member == member }) else { return nil }
        if let st = station {
            guard st <= 5, !assignments.contains(where: { $0.member != member && $0.station == st }) else { return nil }
        }
        if assignments[idx].station == station { return self }
        var copy = self
        copy.assignments[idx].station = station
        copy.ready.removeAll { $0 == member }
        copy.revision += 1
        return copy.sealed()
    }

    func settingReady(_ want: Bool, for member: UInt32) -> P1RState? {
        guard phaseRaw == nil, matchID == nil, revision < UInt64.max,
              let a = assignments.first(where: { $0.member == member }) else { return nil }
        if want && a.station == nil { return nil }
        var copy = self
        if want {
            if copy.ready.contains(member) { return self }
            copy.ready.append(member)
            copy.ready.sort()
        } else {
            guard copy.ready.contains(member) else { return self }
            copy.ready.removeAll { $0 == member }
        }
        copy.revision += 1
        return copy.sealed()
    }

    static func initial(memberIDs: [UInt32]) -> P1RState? {
        let sorted = memberIDs.sorted()
        guard (1...6).contains(sorted.count), sorted.first == 1, Set(sorted).count == sorted.count else { return nil }
        return P1RState(revision: 0, fingerprint: 0, matchID: nil,
                        assignments: sorted.map { P1RStation(member: $0, station: nil) },
                        ready: [], participants: [], phaseRaw: nil).sealed()
    }
}

struct P1RHeartbeat: Hashable {
    var attachment: UInt64
    var sequence: UInt64
    var echoAttachment: UInt64?
    var echoSequence: UInt64?
    var revision: UInt64
    var fingerprint: UInt32

    var isWellFormed: Bool {
        guard attachment != 0, sequence != 0 else { return false }
        switch (echoAttachment, echoSequence) {
        case (nil, nil): return true
        case (let a?, let s?): return a != 0 && s != 0
        default: return false
        }
    }
}

struct P1RJoin: Hashable {
    var code: String
    var name: String
    var capabilities: UInt8
    var membership: [UInt8]
    var attachment: UInt64

    var isWellFormed: Bool {
        MatchRoomCode.isValid(code) && MatchRoomText.isValidName(name)
            && capabilities == 0x07 && P1RValidate.membershipOK(membership) && attachment != 0
    }
}

struct P1RJoinAccept: Hashable {
    var memberID: UInt32
    var membership: [UInt8]
    var attachment: UInt64
    var capabilities: UInt8
    var state: P1RState

    var isWellFormed: Bool {
        memberID > 1 && attachment != 0 && capabilities == 0x07 && P1RValidate.membershipOK(membership)
            && state.isValid && state.assignments.contains(where: { $0.member == memberID })
            && !state.ready.contains(memberID) && !state.participants.contains(memberID)
    }
}

struct P1RRejection: Hashable {
    var targetMember: UInt32
    var targetMembership: [UInt8]
    var targetAttachment: UInt64
    var requestMessageID: UInt64
    var requestKindRaw: UInt8
    var reasonRaw: UInt8

    var isWellFormed: Bool {
        P1RValidate.membershipOK(targetMembership)
            && targetAttachment != 0 && requestMessageID != 0
            && (1...15).contains(Int(requestKindRaw)) && reasonRaw <= 9
            && (requestKindRaw == 1 || targetMember != 0)
    }
}

struct P1RSafetyReport: Hashable {
    var conn: UInt8
    var link: UInt8
    var estop: UInt8
}

enum P1RBody: Hashable {
    case join(P1RJoin)
    case joinAccept(P1RJoinAccept)
    case rejection(P1RRejection)
    case heartbeat(P1RHeartbeat)
    case state(P1RState)
    case ready(Bool)
    case safety(P1RSafetyReport)
    case data([UInt8])
}

struct P1RMessage: Hashable {
    var dirRaw: UInt8
    var room: UInt64
    var sender: UInt32
    var membership: [UInt8]
    var attachment: UInt64
    var messageID: UInt64
    var kindRaw: UInt8
    var revision: UInt64
    var fingerprint: UInt32
    var body: P1RBody

    private func stateMatchesEnvelope(_ s: P1RState) -> Bool {
        s.isValid && s.revision == revision && s.fingerprint == fingerprint
    }

    private var isHostEvent: Bool {
        dirRaw == 1 && sender == 1 && room != 0
    }

    var isWellFormed: Bool {
        guard attachment != 0, messageID != 0, P1RValidate.membershipOK(membership),
              dirRaw == 0 || dirRaw == 1, (1...15).contains(Int(kindRaw)) else { return false }
        if dirRaw == 1 && sender != 1 { return false }
        if kindRaw != 1 && dirRaw == 0 && sender <= 1 { return false }
        switch kindRaw {
        case 1:
            guard dirRaw == 0, sender == 0, revision == 0, fingerprint == 0, case .join(let j) = body else { return false }
            return j.isWellFormed && j.membership == membership && j.attachment == attachment
        case 2:
            guard dirRaw == 0, room != 0, sender > 1, revision == 0, fingerprint == 0, case .join(let j) = body else { return false }
            return j.isWellFormed && j.membership == membership && j.attachment == attachment
        case 3:
            guard isHostEvent, case .joinAccept(let a) = body else { return false }
            return a.isWellFormed && stateMatchesEnvelope(a.state)
        case 4:
            guard dirRaw == 1, sender == 1, case .rejection(let r) = body, r.isWellFormed else { return false }
            return room != 0 || (r.reasonRaw == 2 && r.requestKindRaw == 1)
        case 5:
            guard room != 0, sender != 0, case .heartbeat(let h) = body else { return false }
            return h.isWellFormed && h.attachment == attachment && h.revision == revision && h.fingerprint == fingerprint
        case 6:
            if dirRaw == 0 {
                guard room != 0, sender != 0, case .safety(let r) = body else { return false }
                return r.conn <= 2 && r.link <= 2 && r.estop <= 2
            }
            guard isHostEvent, case .state(let s) = body else { return false }
            return stateMatchesEnvelope(s)
        case 7:
            guard isHostEvent, case .state(let s) = body, s.phaseRaw == nil else { return false }
            return stateMatchesEnvelope(s)
        case 8:
            if dirRaw == 0 {
                guard room != 0, sender != 0, case .ready = body else { return false }
                return true
            }
            guard isHostEvent, case .state(let s) = body, s.phaseRaw == nil else { return false }
            return stateMatchesEnvelope(s)
        case 9:
            guard isHostEvent, case .state(let s) = body, s.phaseRaw == 0 else { return false }
            return stateMatchesEnvelope(s)
        case 10:
            guard isHostEvent, case .state(let s) = body, s.phaseRaw == 1 else { return false }
            return stateMatchesEnvelope(s)
        case 11:
            guard isHostEvent, case .state(let s) = body, let p = s.phaseRaw, (1...3).contains(p) else { return false }
            return stateMatchesEnvelope(s)
        case 12:
            guard isHostEvent, case .state(let s) = body, s.phaseRaw == 4 else { return false }
            return stateMatchesEnvelope(s)
        case 13:
            guard isHostEvent, case .state(let s) = body else { return false }
            return stateMatchesEnvelope(s)
        case 14, 15:
            guard room != 0, sender != 0, case .data = body else { return false }
            return true
        default:
            return false
        }
    }
}

struct P1RIncident: Hashable {
    var room: UInt64
    var originMember: UInt32
    var originMembership: [UInt8]
    var sequence: UInt64

    var isWellFormed: Bool {
        room != 0 && originMember != 0 && sequence != 0 && P1RValidate.membershipOK(originMembership)
    }
}

enum P1RFrame: Hashable {
    case ordinary(P1RMessage)
    case emergency(P1RIncident)

    static func fromProd(_ frame: MatchRoomMultilinkProtocol.Frame) -> P1RFrame? {
        switch frame {
        case .ordinary(let m):
            guard let body = p1RBodyFromProd(m.body) else { return nil }
            return .ordinary(P1RMessage(dirRaw: m.direction.rawValue, room: m.key.roomID.rawValue, sender: m.key.senderID.rawValue,
                                        membership: m.key.membershipID.bytes, attachment: m.key.attachmentID,
                                        messageID: m.key.messageID, kindRaw: m.kind.rawValue,
                                        revision: m.revision, fingerprint: m.stateFingerprint, body: body))
        case .emergency(let inc):
            return .emergency(P1RIncident(room: inc.roomID.rawValue, originMember: inc.originMemberID.rawValue,
                                          originMembership: inc.originMembershipID.bytes, sequence: inc.incidentSequence))
        }
    }

    func toProd() -> MatchRoomMultilinkProtocol.Frame? {
        switch self {
        case .emergency(let inc):
            guard let mem = MatchRoomMultilinkProtocol.MembershipID(bytes: inc.originMembership) else { return nil }
            return .emergency(MatchRoomMultilinkProtocol.Incident(
                roomID: MatchRoomID(rawValue: inc.room), originMemberID: MatchRoomMemberID(rawValue: inc.originMember),
                originMembershipID: mem, incidentSequence: inc.sequence))
        case .ordinary(let m):
            guard let dir = MatchRoomMultilinkProtocol.Direction(rawValue: m.dirRaw),
                  let kind = MatchRoomMultilinkProtocol.MessageKind(rawValue: m.kindRaw),
                  let mem = MatchRoomMultilinkProtocol.MembershipID(bytes: m.membership),
                  let body = m.body.toProd() else { return nil }
            let key = MatchRoomMultilinkProtocol.MessageKey(roomID: MatchRoomID(rawValue: m.room),
                                                            senderID: MatchRoomMemberID(rawValue: m.sender),
                                                            membershipID: mem, attachmentID: m.attachment,
                                                            messageID: m.messageID)
            return .ordinary(MatchRoomMultilinkProtocol.Message(direction: dir, key: key, kind: kind,
                                                               revision: m.revision, stateFingerprint: m.fingerprint, body: body))
        }
    }
}

private func p1RStationFromProd(_ s: MatchRoomMultilinkProtocol.StationAssignment) -> P1RStation {
    P1RStation(member: s.memberID.rawValue, station: s.station?.rawValue)
}

func p1RStateFromProd(_ s: MatchRoomMultilinkProtocol.State) -> P1RState {
    P1RState(revision: s.revision, fingerprint: s.fingerprint, matchID: s.matchID?.rawValue,
             assignments: s.assignments.map(p1RStationFromProd),
             ready: s.readyMembers.map(\.rawValue), participants: s.participants.map(\.rawValue),
             phaseRaw: s.phase?.rawValue)
}

func p1RStateToProd(_ s: P1RState) -> MatchRoomMultilinkProtocol.State? {
    var assignments: [MatchRoomMultilinkProtocol.StationAssignment] = []
    for a in s.assignments {
        var station: AllianceStation?
        if let raw = a.station { guard let st = AllianceStation(rawValue: raw) else { return nil }; station = st }
        assignments.append(MatchRoomMultilinkProtocol.StationAssignment(memberID: MatchRoomMemberID(rawValue: a.member), station: station))
    }
    var phase: MatchRoomMultilinkProtocol.Phase?
    if let p = s.phaseRaw { guard let ph = MatchRoomMultilinkProtocol.Phase(rawValue: p) else { return nil }; phase = ph }
    return MatchRoomMultilinkProtocol.State(revision: s.revision, fingerprint: s.fingerprint,
                                            matchID: s.matchID.map { MatchRoomMatchID(rawValue: $0) },
                                            assignments: assignments, readyMembers: s.ready.map { MatchRoomMemberID(rawValue: $0) },
                                            participants: s.participants.map { MatchRoomMemberID(rawValue: $0) }, phase: phase)
}

private func p1RBodyFromProd(_ body: MatchRoomMultilinkProtocol.Body) -> P1RBody? {
    switch body {
    case .join(let j):
        return .join(P1RJoin(code: j.roomCode.rawValue, name: j.displayName, capabilities: j.capabilities.rawValue,
                             membership: j.membershipID.bytes, attachment: j.attachmentID))
    case .joinAccept(let a):
        return .joinAccept(P1RJoinAccept(memberID: a.memberID.rawValue, membership: a.membershipID.bytes,
                                         attachment: a.attachmentID, capabilities: a.capabilities.rawValue,
                                         state: p1RStateFromProd(a.state)))
    case .rejection(let r):
        return .rejection(P1RRejection(targetMember: r.targetMemberID.rawValue, targetMembership: r.targetMembershipID.bytes,
                                       targetAttachment: r.targetAttachmentID, requestMessageID: r.requestMessageID,
                                       requestKindRaw: r.requestKind.rawValue, reasonRaw: r.reason.rawValue))
    case .heartbeat(let h):
        return .heartbeat(P1RHeartbeat(attachment: h.attachmentID, sequence: h.sequence,
                                       echoAttachment: h.echoAttachmentID, echoSequence: h.echoSequence,
                                       revision: h.revision, fingerprint: h.stateFingerprint))
    case .state(let s):
        return .state(p1RStateFromProd(s))
    case .readyRequest(let r):
        return .ready(r)
    case .safetyReport(let r):
        return .safety(P1RSafetyReport(conn: r.robotConnection.rawValue, link: r.robotLinkKind.rawValue, estop: r.emergency.rawValue))
    case .data(let d):
        return .data(Array(d))
    }
}

private extension P1RBody {
    func toProd() -> MatchRoomMultilinkProtocol.Body? {
        switch self {
        case .join(let j):
            guard let code = MatchRoomCode(j.code), let mem = MatchRoomMultilinkProtocol.MembershipID(bytes: j.membership) else { return nil }
            return .join(MatchRoomMultilinkProtocol.Join(roomCode: code, displayName: j.name,
                                                         capabilities: MatchRoomMultilinkProtocol.Capabilities(rawValue: j.capabilities),
                                                         membershipID: mem, attachmentID: j.attachment))
        case .joinAccept(let a):
            guard let mem = MatchRoomMultilinkProtocol.MembershipID(bytes: a.membership), let st = p1RStateToProd(a.state) else { return nil }
            return .joinAccept(MatchRoomMultilinkProtocol.JoinAccept(memberID: MatchRoomMemberID(rawValue: a.memberID),
                                                                     membershipID: mem, attachmentID: a.attachment,
                                                                     capabilities: MatchRoomMultilinkProtocol.Capabilities(rawValue: a.capabilities),
                                                                     state: st))
        case .rejection(let r):
            guard let mem = MatchRoomMultilinkProtocol.MembershipID(bytes: r.targetMembership),
                  let rk = MatchRoomMultilinkProtocol.MessageKind(rawValue: r.requestKindRaw),
                  let reason = MatchRoomMultilinkProtocol.RejectReason(rawValue: r.reasonRaw) else { return nil }
            return .rejection(MatchRoomMultilinkProtocol.Rejection(targetMemberID: MatchRoomMemberID(rawValue: r.targetMember),
                                                                   targetMembershipID: mem, targetAttachmentID: r.targetAttachment,
                                                                   requestMessageID: r.requestMessageID, requestKind: rk, reason: reason))
        case .heartbeat(let h):
            return .heartbeat(MatchRoomMultilinkProtocol.Heartbeat(attachmentID: h.attachment, sequence: h.sequence,
                                                                   echoAttachmentID: h.echoAttachment, echoSequence: h.echoSequence,
                                                                   revision: h.revision, stateFingerprint: h.fingerprint))
        case .state(let s):
            return p1RStateToProd(s).map { .state($0) }
        case .ready(let b):
            return .readyRequest(b)
        case .safety(let r):
            guard let c = MatchRoomMultilinkProtocol.RobotConnection(rawValue: r.conn),
                  let l = MatchRoomMultilinkProtocol.RobotLinkKind(rawValue: r.link),
                  let e = MatchRoomMultilinkProtocol.EmergencyState(rawValue: r.estop) else { return nil }
            return .safetyReport(MatchRoomMultilinkProtocol.SafetyReport(robotConnection: c, robotLinkKind: l, emergency: e))
        case .data(let d):
            return .data(Data(d))
        }
    }
}

enum P1RValidate {
    static func membershipOK(_ bytes: [UInt8]) -> Bool {
        bytes.count == 16 && bytes.contains(where: { $0 != 0 })
    }

    static func strictUTF8Name(_ raw: [UInt8]) -> String? {
        let text = String(decoding: raw, as: UTF8.self)
        guard Array(text.utf8) == raw, MatchRoomText.isValidName(text) else { return nil }
        return text
    }
}

// MARK: - 独立 MSRM v2 线格式编解码

enum P1RWire {
    private static let maxPayload = 1010
    private static let maxFrame = 1024

    static func encode(_ frame: P1RFrame) -> [UInt8]? {
        var w = P1ByteWriter()
        w.raw([0x4D, 0x53, 0x52, 0x4D])
        w.u8(2)
        let payload: [UInt8]
        switch frame {
        case .ordinary(let m):
            guard m.membership.count == 16, let body = bodyBytes(m.body) else { return nil }
            var pw = P1ByteWriter()
            pw.u64(m.room)
            pw.u32(m.sender)
            pw.raw(m.membership)
            pw.u64(m.attachment)
            pw.u64(m.messageID)
            pw.u64(m.revision)
            pw.u32(m.fingerprint)
            pw.raw(body)
            payload = pw.data
            w.u8(m.dirRaw)
            w.u8(m.kindRaw)
        case .emergency(let inc):
            guard inc.originMembership.count == 16 else { return nil }
            var pw = P1ByteWriter()
            pw.u64(inc.room)
            pw.u32(inc.originMember)
            pw.raw(inc.originMembership)
            pw.u64(inc.sequence)
            payload = pw.data
            w.u8(2)
            w.u8(1)
        }
        guard payload.count <= maxPayload else { return nil }
        w.u8(0)
        w.u16(UInt16(payload.count))
        w.raw(payload)
        w.u32(P1IndCRC.checksum(w.data))
        return w.data
    }

    static func decode(_ bytes: [UInt8]) -> P1RFrame? {
        guard bytes.count >= 14, bytes.count <= maxFrame else { return nil }
        guard Array(bytes[0..<4]) == [0x4D, 0x53, 0x52, 0x4D] else { return nil }
        guard bytes[4] == 2 else { return nil }
        let declared = Int(bytes[8]) << 8 | Int(bytes[9])
        guard declared <= maxPayload else { return nil }
        let bodyEnd = 10 + declared
        let total = bodyEnd + 4
        guard bytes.count == total else { return nil }
        var cw = P1ByteWriter()
        cw.u32(P1IndCRC.checksum(Array(bytes[0..<bodyEnd])))
        guard Array(bytes[bodyEnd..<total]) == cw.data else { return nil }
        guard bytes[7] == 0 else { return nil }

        var r = P1ByteReader(bytes: Array(bytes[10..<bodyEnd]))
        let channel = bytes[5]
        if channel == 0 || channel == 1 {
            guard let kind = (1...15).contains(Int(bytes[6])) ? bytes[6] : nil else { return nil }
            guard let room = r.u64(), let sender = r.u32(), let memBytes = r.take(16),
                  P1RValidate.membershipOK(memBytes),
                  let att = r.u64(), let mid = r.u64(), let rev = r.u64(), let fp = r.u32(),
                  let body = readBody(&r, kind: kind, dirRaw: channel) else { return nil }
            guard r.remaining == 0 else { return nil }
            let msg = P1RMessage(dirRaw: channel, room: room, sender: sender, membership: memBytes,
                                 attachment: att, messageID: mid, kindRaw: kind,
                                 revision: rev, fingerprint: fp, body: body)
            guard msg.isWellFormed else { return nil }
            return .ordinary(msg)
        } else if channel == 2 {
            guard bytes[6] == 1 else { return nil }
            guard let room = r.u64(), let origin = r.u32(), let memBytes = r.take(16), let seq = r.u64(), r.remaining == 0 else { return nil }
            let inc = P1RIncident(room: room, originMember: origin, originMembership: memBytes, sequence: seq)
            guard inc.isWellFormed else { return nil }
            return .emergency(inc)
        }
        return nil
    }

    private static func bodyBytes(_ body: P1RBody) -> [UInt8]? {
        var w = P1ByteWriter()
        switch body {
        case .join(let j):
            let codeBytes = Array(j.code.utf8), nameBytes = Array(j.name.utf8)
            guard codeBytes.count == 6, nameBytes.count <= 255, j.membership.count == 16 else { return nil }
            w.raw(codeBytes)
            w.u8(UInt8(nameBytes.count))
            w.raw(nameBytes)
            w.u8(j.capabilities)
            w.raw(j.membership)
            w.u64(j.attachment)
        case .joinAccept(let a):
            guard a.membership.count == 16 else { return nil }
            w.u32(a.memberID)
            w.raw(a.membership)
            w.u64(a.attachment)
            w.u8(a.capabilities)
            guard let sb = stateBytes(a.state) else { return nil }
            w.raw(sb)
        case .rejection(let r):
            guard r.targetMembership.count == 16 else { return nil }
            w.u32(r.targetMember)
            w.raw(r.targetMembership)
            w.u64(r.targetAttachment)
            w.u64(r.requestMessageID)
            w.u8(r.requestKindRaw)
            w.u8(r.reasonRaw)
        case .heartbeat(let h):
            w.u64(h.attachment)
            w.u64(h.sequence)
            w.u64(h.echoAttachment ?? 0)
            w.u64(h.echoSequence ?? 0)
            w.u64(h.revision)
            w.u32(h.fingerprint)
        case .state(let s):
            return stateBytes(s)
        case .ready(let b):
            w.u8(b ? 1 : 0)
        case .safety(let r):
            w.u8(r.conn)
            w.u8(r.link)
            w.u8(r.estop)
        case .data(let d):
            w.raw(d)
        }
        return w.data
    }

    private static func stateBytes(_ s: P1RState) -> [UInt8]? {
        guard let content = s.contentBytes else { return nil }
        var w = P1ByteWriter()
        w.u64(s.revision)
        w.u32(s.fingerprint)
        w.raw(content)
        return w.data
    }

    private static func readBody(_ r: inout P1ByteReader, kind: UInt8, dirRaw: UInt8) -> P1RBody? {
        switch kind {
        case 1, 2:
            guard let codeB = r.take(6) else { return nil }
            let codeStr = String(decoding: codeB, as: UTF8.self)
            guard Array(codeStr.utf8) == codeB, MatchRoomCode.isValid(codeStr) else { return nil }
            guard let nLen = r.u8(), let nameB = r.take(Int(nLen)), let name = P1RValidate.strictUTF8Name(nameB),
                  let caps = r.u8(), caps & ~UInt8(0x07) == 0,
                  let mem = r.take(16), P1RValidate.membershipOK(mem),
                  let att = r.u64() else { return nil }
            return .join(P1RJoin(code: codeStr, name: name, capabilities: caps, membership: mem, attachment: att))
        case 3:
            guard let member = r.u32(), let mem = r.take(16), P1RValidate.membershipOK(mem),
                  let att = r.u64(), let caps = r.u8(), caps & ~UInt8(0x07) == 0,
                  let st = readState(&r) else { return nil }
            return .joinAccept(P1RJoinAccept(memberID: member, membership: mem, attachment: att, capabilities: caps, state: st))
        case 4:
            guard let target = r.u32(), let mem = r.take(16), P1RValidate.membershipOK(mem),
                  let tAtt = r.u64(), let reqID = r.u64(), let rk = r.u8(), (1...15).contains(Int(rk)),
                  let reason = r.u8(), reason <= 9 else { return nil }
            return .rejection(P1RRejection(targetMember: target, targetMembership: mem, targetAttachment: tAtt,
                                           requestMessageID: reqID, requestKindRaw: rk, reasonRaw: reason))
        case 5:
            guard let att = r.u64(), let seq = r.u64(), let ea = r.u64(), let es = r.u64(),
                  let rev = r.u64(), let fp = r.u32() else { return nil }
            return .heartbeat(P1RHeartbeat(attachment: att, sequence: seq,
                                           echoAttachment: ea == 0 ? nil : ea, echoSequence: es == 0 ? nil : es,
                                           revision: rev, fingerprint: fp))
        case 6:
            if dirRaw == 0 {
                guard r.remaining == 3, let c = r.u8(), c <= 2, let l = r.u8(), l <= 2, let e = r.u8(), e <= 2 else { return nil }
                return .safety(P1RSafetyReport(conn: c, link: l, estop: e))
            }
            return readState(&r).map { P1RBody.state($0) }
        case 7, 9, 10, 11, 12, 13:
            return readState(&r).map { P1RBody.state($0) }
        case 8:
            if dirRaw == 0 {
                guard r.remaining == 1, let raw = r.u8(), raw <= 1 else { return nil }
                return .ready(raw == 1)
            }
            return readState(&r).map { P1RBody.state($0) }
        case 14, 15:
            guard let d = r.take(r.remaining) else { return nil }
            return .data(d)
        default:
            return nil
        }
    }

    private static func readState(_ r: inout P1ByteReader) -> P1RState? {
        guard let rev = r.u64(), let fp = r.u32(), let matchRaw = r.u32(),
              let acRaw = r.u8(), acRaw <= 6 else { return nil }
        var assignments: [P1RStation] = []
        for _ in 0..<Int(acRaw) {
            guard let member = r.u32(), let stRaw = r.u8() else { return nil }
            let st: UInt8?
            if stRaw == 0xFF { st = nil } else if stRaw <= 5 { st = stRaw } else { return nil }
            assignments.append(P1RStation(member: member, station: st))
        }
        guard let rcRaw = r.u8(), rcRaw <= 6 else { return nil }
        var ready: [UInt32] = []
        for _ in 0..<Int(rcRaw) { guard let v = r.u32() else { return nil }; ready.append(v) }
        guard let pcRaw = r.u8(), pcRaw <= 6 else { return nil }
        var parts: [UInt32] = []
        for _ in 0..<Int(pcRaw) { guard let v = r.u32() else { return nil }; parts.append(v) }
        guard let pRaw = r.u8() else { return nil }
        let phase: UInt8?
        if pRaw == 0xFF { phase = nil } else if pRaw <= 4 { phase = pRaw } else { return nil }
        return P1RState(revision: rev, fingerprint: fp, matchID: matchRaw == 0 ? nil : matchRaw,
                        assignments: assignments, ready: ready, participants: parts, phaseRaw: phase)
    }
}

// MARK: - 独立发现 v2 与 BLE RoomMeta v2 模型

enum P1RDiscovery: Hashable {
    case query(nonce: UInt64, code: String, caps: UInt8)
    case response(nonce: UInt64, code: String, port: UInt16, name: String, caps: UInt8)

    static func fromProd(_ p: MatchRoomMultilinkDiscoveryPacket) -> P1RDiscovery {
        switch p {
        case .query(let nonce, let code, let caps):
            return .query(nonce: nonce, code: code.rawValue, caps: caps.rawValue)
        case .response(let nonce, let code, let port, let name, let caps):
            return .response(nonce: nonce, code: code.rawValue, port: port, name: name, caps: caps.rawValue)
        }
    }

    func toProd() -> MatchRoomMultilinkDiscoveryPacket? {
        switch self {
        case .query(let nonce, let code, let caps):
            guard let c = MatchRoomCode(code), (caps & ~0x07) == 0 else { return nil }
            return .query(nonce: nonce, roomCode: c, capabilities: MatchRoomMultilinkProtocol.Capabilities(rawValue: caps))
        case .response(let nonce, let code, let port, let name, let caps):
            guard let c = MatchRoomCode(code), port != 0, MatchRoomText.isValidName(name), (caps & ~0x07) == 0 else { return nil }
            return .response(nonce: nonce, roomCode: c, port: port, hostName: name,
                             capabilities: MatchRoomMultilinkProtocol.Capabilities(rawValue: caps))
        }
    }

    func encode() -> [UInt8]? {
        guard let prod = toProd() else { return nil }
        // 参考实现独立拼字节，不调用 prod.encode()
        _ = prod
        var body = P1ByteWriter()
        var w = P1ByteWriter()
        w.raw(Array("MSRD".utf8))
        w.u8(2)
        switch self {
        case .query(let nonce, let code, let caps):
            w.u8(1)
            body.u64(nonce)
            body.raw(Array(code.utf8))
            body.u8(caps)
        case .response(let nonce, let code, let port, let name, let caps):
            let nameB = Array(name.utf8)
            w.u8(2)
            body.u64(nonce)
            body.raw(Array(code.utf8))
            body.u16(port)
            body.u8(caps)
            body.u8(UInt8(nameB.count))
            body.raw(nameB)
        }
        w.u16(UInt16(body.data.count))
        w.raw(body.data)
        w.u32(P1IndCRC.checksum(w.data))
        return w.data
    }

    static func decode(_ bytes: [UInt8]) -> P1RDiscovery? {
        guard bytes.count <= 62, bytes.count >= 12 else { return nil }
        guard Array(bytes[0..<4]) == Array("MSRD".utf8), bytes[4] == 2 else { return nil }
        let declared = Int(bytes[6]) << 8 | Int(bytes[7])
        guard declared <= 50 else { return nil }
        let total = 8 + declared + 4
        guard bytes.count == total else { return nil }
        var crcW = P1ByteWriter()
        crcW.u32(P1IndCRC.checksum(Array(bytes[0..<(total - 4)])))
        guard Array(bytes[(total - 4)..<total]) == crcW.data else { return nil }
        let payload = Array(bytes[8..<(8 + declared)])
        var r = P1ByteReader(bytes: payload)
        guard let nonce = r.u64(), let codeB = r.take(6) else { return nil }
        let codeStr = String(decoding: codeB, as: UTF8.self)
        guard Array(codeStr.utf8) == codeB, MatchRoomCode.isValid(codeStr) else { return nil }
        switch bytes[5] {
        case 1:
            guard payload.count == 15, let caps = r.u8(), (caps & ~0x07) == 0, r.remaining == 0 else { return nil }
            return .query(nonce: nonce, code: codeStr, caps: caps)
        case 2:
            guard let port = r.u16(), port != 0, let caps = r.u8(), (caps & ~0x07) == 0,
                  let nLen = r.u8(), (1...32).contains(Int(nLen)), let nameB = r.take(Int(nLen)), r.remaining == 0,
                  let name = P1RValidate.strictUTF8Name(nameB) else { return nil }
            return .response(nonce: nonce, code: codeStr, port: port, name: name, caps: caps)
        default:
            return nil
        }
    }
}

struct P1RBLEMeta: Hashable {
    var version: UInt8
    var topologyRaw: UInt8
    var name: String
    var caps: UInt8

    static func fromProd(_ m: MatchRoomMultilinkBluetoothMeta) -> P1RBLEMeta {
        P1RBLEMeta(version: m.version, topologyRaw: m.topology.rawValue, name: m.displayName, caps: m.capabilities.rawValue)
    }

    func toProd() -> MatchRoomMultilinkBluetoothMeta? {
        guard let t = MatchRoomBluetoothTopology(rawValue: topologyRaw) else { return nil }
        return MatchRoomMultilinkBluetoothMeta(topology: t, displayName: name,
                                               capabilities: MatchRoomMultilinkProtocol.Capabilities(rawValue: caps),
                                               version: version)
    }

    func encode() -> [UInt8]? {
        guard version == 2, topologyRaw <= 1, (caps & ~0x07) == 0, MatchRoomText.isValidName(name) else { return nil }
        let nameB = Array(name.utf8)
        var w = P1ByteWriter()
        w.u8(version)
        w.u8(topologyRaw | (caps << 1))
        w.u8(UInt8(nameB.count))
        w.raw(nameB)
        return w.data
    }

    static func decode(_ bytes: [UInt8]) -> P1RBLEMeta? {
        guard bytes.count >= 3, bytes.count <= 35, bytes[0] == 2 else { return nil }
        let flags = bytes[1]
        guard flags & 0xF0 == 0 else { return nil }
        let topo = flags & 1
        let caps = (flags >> 1) & 0x07
        let nLen = Int(bytes[2])
        guard (1...32).contains(nLen), bytes.count == 3 + nLen else { return nil }
        guard let name = P1RValidate.strictUTF8Name(Array(bytes[3...])) else { return nil }
        return P1RBLEMeta(version: 2, topologyRaw: topo, name: name, caps: caps)
    }
}

// MARK: - 独立心跳新鲜度账本模型（msrm-v2.md §5）

struct P1RefLedger {
    let roomID: UInt64
    let localMember: UInt32
    let localMembership: [UInt8]
    let peerMember: UInt32
    let peerMembership: [UInt8]
    let proofLifetime: TimeInterval

    var localAttachment: UInt64
    var peerAttachment: UInt64
    var nextSequence: UInt64
    var lastFreshPeerAt: TimeInterval?
    var latestPeerHb: P1RHeartbeat?
    private(set) var issued: [UInt64: TimeInterval] = [:]
    private(set) var highestPeerSeq: UInt64 = 0

    init?(roomID: UInt64, localMember: UInt32, localMembership: [UInt8],
          peerMember: UInt32, peerMembership: [UInt8],
          localAttachment: UInt64, peerAttachment: UInt64,
          proofLifetime: TimeInterval, firstSequence: UInt64 = 1) {
        guard roomID != 0, localMember != 0, peerMember != 0, localMember != peerMember,
              (localMember == 1) != (peerMember == 1),
              localAttachment != 0, peerAttachment != 0,
              proofLifetime.isFinite, proofLifetime > 0, firstSequence != 0 else { return nil }
        self.roomID = roomID
        self.localMember = localMember
        self.localMembership = localMembership
        self.peerMember = peerMember
        self.peerMembership = peerMembership
        self.localAttachment = localAttachment
        self.peerAttachment = peerAttachment
        self.proofLifetime = proofLifetime
        self.nextSequence = firstSequence
    }

    var issuedCount: Int { issued.count }
    var localDirRaw: UInt8 { localMember == 1 ? 1 : 0 }
    var peerDirRaw: UInt8 { localDirRaw == 1 ? 0 : 1 }

    mutating func makeMessage(messageID: UInt64, at now: TimeInterval,
                              revision: UInt64, stateFingerprint: UInt32) -> P1RMessage? {
        guard messageID != 0, now.isFinite, nextSequence < UInt64.max else { return nil }
        let hb = P1RHeartbeat(attachment: localAttachment, sequence: nextSequence,
                              echoAttachment: latestPeerHb?.attachment, echoSequence: latestPeerHb?.sequence,
                              revision: revision, fingerprint: stateFingerprint)
        let msg = P1RMessage(dirRaw: localDirRaw, room: roomID, sender: localMember, membership: localMembership,
                             attachment: localAttachment, messageID: messageID, kindRaw: 5,
                             revision: revision, fingerprint: stateFingerprint, body: .heartbeat(hb))
        issued[nextSequence] = now
        nextSequence += 1
        pruneIssued(at: now)
        return msg
    }

    mutating func receive(_ msg: P1RMessage, at now: TimeInterval) -> String {
        guard now.isFinite, msg.isWellFormed, msg.kindRaw == 5, msg.dirRaw == peerDirRaw,
              msg.room == roomID, msg.sender == peerMember, msg.membership == peerMembership,
              case .heartbeat(let hb) = msg.body else { return "invalid" }
        guard msg.attachment == peerAttachment, hb.attachment == peerAttachment else { return "wrongAttachment" }
        if hb.sequence <= highestPeerSeq {
            return hb.sequence == highestPeerSeq ? "duplicate" : "stale"
        }
        highestPeerSeq = hb.sequence
        latestPeerHb = hb
        guard let echoAtt = hb.echoAttachment, let echoSeq = hb.echoSequence else {
            pruneIssued(at: now)
            return "missingProof"
        }
        guard echoAtt == localAttachment, let issuedAt = issued[echoSeq] else {
            pruneIssued(at: now)
            return "unknownProof"
        }
        let verdict: String
        if now < issuedAt {
            verdict = "futureProof"
        } else if now - issuedAt > proofLifetime {
            verdict = "expiredProof"
        } else {
            lastFreshPeerAt = max(lastFreshPeerAt ?? now, now)
            verdict = "fresh"
        }
        pruneIssued(at: now)
        return verdict
    }

    mutating func beginAttachment(localAttachmentID: UInt64, peerAttachmentID: UInt64) -> Bool {
        guard localAttachmentID > localAttachment, peerAttachmentID >= peerAttachment else { return false }
        localAttachment = localAttachmentID
        peerAttachment = peerAttachmentID
        nextSequence = 1
        lastFreshPeerAt = nil
        latestPeerHb = nil
        highestPeerSeq = 0
        issued.removeAll()
        return true
    }

    mutating func resetPeerAttachment(_ attachmentID: UInt64) -> Bool {
        guard attachmentID > peerAttachment else { return false }
        peerAttachment = attachmentID
        latestPeerHb = nil
        highestPeerSeq = 0
        lastFreshPeerAt = nil
        return true
    }

    private mutating func pruneIssued(at now: TimeInterval) {
        issued = issued.filter { _, issuedAt in issuedAt > now || now - issuedAt <= proofLifetime }
    }
}
