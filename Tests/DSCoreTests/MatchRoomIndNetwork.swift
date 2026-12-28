import Foundation

// 独立可控时钟与故障注入内存网络。SUT 自己决定在哪几条链路写哪些字节；网络只执行线缆上的故障与搬运，不替 SUT 选路。

struct IndSimClock {
    private(set) var nowNs: UInt64

    init(startNs: UInt64 = 10_000_000_000_000) { nowNs = startNs }

    mutating func advanceTo(_ targetNs: UInt64) {
        if targetNs > nowNs { nowNs = targetNs }
    }

    mutating func advance(by deltaNs: UInt64) { nowNs &+= deltaNs }
}

struct IndLinkInstanceKey: Hashable {
    var member: UInt32
    var kind: IndLinkKind
    var instanceID: UInt64
}

struct IndAvailableLink: Equatable {
    var peer: UInt32
    var kind: IndLinkKind
    var instanceID: UInt64
}

enum IndLinkNotification {
    case down(kind: IndLinkKind, instanceID: UInt64, reason: String)
    case up(kind: IndLinkKind, instanceID: UInt64)
    case associationChanged(kind: IndLinkKind, instanceID: UInt64, associated: Bool)
}

enum IndWriteBlockMode: String {
    case none
    case probeWhileBlocked
    case holdUntilReleased
    case failAfterStall
}

struct IndLinkFaultConfig {
    var hardDown = false
    var blackholeHostToMember = false
    var blackholeMemberToHost = false
    var blackholeBoth = false
    var lossProbability: Double = 0
    var latencyNs: UInt64
    var jitterNs: UInt64 = 0
    var reorderExtraNs: UInt64 = 0
    var extraDuplicates: Int = 0
    var writeBlockMode: IndWriteBlockMode = .none
    var writeStallNs: UInt64 = 0

    init(kind: IndLinkKind) {
        switch kind {
        case .ethernet: latencyNs = 1_000_000
        case .wifi: latencyNs = 5_000_000
        case .bluetooth: latencyNs = 20_000_000
        }
    }
}

final class IndLinkInstance {
    let member: UInt32
    let kind: IndLinkKind
    let instanceID: UInt64
    var physicalUp: Bool = true
    var replaced = false
    var hostInterfaceEnabled: Bool = true
    var memberInterfaceEnabled: Bool = true
    var reachesHost: Bool = true
    var hostAssociatedMember: UInt32?
    var memberAssociatedHost: Bool = false
    var fault: IndLinkFaultConfig

    init(member: UInt32, kind: IndLinkKind, instanceID: UInt64) {
        self.member = member
        self.kind = kind
        self.instanceID = instanceID
        self.fault = IndLinkFaultConfig(kind: kind)
    }

    var isPathUp: Bool { physicalUp && !fault.hardDown && !replaced }

    var availableForRoom: Bool {
        isPathUp && hostInterfaceEnabled && memberInterfaceEnabled && reachesHost
            && hostAssociatedMember == member && memberAssociatedHost
    }

    var linkStateLabel: String {
        if isPathUp && availableForRoom { return "available" }
        if isPathUp { return "connecting" }
        return "down"
    }
}

struct IndFaultTimelineEntry {
    var faultID: String
    var scenario: String
    var kind: String
    var target: String
    var parameters: [String: Any]
    var startSeq: Int
    var startSimTimeNs: UInt64
    var endSeq: Int?
    var endSimTimeNs: UInt64?
    var cleared: Bool

    func jsonObject() -> [String: Any] {
        [
            "faultID": faultID,
            "scenario": scenario,
            "kind": kind,
            "target": target,
            "parameters": parameters,
            "startSeq": NSNumber(value: startSeq),
            "startSimTimeNs": NSNumber(value: startSimTimeNs),
            "endSeq": endSeq.map { NSNumber(value: $0) } ?? NSNull(),
            "endSimTimeNs": endSimTimeNs.map { NSNumber(value: $0) } ?? NSNull(),
            "cleared": cleared,
        ]
    }
}

private struct IndQueuedItem {
    var deliverAtNs: UInt64
    var itemID: Int
    var copyIndex: Int
    var from: UInt32
    var to: UInt32
    var linkKind: IndLinkKind
    var linkInstanceID: UInt64
    var bytes: [UInt8]
    var sentSimTimeNs: UInt64
    var sentDeviceClockNs: UInt64
    var sourceKind: String
    var outcome: String
    var dropReason: String
    var deliverAtDeviceOffsetNote: UInt64
    var nonCritical: Bool
}

private struct IndMinHeap {
    private var storage: [IndQueuedItem] = []

    var count: Int { storage.count }
    var isEmpty: Bool { storage.isEmpty }

    private func earlier(_ a: IndQueuedItem, _ b: IndQueuedItem) -> Bool {
        if a.deliverAtNs != b.deliverAtNs { return a.deliverAtNs < b.deliverAtNs }
        if a.itemID != b.itemID { return a.itemID < b.itemID }
        return a.copyIndex < b.copyIndex
    }

