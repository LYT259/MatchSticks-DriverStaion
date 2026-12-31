// Tests/DSCoreTests/RoomStatusContractTests.swift — ADR-0031 P5 状态契约与 C ABI 回归测试
//
// 覆盖：
// 1. JSON 金样本（idle / v1 / v2 六机多路）与显式 null 字段验证；
// 2. 跨 Swift / Rust / JS 整数安全（UInt64 与 128-bit 标识字符串化，UInt32 成员号数字校验）；
// 3. 设备身份持久随机 UUID 与操作系统实测（绝不按设备名称猜测 OS，符号链接安全）；
// 4. 未知/过期证据退化（房主失联/心跳过期时远端在线、机器人与急停退化为 unknown/staleReport，绝不保绿或写“已解除”）；
// 5. 真实回环双节点 C ABI 集成（ds_core_room_view_json / pollJSON / room_call 一致性、本机机器人/急停实况、v1 兼容边界）；
// 6. 静态安全守卫（契约文件零远程复位/清除急停/强制使能符号）。

import Foundation
import DSCore
import DSCoreFFI

private func decodeJSONObject(_ text: String) -> [String: Any]? {
    guard let data = text.data(using: .utf8),
          let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    return raw
}

private func encodeViewJSON(_ view: RoomStateView) -> String {
    let encoder = JSONEncoder()
    guard let data = try? encoder.encode(view),
          let text = String(data: data, encoding: .utf8) else {
        return ""
    }
    return text
}

// MARK: 1. JSON 金样本与显式 null

private func roomStatusContractGoldenSamplesTests() {
    // A. 空闲态金样本
    let idleText = encodeViewJSON(.idle)
    guard let idleObj = decodeJSONObject(idleText) else {
        check(false, "idle RoomStateView encodes to valid JSON object")
        return
    }
    check((idleObj["schemaVersion"] as? Int) == 2, "idle schemaVersion is 2")
    check(idleObj["roomID"] is NSNull, "idle roomID is explicit JSON null")
    check(idleObj["roomCode"] is NSNull, "idle roomCode is explicit JSON null")
    check((idleObj["protocol"] as? String) == "none", "idle protocol is none")
    check(idleObj["localMemberID"] is NSNull, "idle localMemberID is explicit JSON null")
    check((idleObj["revision"] as? String) == "0", "idle revision is decimal string \"0\"")
    check((idleObj["source"] as? String) == "unavailable", "idle source is unavailable")
    check(idleObj["updatedAtMs"] is NSNull, "idle updatedAtMs is explicit JSON null")
    check((idleObj["stale"] as? Bool) == false, "idle stale is false")
    check((idleObj["members"] as? [Any])?.isEmpty == true, "idle members is empty array")

    // B. ADR-0031 v2 六机多路金样本（含未分配站位 null、多路并存、本机/远端机器人与急停）
    let input = RoomV2StateInput(
        roomID: 81_985_529_216_486_895,
        roomCode: "000123",
        hostMemberID: 1,
        localMemberID: 1,
        revision: 42,
        updatedAtMs: 1_766_900_000_123,
        hostFresh: true,
        members: [
            RoomV2MemberInput(
                memberID: 1,
                deviceID: "7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f31",
                displayName: "Driver 1",
                os: RoomViewOS(family: "macOS", version: "26.2", distribution: nil),
                station: nil,
                ready: false,
                presenceState: .online,
                presenceUpdatedAtMs: 1_766_900_000_123,
                freshHeartbeat: true,
                links: [
                    RoomV2LinkInput(peerMemberID: 2, kind: .ethernet, state: .available, updatedAtMs: 1_766_900_000_100),
                    RoomV2LinkInput(peerMemberID: 2, kind: .wifi, state: .available, updatedAtMs: 1_766_900_000_100),
                    RoomV2LinkInput(peerMemberID: 2, kind: .bluetooth, state: .available, updatedAtMs: 1_766_900_000_100),
                ],
                robot: RoomV2RobotInput(connection: .connected, linkKind: .ethernet, updatedAtMs: 1_766_900_000_120),
                emergency: RoomV2EmergencyInput(state: .notLatched, updatedAtMs: 1_766_900_000_120)
            ),
            RoomV2MemberInput(
                memberID: 2,
                deviceID: "a1b2c3d4-1111-4222-8333-444455556666",
                displayName: "Pit Win11",
                os: RoomViewOS(family: "windows", version: "10.0.22631", distribution: nil),
                station: .blue1,
                ready: true,
                presenceState: .online,
                presenceUpdatedAtMs: 1_766_900_000_110,
                freshHeartbeat: true,
                links: [
                    RoomV2LinkInput(peerMemberID: 1, kind: .ethernet, state: .available, updatedAtMs: 1_766_900_000_100),
                    RoomV2LinkInput(peerMemberID: 1, kind: .wifi, state: .available, updatedAtMs: 1_766_900_000_100),
                    RoomV2LinkInput(peerMemberID: 1, kind: .bluetooth, state: .available, updatedAtMs: 1_766_900_000_100),
                ],
                robot: RoomV2RobotInput(connection: .connected, linkKind: .wifi, updatedAtMs: 1_766_900_000_105),
                emergency: RoomV2EmergencyInput(state: .latched, originMemberID: 2, incidentSequence: 7, updatedAtMs: 1_766_900_000_115)
            ),
        ],
        localObservation: RoomLocalObservation(robotCommState: "connected", localEstopLatched: false, updatedAtMs: 1_766_900_000_120)
    )

    let view = RoomStateViewBuilder.buildFromV2(input)
    let jsonText = encodeViewJSON(view)
    guard let decoded = try? JSONDecoder().decode(RoomStateView.self, from: Data(jsonText.utf8)),
          let raw = decodeJSONObject(jsonText),
          let rawMembers = raw["members"] as? [[String: Any]],
          rawMembers.count == 2 else {
        check(false, "v2 golden sample encodes and decodes cleanly")
        return
    }
    check(decoded == view, "v2 golden sample round-trips losslessly via Codable")
    check((raw["schemaVersion"] as? Int) == 2, "v2 schemaVersion == 2")
    check((raw["roomID"] as? String) == "81985529216486895", "v2 roomID is exact decimal string")
    check((raw["roomCode"] as? String) == "000123", "v2 roomCode preserves leading zeros")
    check((raw["protocol"] as? String) == "msrm-v2", "v2 protocol is msrm-v2")
    check((raw["localMemberID"] as? Int) == 1, "v2 localMemberID is UInt32 number 1")
    check((raw["revision"] as? String) == "42", "v2 revision is decimal string")
    check((raw["source"] as? String) == "v2Authority", "v2 source is v2Authority")
    check((raw["stale"] as? Bool) == false, "v2 fresh view has stale == false")

    let m1 = rawMembers[0]
    check(m1["station"] is NSNull, "unassigned host station encodes as explicit JSON null")
    check((m1["isHost"] as? Bool) == true, "member 1 isHost == true")
    check((m1["ready"] as? Bool) == false, "unassigned host ready == false")
    let m1Device = m1["device"] as? [String: Any]
    check((m1Device?["deviceID"] as? String) == "7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f31", "member 1 deviceID preserved")
    let m1OS = m1Device?["os"] as? [String: Any]
    check((m1OS?["family"] as? String) == "macOS" && (m1OS?["version"] as? String) == "26.2" && m1OS?["distribution"] is NSNull,
          "member 1 OS has family, version, and explicit null distribution")
    let m1Links = m1["roomLinks"] as? [[String: Any]]
    check(m1Links?.count == 3, "member 1 carries all 3 established links (ethernet, wifi, bluetooth)")

    let m2 = rawMembers[1]
    check((m2["station"] as? Int) == 3, "member 2 station is blue1 (3)")
    check((m2["isHost"] as? Bool) == false, "member 2 isHost == false")
    let m2Emergency = m2["emergency"] as? [String: Any]
    check((m2Emergency?["state"] as? String) == "latched", "member 2 emergency state is latched")
    check((m2Emergency?["evidence"] as? String) == "hostReport", "remote latched emergency evidence is hostReport")
    check((m2Emergency?["originMemberID"] as? Int) == 2, "originMemberID is UInt32 number")
    check((m2Emergency?["incidentSequence"] as? String) == "7", "incidentSequence is decimal string")
}