    mutating func push(_ item: IndQueuedItem) {
        storage.append(item)
        var child = storage.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            if earlier(storage[child], storage[parent]) {
                storage.swapAt(child, parent)
                child = parent
            } else {
                break
            }
        }
    }

    mutating func popMin() -> IndQueuedItem? {
        guard !storage.isEmpty else { return nil }
        if storage.count == 1 { return storage.removeLast() }
        let top = storage[0]
        storage[0] = storage.removeLast()
        var parent = 0
        while true {
            let left = parent * 2 + 1
            let right = left + 1
            var smallest = parent
            if left < storage.count && earlier(storage[left], storage[smallest]) { smallest = left }
            if right < storage.count && earlier(storage[right], storage[smallest]) { smallest = right }
            if smallest == parent { break }
            storage.swapAt(parent, smallest)
            parent = smallest
        }
        return top
    }

    func allItems() -> [IndQueuedItem] { storage }
}

struct IndDeliveredPacket {
    var itemID: Int
    var copyIndex: Int
    var sourceKind: String
    var from: UInt32
    var to: UInt32
    var linkKind: IndLinkKind
    var linkInstanceID: UInt64
    var bytes: [UInt8]
    var sentSimTimeNs: UInt64
    var recvSimTimeNs: UInt64
    var sentDeviceClockNs: UInt64
    var recvDeviceClockNs: UInt64
}

final class IndFaultNetwork {
    static let hostID: UInt32 = 1

    let trace: IndTraceRecorder
    private var clock: IndSimClock
    private var prng: IndSplitMix64
    private var instances: [IndLinkInstanceKey: IndLinkInstance] = [:]
    private var currentInstanceByPath: [String: UInt64] = [:]
    private var heap = IndMinHeap()
    private var nextItemID = 1
    private var heldWrites: [IndLinkInstanceKey: [IndQueuedItem]] = [:]
    private var nonCriticalQueueLimitByInstance: [IndLinkInstanceKey: Int] = [:]
    private(set) var faults: [IndFaultTimelineEntry] = []
    private var openFaultIndexByID: [String: Int] = [:]
    private var clockOffsetsNs: [UInt32: Int64] = [:]
    private(set) var nonCriticalOverflowCount = 0

    var onDeliverBytes: ((IndDeliveredPacket) -> Void)?
    var onLinkNotification: ((UInt32, UInt32, IndLinkNotification) -> Void)?
    var isNodeAlive: ((UInt32) -> Bool)?
    var deviceClockOffsetNs: ((UInt32) -> Int64)?
    var onBlockedWriteProbe: ((UInt32, UInt32, IndLinkKind, Bool) -> Void)?

    init(seed: UInt64, trace: IndTraceRecorder, startNs: UInt64 = 10_000_000_000_000) {
        self.trace = trace
        self.prng = IndSplitMix64(seed: seed)
        self.clock = IndSimClock(startNs: startNs)
    }

    var nowNs: UInt64 { clock.nowNs }

    func clockNs(for node: UInt32) -> UInt64 {
        let offset = deviceClockOffsetNs?(node) ?? clockOffsetsNs[node] ?? 0
        return UInt64(bitPattern: Int64(bitPattern: nowNs) &+ offset)
    }

    func setClockOffset(_ offset: Int64, for node: UInt32) {
        clockOffsetsNs[node] = offset
    }

    func setPhysicalPath(member: UInt32, kind: IndLinkKind, present: Bool, associated: Bool, notify: Bool = true) {
        let current = currentInstanceID(member: member, kind: kind)
        let key = IndLinkInstanceKey(member: member, kind: kind, instanceID: current)
        let inst: IndLinkInstance
        if let existing = instances[key] {
            inst = existing
            inst.physicalUp = present
            inst.fault.hardDown = false
            if !present {
                inst.hostAssociatedMember = nil
                inst.memberAssociatedHost = false
            } else if associated {
                inst.hostAssociatedMember = member
                inst.memberAssociatedHost = true
            } else {
                inst.hostAssociatedMember = nil
                inst.memberAssociatedHost = false
            }
        } else {
            inst = IndLinkInstance(member: member, kind: kind, instanceID: current)
            inst.physicalUp = present
            inst.hostAssociatedMember = associated ? member : nil
            inst.memberAssociatedHost = associated
            instances[key] = inst
        }
        emitLinkChanged(inst)
        guard notify else { return }
        if present {
            onLinkNotification?(member, member, .up(kind: kind, instanceID: current))
            onLinkNotification?(Self.hostID, member, .up(kind: kind, instanceID: current))
        } else {
            onLinkNotification?(member, member, .down(kind: kind, instanceID: current, reason: "physicalRemoved"))
            onLinkNotification?(Self.hostID, member, .down(kind: kind, instanceID: current, reason: "physicalRemoved"))
        }
    }

    func currentInstanceID(member: UInt32, kind: IndLinkKind) -> UInt64 {
        currentInstanceByPath["\(member):\(kind.rawValue)"] ?? 1
    }

    private func instance(for member: UInt32, kind: IndLinkKind) -> IndLinkInstance {
        let instanceID = currentInstanceID(member: member, kind: kind)
        let key = IndLinkInstanceKey(member: member, kind: kind, instanceID: instanceID)
        if let existing = instances[key] { return existing }
        let created = IndLinkInstance(member: member, kind: kind, instanceID: instanceID)
        instances[key] = created
        return created
    }

    func instance(member: UInt32, kind: IndLinkKind, instanceID: UInt64) -> IndLinkInstance? {
        instances[IndLinkInstanceKey(member: member, kind: kind, instanceID: instanceID)]
    }

    func setAssociation(member: UInt32, kind: IndLinkKind, hostSide: Bool, memberSide: Bool) {
        let inst = instance(for: member, kind: kind)
        inst.hostAssociatedMember = hostSide ? member : nil
        inst.memberAssociatedHost = memberSide
        emitLinkChanged(inst)
        let associated = inst.availableForRoom
        onLinkNotification?(member, member, .associationChanged(kind: kind, instanceID: inst.instanceID, associated: associated))
        onLinkNotification?(Self.hostID, member, .associationChanged(kind: kind, instanceID: inst.instanceID, associated: associated))
    }

    func setInterfaceFacts(member: UInt32, kind: IndLinkKind,
                           hostInterfaceEnabled: Bool? = nil, memberInterfaceEnabled: Bool? = nil,
                           reachesHost: Bool? = nil) {
        let inst = instance(for: member, kind: kind)
        if let hostInterfaceEnabled { inst.hostInterfaceEnabled = hostInterfaceEnabled }
        if let memberInterfaceEnabled { inst.memberInterfaceEnabled = memberInterfaceEnabled }
        if let reachesHost { inst.reachesHost = reachesHost }
        emitLinkChanged(inst)
    }

    private func emitLinkChanged(_ inst: IndLinkInstance) {
        trace.emit("linkChanged", simTimeNs: nowNs, fields: [
            "member": NSNumber(value: inst.member),
            "linkKind": inst.kind.rawValue,
            "instanceID": NSNumber(value: inst.instanceID),
            "physicalUp": inst.physicalUp,
            "replaced": inst.replaced,
            "hardDown": inst.fault.hardDown,
            "hostAssociated": inst.hostAssociatedMember != nil,
            "memberAssociated": inst.memberAssociatedHost,
            "available": inst.availableForRoom,
            "state": inst.linkStateLabel,
            "deviceClockNs": NSNumber(value: clockNs(for: inst.member)),
        ])
    }

    func availableLinks(from local: UInt32, to remote: UInt32) -> [IndAvailableLink] {
        guard local != remote else { return [] }
        var result: [IndAvailableLink] = []
        for inst in instances.values where inst.availableForRoom {
            if local == Self.hostID && remote == inst.member {
                result.append(IndAvailableLink(peer: remote, kind: inst.kind, instanceID: inst.instanceID))
            } else if remote == Self.hostID && local == inst.member {
                result.append(IndAvailableLink(peer: remote, kind: inst.kind, instanceID: inst.instanceID))
            }
        }
        return result.sorted {
            if $0.kind.priority != $1.kind.priority { return $0.kind.priority < $1.kind.priority }
            return $0.instanceID < $1.instanceID
        }
    }

    func allKnownLinks(forMember member: UInt32) -> [IndAvailableLink] {
        guard member != Self.hostID else {
            return instances.values.filter { $0.instanceID == currentInstanceID(member: $0.member, kind: $0.kind) && $0.availableForRoom }
                .map { IndAvailableLink(peer: $0.member, kind: $0.kind, instanceID: $0.instanceID) }
                .sorted { $0.peer < $1.peer }
        }
        return availableLinks(from: member, to: Self.hostID)
    }