// MARK: 2. JS 整数安全与大 64 位边界

private func roomStatusContractJSIntegerSafetyTests() {
    let beyondSafeInt: UInt64 = 9_007_199_254_740_993 // 2^53 + 1 (loses precision if encoded as JS number)
    let input = RoomV2StateInput(
        roomID: UInt64.max,
        roomCode: "000000",
        hostMemberID: 1,
        localMemberID: 4_294_967_295, // UInt32.max
        revision: beyondSafeInt,
        updatedAtMs: UInt64.max - 1,
        hostFresh: true,
        members: [
            RoomV2MemberInput(
                memberID: 1,
                deviceID: "11111111-2222-4333-8444-555555555555",
                displayName: "Host",
                os: .unknown,
                station: nil,
                ready: false,
                presenceState: .online,
                freshHeartbeat: true
            ),
            RoomV2MemberInput(
                memberID: 4_294_967_295,
                deviceID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
                displayName: "HighID",
                os: .unknown,
                station: .red1,
                ready: false,
                presenceState: .online,
                emergency: RoomV2EmergencyInput(
                    state: .latched,
                    originMemberID: 4_294_967_295,
                    incidentSequence: UInt64.max,
                    updatedAtMs: beyondSafeInt
                )
            ),
        ],
        localObservation: RoomLocalObservation(robotCommState: "idle", localEstopLatched: true, updatedAtMs: beyondSafeInt)
    )

    let view = RoomStateViewBuilder.buildFromV2(input)
    let text = encodeViewJSON(view)
    guard let raw = decodeJSONObject(text),
          let rawMembers = raw["members"] as? [[String: Any]] else {
        check(false, "high-integer RoomStateView encodes cleanly")
        return
    }
    // UInt64 字段必须作为 JSON 字符串输出，绝不能以 JSON 数字形式编码
    check((raw["roomID"] as? String) == "18446744073709551615", "UInt64.max roomID encodes as exact decimal string")
    check((raw["revision"] as? String) == "9007199254740993", "2^53+1 revision encodes as exact decimal string")
    check((raw["updatedAtMs"] as? String) == "18446744073709551614", "UInt64 updatedAtMs encodes as exact decimal string")
    check((raw["localMemberID"] as? NSNumber)?.uint32Value == UInt32.max, "localMemberID preserves UInt32.max")
    let em = rawMembers[1]["emergency"] as? [String: Any]
    check((em?["incidentSequence"] as? String) == "18446744073709551615", "UInt64.max incidentSequence encodes as exact decimal string")
    check((em?["updatedAtMs"] as? String) == "9007199254740993", "2^53+1 emergency updatedAtMs encodes as exact decimal string")

    // 严格十进制解析测试
    check(RoomUInt64Decimal.parse("0") == 0, "decimal parse accepts 0")
    check(RoomUInt64Decimal.parse("18446744073709551615") == UInt64.max, "decimal parse accepts UInt64.max")
    check(RoomUInt64Decimal.parse("18446744073709551616") == nil, "decimal parse rejects UInt64 overflow")
    check(RoomUInt64Decimal.parse("01") == nil, "decimal parse rejects leading zero")
    check(RoomUInt64Decimal.parse("-1") == nil, "decimal parse rejects negative")
    check(RoomUInt64Decimal.parse("+1") == nil, "decimal parse rejects leading plus")
    check(RoomUInt64Decimal.parse(" 42 ") == nil, "decimal parse rejects whitespace")
    check(RoomUInt64Decimal.parse("0x2A") == nil, "decimal parse rejects hex")
    check(RoomUInt64Decimal.parse("") == nil, "decimal parse rejects empty string")
}