    @discardableResult
    func sendOnLink(from: UInt32, to: UInt32, linkKind: IndLinkKind, linkInstanceID: UInt64,
                    bytes: [UInt8], isCriticalHint: Bool, label: String) -> Bool {
        let itemID = nextItemID
        nextItemID += 1
        let key = IndLinkInstanceKey(member: from == Self.hostID ? to : from, kind: linkKind, instanceID: linkInstanceID)
        let inst = instances[key]
        let kindLabel = Self.kindLabel(fromBytes: bytes) ?? label
        let actualCritical = Self.isCriticalKindLabel(kindLabel)
        let senderClock = clockNs(for: from)

        trace.emit("netWrite", simTimeNs: nowNs, fields: [
            "itemID": NSNumber(value: itemID),
            "node": NSNumber(value: from),
            "to": NSNumber(value: to),
            "linkKind": linkKind.rawValue,
            "linkInstanceID": NSNumber(value: linkInstanceID),
            "bytesHex": indBytesToHex(bytes),
            "byteCount": NSNumber(value: bytes.count),
            "payloadDigest": indDigest(bytes),
            "msgKind": kindLabel,
            "criticalHint": isCriticalHint,
            "deviceClockNs": NSNumber(value: senderClock),
        ])

        func finish(_ accepted: Bool, _ scheduled: Int, _ held: Bool, _ overflow: Bool, _ immediate: String?, _ ret: Bool) -> Bool {
            trace.emit("netWriteOutcome", simTimeNs: nowNs, fields: [
                "itemID": NSNumber(value: itemID),
                "acceptedByLink": accepted,
                "held": held,
                "scheduledCopies": NSNumber(value: scheduled),
                "queueOverflow": overflow,
                "immediateDrop": immediate ?? NSNull(),
            ])
            return ret
        }

        guard let inst, inst.isPathUp else {
            trace.emit("netDrop", simTimeNs: nowNs, fields: [
                "itemID": NSNumber(value: itemID), "reason": "linkDownBeforeWrite",
                "node": NSNumber(value: from), "to": NSNumber(value: to),
            ])
            return finish(false, 0, false, false, "linkDownBeforeWrite", false)
        }

        if !actualCritical {
            let limit = nonCriticalQueueLimitByInstance[key] ?? 64
            let pending = pendingCount(for: key)
            if pending >= limit {
                nonCriticalOverflowCount += 1
                trace.emit("netDrop", simTimeNs: nowNs, fields: [
                    "itemID": NSNumber(value: itemID), "reason": "queueOverflow",
                    "node": NSNumber(value: from), "to": NSNumber(value: to),
                ])
                return finish(false, 0, false, true, "queueOverflow", false)
            }
        }

        let copies = 1 + max(0, inst.fault.extraDuplicates)

        switch inst.fault.writeBlockMode {
        case .probeWhileBlocked:
            trace.emit("netBlockStart", simTimeNs: nowNs, fields: [
                "node": NSNumber(value: from), "to": NSNumber(value: to),
                "linkKind": linkKind.rawValue, "linkInstanceID": NSNumber(value: linkInstanceID),
                "mode": "probeWhileBlocked", "deviceClockNs": NSNumber(value: senderClock),
            ])
            onBlockedWriteProbe?(from, to, linkKind, isCriticalHint)
            trace.emit("netBlockEnd", simTimeNs: nowNs, fields: [
                "node": NSNumber(value: from), "to": NSNumber(value: to),
                "linkKind": linkKind.rawValue, "linkInstanceID": NSNumber(value: linkInstanceID),
                "released": true,
            ])
        case .holdUntilReleased:
            var heldItems: [IndQueuedItem] = []
            for copyIndex in 0..<copies {
                let item = makeQueuedItem(itemID: itemID, copyIndex: copyIndex, from: from, to: to, kind: linkKind,
                                          linkInstanceID: linkInstanceID, bytes: bytes, inst: inst)
                heldItems.append(item)
            }
            heldWrites[key, default: []].append(contentsOf: heldItems)
            return finish(true, copies, true, false, nil, true)
        case .failAfterStall:
            trace.emit("netBlockStart", simTimeNs: nowNs, fields: [
                "node": NSNumber(value: from), "to": NSNumber(value: to),
                "linkKind": linkKind.rawValue, "linkInstanceID": NSNumber(value: linkInstanceID),
                "mode": "failAfterStall", "deviceClockNs": NSNumber(value: senderClock),
            ])
            trace.emit("netBlockEnd", simTimeNs: nowNs, fields: [
                "node": NSNumber(value: from), "to": NSNumber(value: to),
                "linkKind": linkKind.rawValue, "linkInstanceID": NSNumber(value: linkInstanceID),
                "released": false, "stalledNs": NSNumber(value: inst.fault.writeStallNs),
            ])
            trace.emit("netDrop", simTimeNs: nowNs, fields: [
                "itemID": NSNumber(value: itemID), "reason": "writeStallFailed",
                "node": NSNumber(value: from), "to": NSNumber(value: to),
            ])
            return finish(false, 0, false, false, "writeStallFailed", false)
        case .none:
            break
        }

        for copyIndex in 0..<copies {
            var item = makeQueuedItem(itemID: itemID, copyIndex: copyIndex, from: from, to: to, kind: linkKind,
                                      linkInstanceID: linkInstanceID, bytes: bytes, inst: inst)
            item.deliverAtNs = nowNs &+ inst.fault.writeStallNs &+ inst.fault.latencyNs &+ item.deliverAtDeviceOffsetNote
            heap.push(item)
        }
        return finish(true, copies, false, false, nil, true)
    }

    private func pendingCount(for key: IndLinkInstanceKey) -> Int {
        var count = heldWrites[key]?.count ?? 0
        for item in heap.allItems() where item.sourceKind == "write" {
            let itemMember = item.from == Self.hostID ? item.to : item.from
            if itemMember == key.member && item.linkKind == key.kind && item.linkInstanceID == key.instanceID
                && item.nonCritical {
                count += 1
            }
        }
        return count
    }

    private func mediumOutcome(inst: IndLinkInstance, from: UInt32) -> String {
        if inst.fault.blackholeBoth { return "drop:blackholeBoth" }
        if from == Self.hostID, inst.fault.blackholeHostToMember { return "drop:directionHostToMember" }
        if from != Self.hostID, inst.fault.blackholeMemberToHost { return "drop:directionMemberToHost" }
        return "pending"
    }

    private func makeQueuedItem(itemID: Int, copyIndex: Int, from: UInt32, to: UInt32, kind: IndLinkKind,
                                linkInstanceID: UInt64, bytes: [UInt8], inst: IndLinkInstance) -> IndQueuedItem {
        let medium = mediumOutcome(inst: inst, from: from)
        var outcome = "deliver"
        var reason = ""
        if medium.hasPrefix("drop:") {
            outcome = "drop"
            reason = String(medium.dropFirst(5))
        } else if prng.chance(inst.fault.lossProbability) {
            outcome = "drop"
            reason = "randomLoss"
        }
        let jitter = UInt64(prng.int(Int(min(inst.fault.jitterNs, UInt64(Int.max))) + 1))
        let extra = UInt64(prng.int(Int(min(inst.fault.reorderExtraNs, UInt64(Int.max))) + 1))
        return IndQueuedItem(
            deliverAtNs: nowNs &+ inst.fault.latencyNs, itemID: itemID, copyIndex: copyIndex,
            from: from, to: to, linkKind: kind, linkInstanceID: linkInstanceID, bytes: bytes,
            sentSimTimeNs: nowNs, sentDeviceClockNs: clockNs(for: from), sourceKind: "write",
            outcome: outcome, dropReason: reason, deliverAtDeviceOffsetNote: jitter &+ extra,
            nonCritical: !Self.isCriticalKindLabel(Self.kindLabel(fromBytes: bytes) ?? "")
        )
    }

    func releaseHeldWrites(member: UInt32, kind: IndLinkKind, onlyFirst: Bool = false) {
        let current = currentInstanceID(member: member, kind: kind)
        let key = IndLinkInstanceKey(member: member, kind: kind, instanceID: current)
        guard var list = heldWrites[key], !list.isEmpty else { return }
        let count = onlyFirst ? 1 : list.count
        let releasing = Array(list.prefix(count))
        list.removeFirst(count)
        heldWrites[key] = list
        let inst = instance(for: member, kind: kind)
        for var item in releasing {
            item.deliverAtNs = nowNs &+ inst.fault.latencyNs &+ item.deliverAtDeviceOffsetNote
            heap.push(item)
        }
        trace.emit("faultCleared", simTimeNs: nowNs, fields: [
            "faultKind": "writeHoldRelease", "member": NSNumber(value: member),
            "linkKind": kind.rawValue, "releasedCount": NSNumber(value: releasing.count),
        ])
    }

    private func dropHeldWrites(member: UInt32, kind: IndLinkKind) {
        let key = IndLinkInstanceKey(member: member, kind: kind, instanceID: currentInstanceID(member: member, kind: kind))
        if let held = heldWrites.removeValue(forKey: key) {
            for item in held {
                trace.emit("netDrop", simTimeNs: nowNs, fields: [
                    "itemID": NSNumber(value: item.itemID), "copyIndex": NSNumber(value: item.copyIndex),
                    "reason": "heldWriteDropped",
                    "node": NSNumber(value: item.from), "to": NSNumber(value: item.to),
                ])
            }
        }
    }

    @discardableResult
    func injectBytes(to target: UInt32, from claimedSender: UInt32, linkKind: IndLinkKind, linkInstanceID: UInt64,
                     bytes: [UInt8], delayNs: UInt64 = 0, label: String = "inject") -> Int {
        let itemID = nextItemID
        nextItemID += 1
        trace.emit("netInject", simTimeNs: nowNs, fields: [
            "itemID": NSNumber(value: itemID), "node": NSNumber(value: claimedSender),
            "target": NSNumber(value: target), "linkKind": linkKind.rawValue,
            "linkInstanceID": NSNumber(value: linkInstanceID), "bytesHex": indBytesToHex(bytes),
            "payloadDigest": indDigest(bytes), "msgKind": label,
            "deviceClockNs": NSNumber(value: clockNs(for: claimedSender)),
        ])
        let item = IndQueuedItem(
            deliverAtNs: nowNs &+ delayNs, itemID: itemID, copyIndex: 0, from: claimedSender, to: target,
            linkKind: linkKind, linkInstanceID: linkInstanceID, bytes: bytes, sentSimTimeNs: nowNs,
            sentDeviceClockNs: clockNs(for: claimedSender), sourceKind: "inject",
            outcome: "deliver", dropReason: "", deliverAtDeviceOffsetNote: 0, nonCritical: false
        )
        heap.push(item)
        return itemID
    }