// MARK: 3. 设备身份与操作系统实测（绝不按设备名称猜测）

private func roomStatusContractOSAndDeviceIdentityTests() {
    // 持久随机安装 UUID 读写与损坏恢复
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("mds-room-devid-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let fileURL = tempDir.appendingPathComponent("room-device-id.txt")

    let first = RoomLocalDeviceIdentity.loadOrCreate(at: fileURL)
    let second = RoomLocalDeviceIdentity.loadOrCreate(at: fileURL)
    check(first == second, "persistent deviceID stays stable across reloads")
    check(RoomDeviceIDValidator.normalize(first) == first, "persistent deviceID is canonical lowercase UUID")

    // 模拟 POSIX 平台上 linkItem 失败时的回退路径（Windows 路径直接走 moveItem）
    #if !os(Windows)
    final class LinkFailingFileManager: FileManager {
        override func linkItem(at srcURL: URL, to dstURL: URL) throws {
            throw CocoaError(.featureUnsupported)
        }
    }
    let fallbackURL = tempDir.appendingPathComponent("fallback-device-id.txt")
    let fallbackFM = LinkFailingFileManager()
    let fallbackFirst = RoomLocalDeviceIdentity.loadOrCreate(at: fallbackURL, fileManager: fallbackFM)
    let fallbackSecond = RoomLocalDeviceIdentity.loadOrCreate(at: fallbackURL, fileManager: fallbackFM)
    check(fallbackFirst == fallbackSecond && RoomDeviceIDValidator.normalize(fallbackFirst) == fallbackFirst,
          "deviceID persists via moveItem fallback when linkItem is unsupported (#558)")
    #endif

    // 损坏文件自动替换为新的合法随机 UUID
    try? Data("00:11:22:33:44:55\n".utf8).write(to: fileURL)
    let recovered = RoomLocalDeviceIdentity.loadOrCreate(at: fileURL)
    check(RoomDeviceIDValidator.normalize(recovered) == recovered && recovered != "00:11:22:33:44:55",
          "corrupt MAC-like deviceID file is replaced with a fresh random UUID")

    // 符号链接不跟随
    let symlinkURL = tempDir.appendingPathComponent("symlink-device-id.txt")
    let targetURL = tempDir.appendingPathComponent("secret-outside.txt")
    try? Data("do-not-overwrite".utf8).write(to: targetURL)
    #if !os(Windows)
    if (try? FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: targetURL)) != nil {
        let symID = RoomLocalDeviceIdentity.loadOrCreate(at: symlinkURL)
        check(RoomDeviceIDValidator.normalize(symID) == symID, "symlink path safely falls back to in-memory random UUID")
        let intact = (try? String(contentsOf: targetURL, encoding: .utf8)) == "do-not-overwrite"
        check(intact, "symlink target file is never modified")
    }
    #endif

    // 非法标识拒绝：MAC / 序列号 / 重连凭证 / 队号均不得被当成 deviceID
    check(RoomDeviceIDValidator.normalize("AA:BB:CC:DD:EE:FF") == nil, "MAC address rejected as deviceID")
    check(RoomDeviceIDValidator.normalize("C02ZN123MD6R") == nil, "hardware serial rejected as deviceID")
    check(RoomDeviceIDValidator.normalize("deadbeef00000001") == nil, "resume token hex rejected as deviceID")
    check(RoomDeviceIDValidator.normalize("1234") == nil, "team number rejected as deviceID")
    check(RoomDeviceIDValidator.normalize("7F0A9E4C-0F5F-4B1E-A1E0-1F7C4A7A0F31") == "7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f31",
          "uppercase UUID normalized to canonical lowercase")

    // Linux /etc/os-release 严格解析（不猜测发行版）
    let ubuntu = RoomLocalOSDetector.parseLinuxOSRelease("""
    NAME="Ubuntu"
    ID=ubuntu
    VERSION_ID="24.04"
    """)
    check(ubuntu == RoomViewOS(family: "linux", version: "24.04", distribution: "ubuntu"),
          "Ubuntu /etc/os-release parsed accurately")

    let fedora = RoomLocalOSDetector.parseLinuxOSRelease("ID='fedora'\nVERSION_ID=\"41\"\n")
    check(fedora == RoomViewOS(family: "linux", version: "41", distribution: "fedora"),
          "Fedora /etc/os-release parsed accurately")

    let bareLinux = RoomLocalOSDetector.parseLinuxOSRelease("# no ID or version\nPRETTY_NAME=\"Custom Linux\"\n")
    check(bareLinux == RoomViewOS(family: "linux", version: nil, distribution: nil),
          "missing ID/VERSION_ID keeps nil without guessing Ubuntu")

    // macOS / Windows 版本保留实测值，不猜测
    let mac = RoomLocalOSDetector.fromMacOSVersion(OperatingSystemVersion(majorVersion: 15, minorVersion: 3, patchVersion: 1))
    check(mac == RoomViewOS(family: "macOS", version: "15.3.1", distribution: nil), "macOS version formatted accurately")
    let win11 = RoomLocalOSDetector.fromWindowsVersion(OperatingSystemVersion(majorVersion: 10, minorVersion: 0, patchVersion: 22631))
    check(win11 == RoomViewOS(family: "windows", version: "10.0.22631", distribution: nil), "Windows build preserved verbatim")
    let winUnknown = RoomLocalOSDetector.fromWindowsVersion(OperatingSystemVersion(majorVersion: 0, minorVersion: 0, patchVersion: 0))
    check(winUnknown == RoomViewOS(family: "windows", version: nil, distribution: nil), "zero Windows version stays nil")

    // 当前宿主实测返回非空合法枚举
    let current = RoomLocalOSDetector.current()
    check(["macOS", "windows", "linux", "unknown"].contains(current.family), "current OS family is a valid contract enum")

    // v1 远端成员即使设备名为 "MacBook Pro" / "Windows 11" / "Ubuntu-DS"，OS 仍保持 unknown
    let trickySnap = MatchRoomSnapshot(
        roomCode: MatchRoomCode("004218")!,
        state: .lobby,
        schedule: MatchRoomSchedule(),
        members: [
            MatchRoomMemberInfo(id: .host, name: "MacBook Pro", station: .red1, isHost: true, isReady: false, editGrants: [], isConnected: true),
            MatchRoomMemberInfo(id: MatchRoomMemberID(rawValue: 2), name: "Windows 11", station: .blue1, isHost: false, isReady: false, editGrants: [], isConnected: true),
            MatchRoomMemberInfo(id: MatchRoomMemberID(rawValue: 3), name: "Ubuntu 24.04", station: .blue2, isHost: false, isReady: false, editGrants: [], isConnected: true),
        ]
    )
    let v1View = RoomStateViewBuilder.buildFromV1(
        roomID: 99,
        roomCode: "004218",
        revision: 3,
        role: "host",
        stage: "hosting",
        link: "idle",
        localMemberID: 1,
        localDeviceID: "7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f31",
        localOS: RoomViewOS(family: "macOS", version: "15.2", distribution: nil),
        snapshot: trickySnap,
        roomUpdatedAtMs: 5000,
        localObservation: RoomLocalObservation(robotCommState: "idle", localEstopLatched: false, updatedAtMs: 5000)
    )
    check(v1View.members[1].device.os == .unknown && v1View.members[1].device.deviceID == nil,
          "never guesses Windows 11 from member name in v1")
    check(v1View.members[2].device.os == .unknown && v1View.members[2].device.deviceID == nil,
          "never guesses Ubuntu from member name in v1")
}