    var pendingHeapCount: Int { heap.count }
    var pendingCopyCount: Int { heap.count + heldWrites.values.reduce(0) { $0 + $1.count } }

    func advanceClockBy(_ deltaNs: UInt64) {
        clock.advance(by: deltaNs)
    }

    func advanceClockTo(_ targetNs: UInt64) {
        clock.advanceTo(targetNs)
    }

    func advanceToAndDeliver(_ targetNs: UInt64) {
        while true {
            let due = heap.allItems().filter { $0.deliverAtNs <= targetNs }
            guard let peek = due.min(by: { lhs, rhs in
                lhs.deliverAtNs == rhs.deliverAtNs
                    ? (lhs.itemID == rhs.itemID ? lhs.copyIndex < rhs.copyIndex : lhs.itemID < rhs.itemID)
                    : lhs.deliverAtNs < rhs.deliverAtNs
            }) else { break }
            removeSpecific(itemID: peek.itemID, copyIndex: peek.copyIndex)
            deliver(peek)
        }
        clock.advanceTo(targetNs)
    }

    func physicallyReachableLinks(from local: UInt32, to remote: UInt32) -> [IndAvailableLink] {
        guard local != remote else { return [] }
        return instances.values.filter { inst in
            inst.isPathUp && inst.hostInterfaceEnabled && inst.memberInterfaceEnabled && inst.reachesHost
                && inst.instanceID == currentInstanceID(member: inst.member, kind: inst.kind)
                && ((local == Self.hostID && remote == inst.member) || (remote == Self.hostID && local == inst.member))
        }.map { IndAvailableLink(peer: remote, kind: $0.kind, instanceID: $0.instanceID) }
        .sorted {
            if $0.kind.priority != $1.kind.priority { return $0.kind.priority < $1.kind.priority }
            return $0.instanceID < $1.instanceID
        }
    }

    func deliverNext() -> Bool {
        guard let item = heap.popMin() else { return false }
        deliver(item)
        return true
    }

    func deliverAllScheduled() {
        var guardCount = 0
        while !heap.isEmpty {
            guardCount += 1
            if guardCount > 200_000 { break }
            _ = deliverNext()
        }
    }

    func deliverUpTo(_ simTimeNs: UInt64) {
        while true {
            let candidates = heap.allItems().filter { $0.deliverAtNs <= simTimeNs }
            guard let peek = candidates.min(by: { lhs, rhs in
                lhs.deliverAtNs == rhs.deliverAtNs
                    ? (lhs.itemID == rhs.itemID ? lhs.copyIndex < rhs.copyIndex : lhs.itemID < rhs.itemID)
                    : lhs.deliverAtNs < rhs.deliverAtNs
            }) else { break }
            removeSpecific(itemID: peek.itemID, copyIndex: peek.copyIndex)
            deliver(peek)
        }
    }

    private func removeSpecific(itemID: Int, copyIndex: Int) {
        let items = heap.allItems()
        var rebuilt = IndMinHeap()
        for item in items where !(item.itemID == itemID && item.copyIndex == copyIndex) {
            rebuilt.push(item)
        }
        heap = rebuilt
    }

    func deliverMatching(_ predicate: (Int, [UInt8]) -> Bool) {
        var guardCount = 0
        while guardCount < 100_000 {
            guardCount += 1
            guard let target = heap.allItems().first(where: { predicate($0.itemID, $0.bytes) }) else { break }
            removeSpecific(itemID: target.itemID, copyIndex: target.copyIndex)
            deliver(target)
        }
    }

    func deliverSpecific(itemID: Int, copyIndex: Int = 0) -> Bool {
        guard let target = heap.allItems().first(where: { $0.itemID == itemID && $0.copyIndex == copyIndex }) else { return false }
        removeSpecific(itemID: itemID, copyIndex: copyIndex)
        deliver(target)
        return true
    }

    private func deliver(_ item: IndQueuedItem) {
        clock.advanceTo(item.deliverAtNs)
        if item.outcome == "drop" {
            trace.emit("netDrop", simTimeNs: nowNs, fields: [
                "itemID": NSNumber(value: item.itemID), "copyIndex": NSNumber(value: item.copyIndex),
                "reason": item.dropReason, "node": NSNumber(value: item.from), "to": NSNumber(value: item.to),
                "linkKind": item.linkKind.rawValue, "deviceClockNs": NSNumber(value: clockNs(for: item.from)),
            ])
            return
        }
        if let alive = isNodeAlive, !alive(item.to) {
            trace.emit("netDrop", simTimeNs: nowNs, fields: [
                "itemID": NSNumber(value: item.itemID), "copyIndex": NSNumber(value: item.copyIndex),
                "reason": "crashedRecipient", "node": NSNumber(value: item.from), "to": NSNumber(value: item.to),
                "linkKind": item.linkKind.rawValue, "deviceClockNs": NSNumber(value: clockNs(for: item.from)),
            ])
            return
        }
        let pkt = IndDeliveredPacket(
            itemID: item.itemID, copyIndex: item.copyIndex, sourceKind: item.sourceKind,
            from: item.from, to: item.to, linkKind: item.linkKind, linkInstanceID: item.linkInstanceID,
            bytes: item.bytes, sentSimTimeNs: item.sentSimTimeNs, recvSimTimeNs: nowNs,
            sentDeviceClockNs: item.sentDeviceClockNs, recvDeviceClockNs: clockNs(for: item.to)
        )
        onDeliverBytes?(pkt)
    }

    // MARK: - 故障注入与恢复（写故障时间线）

    @discardableResult
    private func openFault(kind: String, target: String, parameters: [String: Any], faultID: String? = nil) -> String {
        let id = faultID ?? "F\(faults.count + 1)"
        let seq = trace.emit("faultInjected", simTimeNs: nowNs, fields: [
            "faultID": id, "faultKind": kind, "target": target, "parameters": parameters,
        ])
        faults.append(IndFaultTimelineEntry(
            faultID: id, scenario: trace.currentScenario, kind: kind, target: target,
            parameters: parameters, startSeq: seq, startSimTimeNs: nowNs,
            endSeq: nil, endSimTimeNs: nil, cleared: false
        ))
        openFaultIndexByID[id] = faults.count - 1
        return id
    }

    func closeFault(_ id: String, faultKind: String) {
        guard let index = openFaultIndexByID[id] else { return }
        let seq = trace.emit("faultCleared", simTimeNs: nowNs, fields: [
            "faultID": id, "faultKind": faultKind,
        ])
        faults[index].endSeq = seq
        faults[index].endSimTimeNs = nowNs
        faults[index].cleared = true
        openFaultIndexByID.removeValue(forKey: id)
    }

    func disconnectPhysical(member: UInt32, kind: IndLinkKind, notify: Bool = true, reason: String = "linkDisconnected") {
        let inst = instance(for: member, kind: kind)
        inst.physicalUp = false
        inst.fault.hardDown = true
        inst.hostAssociatedMember = nil
        inst.memberAssociatedHost = false
        dropHeldWrites(member: member, kind: kind)
        let faultID = openFault(kind: "linkDisconnect", target: "\(member):\(kind.rawValue)",
                                parameters: ["notifyTransport": notify, "reason": reason])
        emitLinkChanged(inst)
        if notify {
            onLinkNotification?(member, member, .down(kind: kind, instanceID: inst.instanceID, reason: reason))
            onLinkNotification?(Self.hostID, member, .down(kind: kind, instanceID: inst.instanceID, reason: reason))
        }
        _ = faultID
    }

    func restorePhysical(member: UInt32, kind: IndLinkKind, newInstance: Bool = true, notify: Bool = true) {
        if newInstance {
            let old = instance(for: member, kind: kind)
            old.replaced = true
            emitLinkChanged(old)
            let pathKey = "\(member):\(kind.rawValue)"
            let nextID = (currentInstanceByPath[pathKey] ?? old.instanceID) + 1
            currentInstanceByPath[pathKey] = nextID
            let fresh = IndLinkInstance(member: member, kind: kind, instanceID: nextID)
            instances[IndLinkInstanceKey(member: member, kind: kind, instanceID: nextID)] = fresh
        }
        let inst = instance(for: member, kind: kind)
        inst.physicalUp = true
        inst.fault.hardDown = false
        inst.replaced = false
        emitLinkChanged(inst)
        closeMatchingFaults(kind: "linkDisconnect", target: "\(member):\(kind.rawValue)")
        if notify {
            onLinkNotification?(member, member, .up(kind: kind, instanceID: inst.instanceID))
            onLinkNotification?(Self.hostID, member, .up(kind: kind, instanceID: inst.instanceID))
        }
    }

    private func closeMatchingFaults(kind: String, target: String) {
        for entry in faults where entry.kind == kind && entry.target == target && !entry.cleared {
            closeFault(entry.faultID, faultKind: kind)
        }
    }

    func setDirectionalFault(member: UInt32, kind: IndLinkKind,
                             hostToMemberDrop: Bool, memberToHostDrop: Bool) {
        let inst = instance(for: member, kind: kind)
        inst.fault.blackholeHostToMember = hostToMemberDrop
        inst.fault.blackholeMemberToHost = memberToHostDrop
        if hostToMemberDrop || memberToHostDrop {
            openFault(kind: "oneWayAnomaly", target: "\(member):\(kind.rawValue)",
                      parameters: ["hostToMemberDrop": hostToMemberDrop, "memberToHostDrop": memberToHostDrop])
        } else {
            closeMatchingFaults(kind: "oneWayAnomaly", target: "\(member):\(kind.rawValue)")
        }
    }