// MARK: 4. 过期证据退化、急停四态与星形拓扑不虚构

private func checkV1ReadyAfterHostLoss() {
    let snapshot = MatchRoomSnapshot(
        roomCode: MatchRoomCode("004218")!, state: .lobby, schedule: MatchRoomSchedule(),
        members: [
            MatchRoomMemberInfo(id: .host, name: "Host", station: .red1, isHost: true, isReady: false, editGrants: [], isConnected: true),
            MatchRoomMemberInfo(id: .init(rawValue: 2), name: "Local", station: .red2, isHost: false, isReady: true, editGrants: [], isConnected: true),
            MatchRoomMemberInfo(id: .init(rawValue: 3), name: "Peer", station: .blue1, isHost: false, isReady: true, editGrants: [], isConnected: true),
        ])
    for (role, stage, link) in [("member", "inRoom", "connected"), ("member", "hostLost", "waiting"),
                                ("member", "rejoining", "connecting"), ("host", "hosting", "idle")] {
        let stale = stage == "hostLost" || stage == "rejoining"
        let view = RoomStateViewBuilder.buildFromV1(
            roomID: 123, roomCode: "004218", revision: 5, role: role, stage: stage, link: link,
            localMemberID: role == "host" ? 1 : 2, localDeviceID: "10000000-0000-4000-8000-000000000001",
            localOS: RoomViewOS(family: "macOS", version: nil, distribution: nil),
            snapshot: snapshot, roomUpdatedAtMs: 5000,
            localObservation: RoomLocalObservation(robotCommState: "idle", localEstopLatched: false, updatedAtMs: nil))
        check(view.stale == stale && view.members.map(\.ready) == [false, !stale, !stale],
              "#629 v1 \(stage) 本机和第三方 Ready 应随房主证据变化，实际 \(view.members.map(\.ready))")
        check(view.members.last?.presence.state == (stale ? "unknown" : "online"),
              "#629 v1 \(stage) 第三方在线状态与房主证据一致")
    }
    check(snapshot.members.map(\.isReady) == [false, true, true], "#629 保留底层快照")
}