    func setBlackhole(member: UInt32, kind: IndLinkKind, enabled: Bool) {
        let inst = instance(for: member, kind: kind)
        inst.fault.blackholeBoth = enabled
        if enabled {
            openFault(kind: "silentBlackhole", target: "\(member):\(kind.rawValue)", parameters: [:])
        } else {
            closeMatchingFaults(kind: "silentBlackhole", target: "\(member):\(kind.rawValue)")
        }
    }

    func setImpairment(member: UInt32, kind: IndLinkKind, latencyNs: UInt64? = nil,
                       jitterNs: UInt64? = nil, lossProbability: Double? = nil,
                       reorderExtraNs: UInt64? = nil, extraDuplicates: Int? = nil) {
        let inst = instance(for: member, kind: kind)
        if let latencyNs { inst.fault.latencyNs = latencyNs }
        if let jitterNs { inst.fault.jitterNs = jitterNs }
        if let lossProbability { inst.fault.lossProbability = min(1, max(0, lossProbability)) }
        if let reorderExtraNs { inst.fault.reorderExtraNs = reorderExtraNs }
        if let extraDuplicates { inst.fault.extraDuplicates = max(0, extraDuplicates) }
        openFault(kind: "impairment", target: "\(member):\(kind.rawValue)", parameters: [
            "latencyNs": NSNumber(value: inst.fault.latencyNs),
            "jitterNs": NSNumber(value: inst.fault.jitterNs),
            "lossProbability": inst.fault.lossProbability,
            "reorderExtraNs": NSNumber(value: inst.fault.reorderExtraNs),
            "extraDuplicates": NSNumber(value: inst.fault.extraDuplicates),
        ])
    }

    func setWriteBlock(member: UInt32, kind: IndLinkKind, mode: IndWriteBlockMode, stallNs: UInt64 = 0) {
        let inst = instance(for: member, kind: kind)
        inst.fault.writeBlockMode = mode
        inst.fault.writeStallNs = stallNs
        if mode != .none {
            openFault(kind: "writeBlock", target: "\(member):\(kind.rawValue)",
                      parameters: ["mode": mode.rawValue, "stallNs": NSNumber(value: stallNs)])
        } else {
            closeMatchingFaults(kind: "writeBlock", target: "\(member):\(kind.rawValue)")
        }
    }

    func setNonCriticalQueueLimit(member: UInt32, kind: IndLinkKind, limit: Int) {
        nonCriticalQueueLimitByInstance[IndLinkInstanceKey(member: member, kind: kind,
                                                          instanceID: currentInstanceID(member: member, kind: kind))] = max(1, limit)
    }

    func heldWriteCount(member: UInt32, kind: IndLinkKind) -> Int {
        heldWrites.filter { $0.key.member == member && $0.key.kind == kind }.values.reduce(0) { $0 + $1.count }
    }

    func replaceLinkInstance(member: UInt32, kind: IndLinkKind) -> UInt64 {
        let old = instance(for: member, kind: kind)
        old.replaced = true
        old.physicalUp = false
        emitLinkChanged(old)
        let pathKey = "\(member):\(kind.rawValue)"
        let nextID = (currentInstanceByPath[pathKey] ?? old.instanceID) + 1
        currentInstanceByPath[pathKey] = nextID
        let fresh = IndLinkInstance(member: member, kind: kind, instanceID: nextID)
        instances[IndLinkInstanceKey(member: member, kind: kind, instanceID: nextID)] = fresh
        emitLinkChanged(fresh)
        onLinkNotification?(member, member, .down(kind: kind, instanceID: old.instanceID, reason: "instanceReplaced"))
        onLinkNotification?(member, member, .up(kind: kind, instanceID: nextID))
        onLinkNotification?(Self.hostID, member, .down(kind: kind, instanceID: old.instanceID, reason: "instanceReplaced"))
        onLinkNotification?(Self.hostID, member, .up(kind: kind, instanceID: nextID))
        return nextID
    }

    func crashNodeLinks(member: UInt32, notify: Bool = false) {
        for kind in IndLinkKind.allCases {
            disconnectPhysical(member: member, kind: kind, notify: notify, reason: "nodeCrash")
        }
    }

    func faultTimelineJSON() -> [String: Any] {
        ["faults": faults.map { $0.jsonObject() }]
    }

    private static func kindLabel(fromBytes bytes: [UInt8]) -> String? {
        guard bytes.count >= 5 else { return nil }
        if bytes[4] == 2 {
            switch IndEnvelopeCodec.decode(bytes) {
            case .success(let env): return env.kind.label
            case .failure: return "undecodable"
            }
        } else if bytes[4] == 1 {
            return "msrm-v1"
        }
        return "version-\(bytes[4])"
    }

    private static func isCriticalKindLabel(_ label: String) -> Bool {
        if label == "log" || label == "diagnostic" || label == "undecodable" || label == "msrm-v1" { return false }
        return true
    }
}