private func roomStatusContractUnknownStaleAndEmergencyTests() {
    checkV1ReadyAfterHostLoss()
    // 成员端（localMemberID = 2），房主新鲜度已过期（hostFresh = false）
    let staleInput = RoomV2StateInput(
        roomID: 777,
        roomCode: "009900",
        hostMemberID: 1,
        localMemberID: 2,
        revision: 19,
        updatedAtMs: 20_000,
        hostFresh: false,
        members: [
            RoomV2MemberInput(
                memberID: 1,
                deviceID: "11111111-1111-4111-8111-111111111111",
                displayName: "Host",
                os: RoomViewOS(family: "macOS", version: "15.2", distribution: nil),
                station: .red1,
                ready: true,
                presenceState: .online,
                presenceUpdatedAtMs: 19_000,
                freshHeartbeat: true,
                links: [
                    RoomV2LinkInput(peerMemberID: 2, kind: .ethernet, state: .available),
                    // 自环与不存在的成员号必须被过滤
                    RoomV2LinkInput(peerMemberID: 1, kind: .wifi, state: .available),
                    RoomV2LinkInput(peerMemberID: 99, kind: .bluetooth, state: .available),
                ],
                robot: RoomV2RobotInput(connection: .connected, linkKind: .ethernet, updatedAtMs: 19_000),
                emergency: RoomV2EmergencyInput(state: .latched, originMemberID: 1, incidentSequence: 3, updatedAtMs: 19_500)
            ),
            RoomV2MemberInput(
                memberID: 2,
                deviceID: "22222222-2222-4222-8222-222222222222",
                displayName: "Local Member",
                os: RoomViewOS(family: "linux", version: "24.04", distribution: "ubuntu"),
                station: nil,
                ready: false,
                presenceState: .online,
                links: [
                    RoomV2LinkInput(peerMemberID: 1, kind: .wifi, state: .down),
                ],
                robot: RoomV2RobotInput(connection: .connected, linkKind: .wifi, updatedAtMs: 21_000),
                emergency: nil
            ),
            RoomV2MemberInput(
                memberID: 3,
                deviceID: "33333333-3333-4333-8333-333333333333",
                displayName: "Peer Unknown",
                os: .unknown,
                station: .blue2,
                ready: false,
                presenceState: .online,
                links: [],
                robot: nil,
                emergency: nil
            ),
        ],
        localObservation: RoomLocalObservation(robotCommState: "connected", localEstopLatched: true, updatedAtMs: 21_000)
    )

    let staleView = RoomStateViewBuilder.buildFromV2(staleInput)
    check(staleView.stale == true, "member view marks stale == true when hostFresh == false")

    let host = staleView.members[0]
    let local = staleView.members[1]
    let peer3 = staleView.members[2]

    // 房主过期时远端绝不能继续保持绿色 online / connected
    check(host.presence.state == "unknown" && host.presence.evidence == "staleReport" && host.presence.stale,
          "stale host degrades remote host presence to unknown + staleReport")
    check(peer3.presence.state == "unknown" && peer3.presence.evidence == "staleReport" && peer3.presence.stale,
          "stale host degrades remote peer presence to unknown + staleReport")
    check(host.robot.connection == "unknown" && host.robot.linkKind == "unknown" && host.robot.evidence == "staleReport" && host.robot.stale,
          "stale host degrades remote robot connection to unknown + staleReport")

    // 急停四态区分：
    // 1) 本机已锁存（localDirect）
    check(local.emergency.state == "latched" && local.emergency.evidence == "localDirect" && !local.emergency.stale,
          "local E-Stop stays latched/localDirect even when host is stale")
    check(local.presence.state == "online" && local.presence.evidence == "localDirect" && !local.presence.stale,
          "local presence stays online/localDirect even when host is stale")
    check(local.robot.connection == "connected" && local.robot.evidence == "localDirect" && !local.robot.stale,
          "local robot stays connected/localDirect even when host is stale")

    // 2) 最后已知状态已过期（保留 lastKnownState = latched，state 降为 unknown，绝不写成 notLatched）
    check(host.emergency.state == "unknown" && host.emergency.evidence == "staleReport" && host.emergency.stale,
          "stale remote latched emergency degrades state to unknown + staleReport")
    check(host.emergency.lastKnownState == "latched",
          "stale remote latched emergency preserves lastKnownState == latched without claiming cleared")
    check(host.emergency.originMemberID == 1 && host.emergency.incidentSequence == "3",
          "stale remote emergency retains originMemberID and incidentSequence for audit clarity")

    // 3) 从未获知的远端在过期时无 lastKnownState
    check(peer3.emergency.state == "unknown" && peer3.emergency.evidence == "staleReport" && peer3.emergency.lastKnownState == nil,
          "never-known remote peer stays unknown with nil lastKnownState")

    // 星形拓扑过滤：自环 (1->1) 与不存在的成员 (1->99) 被滤除，只留 1->2
    check(host.roomLinks.count == 1 && host.roomLinks[0].peerMemberID == 2 && host.roomLinks[0].state == "down" && host.roomLinks[0].stale,
          "star links drop self-loops and unknown peer IDs, and mark stale remote links down")
    // 成员 2 与成员 3 之间绝不虚构直连
    check(!local.roomLinks.contains { $0.peerMemberID == 3 } && !peer3.roomLinks.contains { $0.peerMemberID == 2 },
          "star topology never fabricates member-to-member direct links")

    // 新鲜态下的远端未知急停 vs 远端锁存报告
    var freshInput = staleInput
    freshInput.hostFresh = true
    let freshView = RoomStateViewBuilder.buildFromV2(freshInput)
    check(freshView.stale == false, "fresh host view has stale == false")
    check(freshView.members[0].emergency.state == "latched" && freshView.members[0].emergency.evidence == "hostReport" && !freshView.members[0].emergency.stale,
          "fresh remote latched report has state == latched, evidence == hostReport, stale == false")
    check(freshView.members[2].emergency.state == "unknown" && freshView.members[2].emergency.evidence == "unavailable" && !freshView.members[2].emergency.stale,
          "fresh peer without emergency report has state == unknown, evidence == unavailable")
}

// MARK: 5. 真实回环双节点 + C ABI（ds_core_room_view_json）+ 旧消费者兼容

private func roomStatusContractLiveLoopbackAndCABITests() {
    // 空指针返回 NULL
    check(ds_core_room_view_json(nil) == nil, "ds_core_room_view_json(nil) returns NULL")

    let hostDeviceID = "10000000-0000-4000-8000-000000000001"
    let memberDeviceID = "20000000-0000-4000-8000-000000000002"
    let hostOS = RoomViewOS(family: "macOS", version: "15.4", distribution: nil)
    let memberOS = RoomViewOS(family: "linux", version: "24.04", distribution: "ubuntu")

    let hostBridge = CoreBridge(
        room: MatchRoomConfiguration(
            port: 0,
            bind: .loopback,
            timings: MatchRoomTimings(),
            tickInterval: 0.05,
            reconnectInterval: 0.15,
            discoveryTimeout: 1.5,
            random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 0xA11CE)),
            deviceID: hostDeviceID,
            localOS: hostOS
        )
    )
    let memberBridge = CoreBridge(
        room: MatchRoomConfiguration(
            port: 0,
            bind: .loopback,
            timings: MatchRoomTimings(),
            tickInterval: 0.05,
            reconnectInterval: 0.15,
            discoveryTimeout: 1.5,
            random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 0xB0B0B)),
            deviceID: memberDeviceID,
            localOS: memberOS
        )
    )
    defer {
        _ = hostBridge.roomCall("close_room", jsonArguments: "{}")
        _ = memberBridge.roomCall("leave", jsonArguments: "{}")
        hostBridge.stop()
        memberBridge.stop()
    }

    // 通过真实 C ABI 调用 ds_core_room_view_json
    let hostPtr = OpaquePointer(Unmanaged.passUnretained(hostBridge).toOpaque())
    func readCABIView(_ ptr: OpaquePointer) -> [String: Any]? {
        guard let cstr = ds_core_room_view_json(ptr) else { return nil }
        defer { ds_core_free_string(cstr) }
        return decodeJSONObject(String(cString: cstr))
    }

    // 空闲态
    let idleCABI = readCABIView(hostPtr)
    check((idleCABI?["protocol"] as? String) == "none" && (idleCABI?["schemaVersion"] as? Int) == 2,
          "C ABI ds_core_room_view_json reports idle schemaVersion 2 before hosting")

    // 房主建房
    let beforeCreate = Date().timeIntervalSince1970
    let createReplyText = hostBridge.roomCall("host_create", jsonArguments: "{\"hostName\":\"HostMac\",\"loopback\":true,\"port\":0}")
    guard let createReply = decodeJSONObject(createReplyText),
          (createReply["ok"] as? Bool) == true,
          let roomCode = createReply["roomCode"] as? String,
          let roomPort = createReply["roomPort"] as? Int else {
        check(false, "host_create succeeded on loopback ephemeral port")
        return
    }

    // 核对 C ABI、pollJSON 与 room_call("status") 三路返回完全一致
    let cabiAfterCreate = readCABIView(hostPtr)
    let polledAfterCreate = decodeJSONObject(hostBridge.pollJSON())
    let polledRoom = polledAfterCreate?["room"] as? [String: Any]
    let polledView = polledRoom?["view"] as? [String: Any]
    check((cabiAfterCreate?["roomCode"] as? String) == roomCode, "C ABI roomCode matches created room")
    check((cabiAfterCreate?["protocol"] as? String) == "msrm-v1", "live v1 host reports protocol == msrm-v1")
    check((cabiAfterCreate?["source"] as? String) == "v1Bridge", "live v1 host reports source == v1Bridge")
    check((cabiAfterCreate?["roomID"] as? String).flatMap(RoomUInt64Decimal.parse) != nil,
          "live v1 host roomID is valid decimal UInt64 string")
    check((cabiAfterCreate?["revision"] as? String).flatMap(RoomUInt64Decimal.parse) != nil,
          "live v1 host revision is valid decimal UInt64 string")
    check((polledView?["roomID"] as? String) == (cabiAfterCreate?["roomID"] as? String) &&
          (polledView?["revision"] as? String) == (cabiAfterCreate?["revision"] as? String) &&
          (polledView?["updatedAtMs"] as? String) == (cabiAfterCreate?["updatedAtMs"] as? String),
          "pollJSON room.view matches ds_core_room_view_json without ticking updatedAtMs on read")

    // 核对本机机器人连接状态与本机急停锁存实时投影
    hostBridge.handleClientEvent(.commState(.connected(host: "127.0.0.1")))
    let connectedView = readCABIView(hostPtr)
    let hostSelfConnected = (connectedView?["members"] as? [[String: Any]])?.first
    let hostRobot = hostSelfConnected?["robot"] as? [String: Any]
    let hostEmergency = hostSelfConnected?["emergency"] as? [String: Any]
    let afterConnect = Date().timeIntervalSince1970
    let presence = hostSelfConnected?["presence"] as? [String: Any]
    for (field, value) in [("room", cabiAfterCreate), ("presence", presence), ("robot", hostRobot), ("emergency", hostEmergency)] {
        let raw = value?["updatedAtMs"] as? String
        let millis = raw.flatMap(UInt64.init)
        check(millis.map { Double($0) >= beforeCreate * 1000 - 1 && Double($0) <= afterConnect * 1000 + 1 } == true,
              "#628 C ABI \(field) 应输出 Unix 毫秒，实际 \(raw ?? "nil")")
    }
    check((hostRobot?["connection"] as? String) == "connected" && (hostRobot?["linkKind"] as? String) == "unknown" &&
          (hostRobot?["evidence"] as? String) == "localDirect",
          "local robot connected reflects real DSClient commState while keeping unknown physical medium honest")
    check((hostEmergency?["state"] as? String) == "notLatched" && (hostEmergency?["evidence"] as? String) == "localDirect",
          "local emergency starts notLatched/localDirect")

    hostBridge.triggerEstop()
    let estopView = readCABIView(hostPtr)
    let hostSelfEstop = (estopView?["members"] as? [[String: Any]])?.first
    let estopDict = hostSelfEstop?["emergency"] as? [String: Any]
    check((estopDict?["state"] as? String) == "latched" && (estopDict?["evidence"] as? String) == "localDirect" &&
          (estopDict?["originMemberID"] as? Int) == 1,
          "local E-Stop trigger immediately projects latched/localDirect into room.view")
    hostBridge.clearEstop()
    let clearedView = readCABIView(hostPtr)
    let clearedEmergency = ((clearedView?["members"] as? [[String: Any]])?.first)?["emergency"] as? [String: Any]
    check((clearedEmergency?["state"] as? String) == "notLatched", "local E-Stop clear projects back to notLatched")

    // 成员直连入房
    let joinArgs = "{\"roomCode\":\"\(roomCode)\",\"name\":\"MemberWin11\",\"hostAddress\":\"127.0.0.1\",\"port\":\(roomPort),\"loopback\":true}"
    let joinReply = decodeJSONObject(memberBridge.roomCall("join", jsonArguments: joinArgs))
    check((joinReply?["ok"] as? Bool) == true, "member joins loopback host")

    let deadline = Date().addingTimeInterval(5)
    var joinedSynced = false
    while Date() < deadline {
        if let mView = decodeJSONObject(memberBridge.roomViewJSON()),
           let members = mView["members"] as? [[String: Any]],
           members.count == 2,
           (mView["localMemberID"] as? Int) == 2 {
            joinedSynced = true
            break
        }
        Thread.sleep(forTimeInterval: 0.02)
    }
    check(joinedSynced, "member room.view syncs 2-member v1 room")

    if let mView = decodeJSONObject(memberBridge.roomViewJSON()),
       let members = mView["members"] as? [[String: Any]],
       members.count == 2 {
        let remoteHost = members[0]
        let localMember = members[1]
        let remoteDevice = remoteHost["device"] as? [String: Any]
        let localDevice = localMember["device"] as? [String: Any]
        check(remoteDevice?["deviceID"] is NSNull, "v1 remote host deviceID stays null (never fabricated)")
        check(((remoteDevice?["os"] as? [String: Any])?["family"] as? String) == "unknown",
              "v1 remote host OS stays unknown (never guessed)")
        check((localDevice?["deviceID"] as? String) == memberDeviceID, "member local deviceID matches configured UUID")
        check(((localDevice?["os"] as? [String: Any])?["distribution"] as? String) == "ubuntu",
              "member local OS reflects real/configured OS")
        check(((remoteHost["robot"] as? [String: Any])?["connection"] as? String) == "unknown" &&
              ((remoteHost["robot"] as? [String: Any])?["evidence"] as? String) == "unavailable",
              "v1 remote host robot connection stays unknown/unavailable even while room is online")
        check(((remoteHost["emergency"] as? [String: Any])?["state"] as? String) == "unknown",
              "v1 remote host emergency stays unknown")
        let memberLinks = localMember["roomLinks"] as? [[String: Any]]
        check(memberLinks?.count == 1 && (memberLinks?[0]["peerMemberID"] as? Int) == 1 &&
              (memberLinks?[0]["kind"] as? String) == "lan" && (memberLinks?[0]["state"] as? String) == "available",
              "v1 member reports honest single lan link to host")
    }

    // v1 房间不支持 station = null（未分配），必须保持 v1 站位规则返回 invalidStation
    let unassignV1 = decodeJSONObject(hostBridge.roomCall("assign_station", jsonArguments: "{\"memberID\":2,\"station\":null}"))
    check((unassignV1?["ok"] as? Bool) == false && (unassignV1?["code"] as? String) == "invalidStation",
          "v1 room rejects station: null with invalidStation instead of applying v2 rules to v1")

    // 房主失联（hostLost）→ 成员端远端状态立即降为 unknown + staleReport
    memberBridge.handleRoomOutputsForTest([.local(.hostLost)])
    if let staleMemberView = decodeJSONObject(memberBridge.roomViewJSON()),
       let members = staleMemberView["members"] as? [[String: Any]],
       members.count == 2 {
        // 注：真实 hostLost 路径下 client.stage 由传输层切到 hostLost；这里再验证纯构造器在 stage == hostLost 下的降级
        let syntheticSnap = MatchRoomSnapshot(
            roomCode: MatchRoomCode(roomCode)!,
            state: .lobby,
            schedule: MatchRoomSchedule(),
            members: [
                MatchRoomMemberInfo(id: .host, name: "HostMac", station: .red1, isHost: true, isReady: false, editGrants: [], isConnected: true),
                MatchRoomMemberInfo(id: MatchRoomMemberID(rawValue: 2), name: "MemberWin11", station: .red2, isHost: false, isReady: false, editGrants: [], isConnected: true),
            ]
        )
        let degraded = RoomStateViewBuilder.buildFromV1(
            roomID: 123,
            roomCode: roomCode,
            revision: 5,
            role: "member",
            stage: "hostLost",
            link: "waiting",
            localMemberID: 2,
            localDeviceID: memberDeviceID,
            localOS: memberOS,
            snapshot: syntheticSnap,
            roomUpdatedAtMs: 9000,
            localObservation: RoomLocalObservation(robotCommState: "idle", localEstopLatched: false, updatedAtMs: 9000)
        )
        check(degraded.stale == true, "v1 hostLost marks view stale == true")
        check(degraded.members[0].presence.state == "unknown" && degraded.members[0].presence.evidence == "staleReport" && degraded.members[0].presence.stale,
              "v1 hostLost degrades remote host presence to unknown/staleReport (never stays green online)")
        check(degraded.members[1].presence.state == "online" && degraded.members[1].presence.evidence == "localDirect",
              "v1 hostLost keeps local member presence online/localDirect")
        check(degraded.members[1].roomLinks.first?.state == "down",
              "v1 hostLost marks member-to-host lan link down")
    }
}

// MARK: 6. 静态安全守卫

private func roomStatusContractSafetyGuardsTests() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let contractPath = root.appendingPathComponent("Sources/DSCoreFFI/RoomStatusContract.swift")
    guard let source = try? String(contentsOf: contractPath, encoding: .utf8) else {
        check(false, "RoomStatusContract.swift is readable")
        return
    }
    let codeLines = source
        .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        .map { line -> String in
            let s = String(line)
            return s.range(of: "//").map { String(s[..<$0.lowerBound]) } ?? s
        }
        .joined(separator: "\n")

    for line in source.split(whereSeparator: \.isNewline) where line.hasPrefix("import ") {
        check(["import Foundation", "import DSCore"].contains(String(line)),
              "RoomStatusContract.swift only imports Foundation and DSCore (found \(line))")
    }
    for forbidden in ["resetEmergency", "clearEmergency", "setEnabled", "forceEnable", "triggerEstop", "clearEstop",
                      "DSClient", "SafetyGate", "ControlWord", "RadioProbe", "import AppKit", "import SwiftUI"] {
        check(!codeLines.contains(forbidden),
              "RoomStatusContract.swift must never contain forbidden control/UI symbol `\(forbidden)`")
    }
}

func runAllRoomStatusContractTests() {
    runTest("roomStatusContractGoldenSamples", roomStatusContractGoldenSamplesTests)
    runTest("roomStatusContractJSIntegerSafety", roomStatusContractJSIntegerSafetyTests)
    runTest("roomStatusContractOSAndDeviceIdentity", roomStatusContractOSAndDeviceIdentityTests)
    runTest("roomStatusContractUnknownStaleAndEmergency", roomStatusContractUnknownStaleAndEmergencyTests)
    runTest("roomStatusContractLiveLoopbackAndCABI", roomStatusContractLiveLoopbackAndCABITests)
    runTest("roomStatusContractSafetyGuards", roomStatusContractSafetyGuardsTests)
    // ADR-0031 P5：生产 P2 汇聚器真实状态 → P5 只读投影（RoomV2ProjectionTests.swift）
    runTest("roomStatusContractP2ProjectionTopology", roomStatusContractP2ProjectionTopologyTests)
    runTest("roomStatusContractP2ProjectionStationsReady", roomStatusContractP2ProjectionStationsReadyTests)
    runTest("roomStatusContractP2ProjectionLinks", roomStatusContractP2ProjectionLinksTests)
    runTest("roomStatusContractP2ProjectionConflict", roomStatusContractP2ProjectionConflictTests)
    runTest("roomStatusContractP2ProjectionHostLoss", roomStatusContractP2ProjectionHostLossTests)
    runTest("roomStatusContractP2ProjectionRobot", roomStatusContractP2ProjectionRobotTests)
    runTest("roomStatusContractP2ProjectionEmergency", roomStatusContractP2ProjectionEmergencyTests)
    runTest("roomStatusContractP2ProjectionBoundary", roomStatusContractP2ProjectionBoundaryTests)
    runTest("roomStatusContractP2ProjectionReadOnly", roomStatusContractP2ProjectionReadOnlyTests)
    runTest("roomStatusContractP2ProjectionGuard", roomStatusContractP2ProjectionGuardTests)
    runTest("roomStatusContractV1CompatGuard", roomStatusContractV1CompatGuardTests)
    // #611：房主证据失效后不把旧 Ready 输出为当前 Ready（投影层 + 契约层兜底）
    runTest("roomStatusContractP2ProjectionHostLossReady", roomStatusContractP2ProjectionHostLossReadyTests)
    runTest("roomStatusContractV2HostLostReadyInvariant", roomStatusContractV2HostLostReadyInvariantTests)
}
