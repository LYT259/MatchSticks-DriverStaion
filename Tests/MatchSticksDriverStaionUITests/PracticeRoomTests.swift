import AppKit
import SwiftUI
import DSCore

// MARK: 联机练习房间真实接入、状态契约与拓扑布局测试（ADR-0031 P6 / 红皮书 §2.5）
//
// 覆盖：
// 1. 隔离模拟预览模式（未分配圆圈、站位分配/取消同步撤销 Ready、1-6 台、7 组预设含四态急停、零网络调用）
// 2. 真实 DSCore 局域网双实例回环（建房、UDP 发现、入房、v1 站位分配、编辑授权、时长修改、本机机器人/急停观测、踢人/关房）
// 3. ADR-0031 v2 JSON 状态契约适配器（UInt64 大整数字符串保真、OS 不猜测、未分配与取消站位、星形不伪造、过期降级未知、四态急停）
// 4. 几何零遮挡与入口响应列布局

@MainActor
func practiceRoomTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    runV1ReadyTests(check)
    runPreviewModeTests(check)
    runV2ContractAdapterTests(check)
    runV2StaleMultiLinkAndOriginParityTests(check)
    runV2BilingualAndRenderTests(check)
    runLiveLoopbackTransportTests(check)
    runGeometryAndResponsiveLayoutTests(check)
}

@MainActor
private func runV1ReadyTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let snapshot = MatchRoomSnapshot(
        roomCode: MatchRoomCode("004218")!, state: .lobby, schedule: MatchRoomSchedule(),
        members: [
            MatchRoomMemberInfo(id: .host, name: "Host", station: .red1, isHost: true, isReady: false, editGrants: [], isConnected: true),
            MatchRoomMemberInfo(id: .init(rawValue: 2), name: "Local", station: .red2, isHost: false, isReady: true, editGrants: [], isConnected: true),
            MatchRoomMemberInfo(id: .init(rawValue: 3), name: "Peer", station: .blue1, isHost: false, isReady: true, editGrants: [], isConnected: true),
        ])
    for stale in [false, true] {
        let topology = RoomTopologyLiveAdapter.buildFromV1(
            snapshot: snapshot, roomID: nil, revision: 5, localMemberID: .init(rawValue: 2),
            viewerIsHost: false, isStale: stale, canAssignStations: false, canKickMembers: false,
            localDeviceID: nil, localOSVersion: "15", localObservation: .init(), updatedAtMs: nil)
        check(topology.members.map(\.isReady) == [false, !stale, !stale],
              "#629 v1 stale=\(stale) 同时处理本机和第三方 Ready")
        check(topology.members.map(\.presenceState) == (stale ? [.unknown, .online, .unknown] : [.online, .online, .online]),
              "#629 v1 stale=\(stale) 本机在线，失联时远端未知")
    }
    check(snapshot.members.map(\.isReady) == [false, true, true], "#629 不改写旧快照")

    // #709：同网卡多 IPv4 别名（重复 interfaceIndex）不得在启动枚举时因 Dictionary(uniqueKeysWithValues:) 崩溃，
    // 且每个地址具有唯一 id 与各自真实的定向广播地址。
    let multiIPCandidates: [DirectInterface.Candidate] = [
        DirectInterface.Candidate(
            name: "en0", index: 7,
            address: (10 << 24) | (12 << 16) | (34 << 8) | 5,
            netmask: 0xFF00_0000, isUp: true, isLoopback: false
        ),
        DirectInterface.Candidate(
            name: "en0", index: 7,
            address: (192 << 24) | (168 << 16) | (1 << 8) | 50,
            netmask: 0xFFFF_FF00, isUp: true, isLoopback: false
        ),
    ]
    let options = PracticeRoomState.interfaceOptions(from: multiIPCandidates)
    check(options.count == 2, "#709 同网卡双 IPv4 别名正常返回 2 项不崩溃（实得 \(options.count)）")
    check(Set(options.map(\.id)).count == 2 && options.map(\.id) == ["7:10.12.34.5", "7:192.168.1.50"],
          "#709 同网卡双 IPv4 别名具有唯一 ForEach id（实得 \(options.map(\.id))）")
    check(options.map(\.broadcast) == ["10.255.255.255", "192.168.1.255"],
          "#709 同网卡双 IPv4 别名各自保留真实定向广播地址（实得 \(options.map(\.broadcast))）")

    // #709：applyLiveSnapshot 在非 lobby 阶段（armed / running / finished）必须把 canKickMembers 置为 false
    let liveKickRoom = PracticeRoomState(previewMode: false, bindingOverride: .loopback, port: 0)
    defer { liveKickRoom.shutdown() }
    let match = MatchRoomMatch(
        id: MatchRoomMatchID(rawValue: 1),
        startAtMs: 1_000,
        participants: [MatchRoomParticipant(id: .host, name: "Host", station: .red1)]
    )
    let lobbySnap = MatchRoomSnapshot(
        roomCode: MatchRoomCode("004218")!, state: .lobby, schedule: MatchRoomSchedule(),
        members: snapshot.members
    )
    liveKickRoom.applyLiveSnapshotForTest(lobbySnap, revision: 1, viewerIsHost: true, isStale: false)
    check(liveKickRoom.topologySnapshot.canKickMembers == true,
          "#709 live 房主在 lobby 且未过期时允许踢人")
    for (label, state): (String, MatchRoomRoomState) in [
        ("armed", .armed(match)),
        ("running", .running(match)),
        ("finished", .finished(match, endReason: .completed)),
    ] {
        let nonLobbySnap = MatchRoomSnapshot(
            roomCode: MatchRoomCode("004218")!, state: state, schedule: MatchRoomSchedule(),
            members: snapshot.members
        )
        liveKickRoom.applyLiveSnapshotForTest(nonLobbySnap, revision: 2, viewerIsHost: true, isStale: false)
        check(liveKickRoom.topologySnapshot.canKickMembers == false,
              "#709 live 房主在 \(label) 阶段 canKickMembers 必须为 false")
    }
}

@MainActor
private func runPreviewModeTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let room = PracticeRoomState(previewMode: true)
    check(room.isPreviewMode, "preview mode initializer enters isolated preview mode")
    check(PracticeRoomPhase.allCases.map(\.rawValue) == ["auto", "transition", "teleop"],
          "room phases keep Auto, Transition, Teleop order")
    check(PracticeRoomPhase.allCases.allSatisfy { $0.id == $0 },
          "room phases identify themselves")
    check(room.stage == .entry, "room starts at entry")
    check(room.codeInput.isEmpty && room.roomCode.isEmpty,
          "entry starts with no code input or room code")
    check(!room.isHost && room.localMemberID == nil && room.members.isEmpty,
          "entry has no host, local member, or members")
    check(!room.canJoin && !room.isInRoom && room.localMember == nil,
          "entry cannot join and is not in a room")
    check(room.duration(for: .auto) == 15 && room.duration(for: .transition) == 3 &&
          room.duration(for: .teleop) == 135,
          "default room durations are Auto 15, Transition 3, Teleop 135")
    check(room.permissionMemberID == "ds-a", "permission editor starts on DS A")
    check(room.currentPhase == .auto && room.participantIDs.isEmpty && room.remainingSeconds == 0,
          "entry has no running phase or participants")

    // Room code sanitization & leading zero preservation
    room.updateCodeInput("02a6-45 199")
    check(room.codeInput == "026451", "code input keeps the leading zero, drops non-digits, and caps at six")
    room.updateCodeInput("12345678")
    check(room.codeInput == "123456", "code input keeps only the first six digits")
    check(room.canJoin, "six digits can join in preview mode")
    room.updateCodeInput("02645")
    check(!room.canJoin, "five digits cannot join")
    room.updateCodeInput("abcdef")
    check(room.codeInput.isEmpty && !room.canJoin, "letters never become a room code")
    room.joinRoom()
    check(room.stage == .entry && room.roomCode.isEmpty, "invalid join is ignored")

    // Member joins preview room: unassigned initial state (host NOT defaulted to Red 1)
    room.updateCodeInput("004207")
    room.joinRoom()
    check(room.stage == .lobby && room.roomCode == "004207" && room.isInRoom,
          "valid join keeps the user's six-digit code and enters the lobby")
    check(!room.isHost && room.localMemberID == "ds-b" && room.localMember?.name == "DS B",
          "joined member is DS B, not the host")
    check(room.members.map(\.id) == ["ds-h", "ds-a", "ds-b", "ds-c", "ds-d", "ds-e"],
          "joined preview room carries 6 simulated devices")
    check(room.members.allSatisfy { $0.station == nil },
          "joining starts all members unassigned (host is NOT defaulted to Red 1)")
    check(room.members.allSatisfy(\.isSimulated),
          "SwiftUI preview computers are explicitly flagged as simulated")
    let platforms = Set(room.members.map(\.platform))
    check(platforms.isSuperset(of: [.macOS, .windows10, .windows11, .ubuntu]),
          "preview members distinguish macOS, Windows 10, Windows 11, and Ubuntu")
    check(room.members.contains { $0.roomConnected && $0.robotState == .disconnected },
          "room online is decoupled from robot connected")
    check(room.members.first?.isHost == true && room.localMember?.isHost == false,
          "only DS H is flagged as host")
    check(room.readyParticipants.map(\.id) == ["ds-a", "ds-c"],
          "ready participants are computed in member order")
    check(!room.canStart, "a joined member cannot start the match")
    room.startMatch()
    check(room.stage == .lobby && room.participantIDs.isEmpty,
          "a joined member cannot start the match directly")
    room.simulateHostStart()
    check(room.stage == .lobby && room.participantIDs.isEmpty,
          "a joined member must be ready before the demo host start")
    check(room.members.first?.isReady == false,
          "an unready joined member cannot mark the remote host ready")

    // Edit permissions & read-only enforcement for member
    check(room.editPermissions["ds-a"] == [.auto], "DS A may edit Auto only")
    check(room.editPermissions["ds-b"] == [.transition], "DS B may edit Transition only")
    check(room.editPermissions["ds-c"] == [], "DS C has no edit permission")
    check(!room.canEdit(phase: .auto), "local DS B may not edit Auto")
    check(room.canEdit(phase: .transition), "local DS B may edit Transition")
    room.setDuration(20, for: .auto)
    check(room.duration(for: .auto) == 15, "unauthorized duration edit is ignored")
    room.setDuration(10, for: .transition)
    check(room.duration(for: .transition) == 10, "authorized duration edit applies")
    room.setDuration(0, for: .transition)
    check(room.duration(for: .transition) == 10, "zero seconds is rejected")
    room.setDuration(1000, for: .transition)
    check(room.duration(for: .transition) == 10, "more than 999 seconds is rejected")
    room.setDuration(999, for: .transition)
    check(room.duration(for: .transition) == 999, "999 seconds is accepted")

    // Member cannot assign, unassign, kick, or grant permissions
    room.assign(memberID: "ds-b", station: .red3)
    check(room.members.first { $0.id == "ds-b" }?.station == nil,
          "a joined member cannot assign stations")
    room.kickMember(memberID: "ds-c")
    check(room.members.count == 6, "a joined member cannot remove members")
    room.setPermission(true, memberID: "ds-b", phase: .auto)
    check(room.editPermissions["ds-b"] == [.transition],
          "a joined member cannot grant permissions")
    room.selectPermissionMember(memberID: "ds-c")
    check(room.permissionMemberID == "ds-a",
          "a joined member cannot change the permission editor subject")

    // Demo match lifecycle as member
    room.toggleLocalReady()
    check(room.localMember?.isReady == true, "lobby allows the local member to become ready")
    check(!room.canStart, "a ready joined member still cannot start the match")
    room.simulateHostStart()
    check(room.stage == .running && room.currentPhase == .auto,
          "demo host start enters Auto for a ready joined member")
    check(room.participantIDs == ["ds-h", "ds-a", "ds-b", "ds-c"],
          "demo host start snapshots the host and every ready member")
    check(room.remainingSeconds == 15, "remaining seconds follows the current phase duration")
    room.advanceDemo()
    check(room.currentPhase == .transition && room.remainingSeconds == 999,
          "advance moves Auto to Transition and keeps the phase duration")
    room.advanceDemo()
    check(room.currentPhase == .teleop && room.remainingSeconds == 135,
          "advance moves Transition to Teleop")
    room.toggleLocalReady()
    check(room.localMember?.isReady == true, "ready is read-only outside the lobby")
    room.setDuration(30, for: .transition)
    check(room.duration(for: .transition) == 999,
          "an authorized duration is still read-only outside the lobby")
    room.advanceDemo()
    check(room.stage == .finished && room.remainingSeconds == 0,
          "advance moves Teleop to finished with no remaining time")
    room.returnToLobby()
    check(room.stage == .lobby && room.participantIDs.isEmpty && room.currentPhase == .auto,
          "return to lobby clears the participant snapshot and resets Auto")
    check(room.members.allSatisfy { !$0.isReady },
          "return to lobby clears every member's ready flag")
    check(room.roomCode == "004207", "return to lobby keeps the room code")
    check(room.members.allSatisfy { $0.station == nil },
          "return to lobby preserves unassigned state")

    room.leaveRoom()
    check(room.stage == .entry && room.codeInput.isEmpty && room.roomCode.isEmpty,
          "leave returns to entry and clears both codes")
    check(!room.isHost && room.localMemberID == nil && room.members.isEmpty && room.peerLinks.isEmpty,
          "leave clears host, local member, members, and peer links")

    // Host creates preview room: host starts UNASSIGNED (NOT Red 1), station change clears Ready
    let host = PracticeRoomState(previewMode: true)
    host.updateCodeInput("987654")
    host.createRoom()
    check(host.codeInput.isEmpty, "creating a room clears the typed code input")
    check(host.roomCode == "026451", "creating a room generates the demo room code")
    check(host.stage == .lobby && host.isHost && host.localMemberID == "ds-h",
          "creating a room makes DS H the local host")
    check(host.localMember?.isHost == true && host.localMember?.station == nil &&
          host.localMember?.isReady == false,
          "host starts unassigned (NOT Red 1) and not ready yet")
    check(!host.canStart, "host must be ready before starting")
    check(host.canEdit(phase: .auto) && host.canEdit(phase: .transition) &&
          host.canEdit(phase: .teleop),
          "host may edit every phase")

    // Permission editor checks
    host.selectPermissionMember(memberID: "ds-c")
    check(host.permissionMemberID == "ds-c", "host chooses the permission subject")
    host.setPermission(true, memberID: "ds-c", phase: .teleop)
    check(host.editPermissions["ds-c"] == [.teleop], "host grants one phase permission")
    host.setPermission(false, memberID: "ds-c", phase: .teleop)
    check(host.editPermissions["ds-c"] == [], "host revokes one phase permission")
    host.selectPermissionMember(memberID: "nobody")
    check(host.permissionMemberID == "ds-c", "unknown permission subjects are ignored")
    host.selectPermissionMember(memberID: "ds-h")
    check(host.permissionMemberID == "ds-c", "the host cannot select itself as permission subject")
    host.setPermission(true, memberID: "ds-h", phase: .auto)
    check(host.editPermissions["ds-h"] == [], "the host cannot grant itself phase permissions")

    // Station assignment, uniqueness, Ready withdrawal, reassignment, and unassignment
    check(host.members.first { $0.id == "ds-a" }?.isReady == true, "DS A starts ready in preview")
    host.assign(memberID: "ds-h", station: .red1)
    host.assign(memberID: "ds-a", station: .blue1)
    check(host.members.first { $0.id == "ds-a" }?.isReady == false,
          "station change synchronously clears Ready (ADR-0031)")
    host.assign(memberID: "ds-b", station: .red2)
    host.assign(memberID: "ds-c", station: .blue2)
    check(host.stationOwner(for: .red1)?.id == "ds-h", "station owner is reported")
    check(host.stationOwner(for: .red1, excluding: "ds-h") == nil, "station owner supports excluding self")
    host.assign(memberID: "ds-c", station: .red2)
    check(host.members.first { $0.id == "ds-c" }?.station == .blue2,
          "a station occupied by another member cannot be assigned")
    host.assign(memberID: "ds-c", station: .red3)
    check(host.members.first { $0.id == "ds-c" }?.station == .red3,
          "host assigns a free station")
    host.unassign(memberID: "ds-b")
    check(host.members.first { $0.id == "ds-b" }?.station == nil,
          "host can unassign a member back to the dashed circle")
    host.assign(memberID: "ds-d", station: .red2)
    check(host.members.first { $0.id == "ds-d" }?.station == .red2,
          "vacated station can be assigned to another computer")
    let assignedOnly = host.members.compactMap(\.station)
    check(Set(assignedOnly).count == assignedOnly.count, "station assignments stay unique")

    // Kick member checks (host cannot kick self)
    host.kickMember(memberID: "ds-h")
    check(host.members.contains { $0.id == "ds-h" }, "host cannot kick itself")
    host.kickMember(memberID: "ds-e")
    check(!host.members.contains { $0.id == "ds-e" }, "host removes a non-host member")
    check(!host.peerLinks.contains { $0.fromID == "ds-e" || $0.toID == "ds-e" },
          "removing a member cleans up its peer links")

    // Simulated robot cycling & peer transport toggling (1/2/3-way & drop)
    let beforeRobot = host.members.first { $0.id == "ds-a" }?.robotState
    host.cycleSimulatedRobotState(memberID: "ds-a")
    let afterRobot = host.members.first { $0.id == "ds-a" }?.robotState
    check(beforeRobot != afterRobot || host.members.first { $0.id == "ds-a" }?.robotMedium == .wifi,
          "cycling simulated robot state advances robot state/medium")
    host.toggleSimulatedPeerTransport(linkID: "ds-h-ds-a", kind: .ethernet)
    check(host.peerLinks.first { $0.id == "ds-h-ds-a" }?.transports.first { $0.kind == .ethernet }?.status == .interrupted,
          "toggling connected Ethernet marks it interrupted while Wi-Fi/Bluetooth stay active")
    host.toggleSimulatedPeerTransport(linkID: "ds-h-ds-a", kind: .ethernet)
    check(host.peerLinks.first { $0.id == "ds-h-ds-a" }?.transports.contains { $0.kind == .ethernet } == false,
          "toggling interrupted Ethernet removes it cleanly while remaining transports continue")

    // Match start & read-only enforcement
    host.setDuration(20, for: .auto)
    check(host.duration(for: .auto) == 20, "host edits any phase duration")
    host.toggleLocalReady()
    check(host.canStart, "host is ready and may start")
    host.startMatch()
    check(host.stage == .running && host.currentPhase == .auto, "start enters running Auto")
    let runningStationC = host.members.first { $0.id == "ds-c" }?.station
    host.assign(memberID: "ds-c", station: .blue3)
    host.unassign(memberID: "ds-c")
    host.kickMember(memberID: "ds-c")
    check(host.members.first { $0.id == "ds-c" }?.station == runningStationC,
          "host room edits and kicks are blocked while running")
    host.finishDemo()
    check(host.stage == .finished && host.remainingSeconds == 0, "finish leaves match finished")
    host.returnToLobby()
    check(host.stage == .lobby && host.members.allSatisfy { !$0.isReady }, "host return clears readiness")
    check(host.members.first { $0.id == "ds-c" }?.station == .red3, "host return preserves station assignments")
}

@MainActor
private func runV2ContractAdapterTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    // 1. OS classification never guesses from device name
    check(RoomComputerPlatform.classify(family: "macOS", version: "26.2", distribution: nil) == .macOS,
          "macOS family classifies as .macOS")
    check(RoomComputerPlatform.classify(family: "windows", version: "10.0.22631", distribution: nil) == .windows11,
          "Windows build >= 22000 classifies as .windows11")
    check(RoomComputerPlatform.classify(family: "windows", version: "10.0.19045", distribution: nil) == .windows10,
          "Windows build 10240..21999 classifies as .windows10")
    check(RoomComputerPlatform.classify(family: "windows", version: nil, distribution: nil) == .windowsOther,
          "Windows without build classifies as .windowsOther (never guesses 10/11)")
    check(RoomComputerPlatform.classify(family: "linux", version: "24.04", distribution: "ubuntu") == .ubuntu,
          "Linux with ubuntu distro classifies as .ubuntu")
    check(RoomComputerPlatform.classify(family: "linux", version: "42", distribution: "fedora") == .linuxOther,
          "Non-Ubuntu Linux classifies as .linuxOther")
    check(RoomComputerPlatform.classify(family: "unknown", version: nil, distribution: nil) == .unknown,
          "Unknown OS remains .unknown")

    // 2. UInt64 decimal validation & UUID normalization
    check(RoomTopologyLiveAdapter.isValidUInt64Decimal("18446744073709551615"), "UInt64 max accepted")
    check(!RoomTopologyLiveAdapter.isValidUInt64Decimal("18446744073709551616"), "UInt64 overflow rejected")
    check(!RoomTopologyLiveAdapter.isValidUInt64Decimal("01"), "leading-zero decimal rejected")
    check(RoomLocalDeviceIdentityStore.normalizeUUID("11111111-2222-4333-8444-555555555551") != nil, "valid UUID accepted")
    check(RoomLocalDeviceIdentityStore.normalizeUUID("aa:bb:cc:dd:ee:ff") == nil, "MAC rejected as deviceID")

    // 3. Golden ADR-0031 v2 JSON contract parsing
    let goldenJSON = """
    {
      "schemaVersion": 2,
      "protocol": "msrm-v2",
      "roomID": "18446744073709551614",
      "roomCode": "004218",
      "revision": "90071992547409999",
      "localMemberID": 1,
      "source": "v2Authority",
      "updatedAtMs": "1797240005000",
      "stale": false,
      "members": [
        {
          "memberID": 1,
          "isHost": true,
          "device": {
            "deviceID": "11111111-2222-4333-8444-555555555551",
            "displayName": "Win11-FakeName",
            "os": { "family": "unknown", "version": null, "distribution": null }
          },
          "station": null,
          "ready": false,
          "presence": { "state": "online", "evidence": "localDirect", "updatedAtMs": "1797240005000", "stale": false },
          "roomLinks": [
            { "peerMemberID": 2, "kind": "ethernet", "state": "available", "updatedAtMs": "1797240005000", "stale": false },
            { "peerMemberID": 2, "kind": "wifi", "state": "available", "updatedAtMs": "1797240005000", "stale": false },
            { "peerMemberID": 3, "kind": "wifi", "state": "connecting", "updatedAtMs": "1797240005000", "stale": false }
          ],
          "robot": { "connection": "connected", "linkKind": "ethernet", "evidence": "localDirect", "updatedAtMs": "1797240005000", "stale": false },
          "emergency": { "state": "latched", "originMemberID": 1, "incidentSequence": "18446744073709551610", "evidence": "localDirect", "updatedAtMs": "1797240005000", "stale": false, "lastKnownState": "latched" }
        },
        {
          "memberID": 2,
          "isHost": false,
          "device": {
            "deviceID": "11111111-2222-4333-8444-555555555552",
            "displayName": "Peer-A",
            "os": { "family": "windows", "version": "10.0.22631", "distribution": null }
          },
          "station": 3,
          "ready": true,
          "presence": { "state": "online", "evidence": "hostReport", "updatedAtMs": "1797240005000", "stale": false },
          "roomLinks": [
            { "peerMemberID": 1, "kind": "ethernet", "state": "available", "updatedAtMs": "1797240005000", "stale": false },
            { "peerMemberID": 1, "kind": "wifi", "state": "available", "updatedAtMs": "1797240005000", "stale": false }
          ],
          "robot": { "connection": "connected", "linkKind": "wifi", "evidence": "hostReport", "updatedAtMs": "1797240005000", "stale": false },
          "emergency": { "state": "latched", "originMemberID": 2, "incidentSequence": "18446744073709551611", "evidence": "hostReport", "updatedAtMs": "1797240005000", "stale": false, "lastKnownState": "latched" }
        },
        {
          "memberID": 3,
          "isHost": false,
          "device": {
            "deviceID": null,
            "displayName": "Peer-B",
            "os": { "family": "linux", "version": "24.04", "distribution": "ubuntu" }
          },
          "station": 1,
          "ready": false,
          "presence": { "state": "online", "evidence": "hostReport", "updatedAtMs": "1797240001000", "stale": true },
          "roomLinks": [
            { "peerMemberID": 1, "kind": "wifi", "state": "down", "updatedAtMs": "1797240001000", "stale": true }
          ],
          "robot": { "connection": "connected", "linkKind": "ethernet", "evidence": "hostReport", "updatedAtMs": "1797240001000", "stale": true },
          "emergency": { "state": "latched", "originMemberID": null, "incidentSequence": null, "evidence": "hostReport", "updatedAtMs": "1797240001000", "stale": true, "lastKnownState": "latched" }
        }
      ]
    }
    """
    let obs = PracticeRoomLocalObservation(teamNumber: 1234, commState: .connected(host: "10.12.34.2"), estopEngaged: true, canEnable: false)
    let snap = RoomTopologyLiveAdapter.buildFromV2JSON(
        Data(goldenJSON.utf8),
        localObservation: obs,
        viewerIsHost: true,
        canAssignStations: true,
        canKickMembers: true
    )
    check(snap != nil, "valid ADR-0031 v2 JSON decodes cleanly")
    if let snap {
        check(!snap.isSimulatedPreview, "v2 live adapter snapshot is NOT simulated")
        check(snap.protocolKind == .msrmV2 && snap.canUnassignStations, "v2 host enables station unassign")
        check(snap.roomID == "18446744073709551614" && snap.revision == "90071992547409999",
              "UInt64 decimal strings preserved beyond JS MAX_SAFE_INTEGER")
        check(snap.peerLinks.map(\.id) == ["1-2", "1-3"],
              "star topology never fabricates direct 2-3 member links")
        check(snap.peerLinks.first { $0.id == "1-2" }?.transports.map(\.kind) == [.ethernet, .wifi],
              "multi-link peer displays established transports side-by-side")
        check(snap.peerLinks.first { $0.id == "1-3" }?.transports.first?.status == .interrupted,
              "conflicting link states resolve conservatively")

        let m1 = snap.members.first { $0.id == "1" }
        let m2 = snap.members.first { $0.id == "2" }
        let m3 = snap.members.first { $0.id == "3" }
        check(m1?.station == nil && m1?.platform == .unknown,
              "host station respects null and never guesses Windows from display name Win11-FakeName")
        check(m1?.emergencyDisplayKind == .localLatched && m1?.emergencyIncidentSequence == "18446744073709551610",
              "local E-Stop classified as localLatched with UInt64 sequence")
        check(m2?.emergencyDisplayKind == .remoteLatched,
              "fresh remote E-Stop report classified as remoteLatched")
        check(m3?.presenceState == .unknown && m3?.roomConnected == false,
              "stale peer degrades presence to unknown (never stays green)")
        check(m3?.robotState == .unknown && m3?.emergencyDisplayKind == .staleExpired && m3?.emergencyLastKnownState == .latched,
              "stale peer degrades robot to unknown and E-Stop to staleExpired while retaining lastKnownState")
    }

    // 旧 v1 桥接器可能在 stale 视图里仍带着本机和第三方的 Ready。
    if var v1 = try? JSONSerialization.jsonObject(with: Data(goldenJSON.utf8)) as? [String: Any],
       var members = v1["members"] as? [[String: Any]], members.count == 3 {
        v1["protocol"] = "msrm-v1"
        v1["source"] = "v1Bridge"
        v1["localMemberID"] = 2
        members[2]["presence"] = members[1]["presence"]
        members[2]["ready"] = true
        v1["members"] = members
        for stale in [false, true] {
            v1["stale"] = stale
            let data = (try? JSONSerialization.data(withJSONObject: v1)) ?? Data()
            let topology = RoomTopologyLiveAdapter.buildFromV2JSON(
                data, localObservation: .init(), viewerIsHost: false, canAssignStations: false, canKickMembers: false)
            check(topology?.members.map(\.isReady) == [false, !stale, !stale],
                  "#629 v1 JSON stale=\(stale) 本机与远端 Ready 一致")
        }
    } else {
        check(false, "#629 无法准备旧 v1 视图")
    }

    // 4. #611：房主证据失效的 v2 视图（成员 3 视角，stale = true）。下面这段 JSON 与
    //    Tests/DSCoreTests/RoomV2ProjectionTests.swift 的 RoomV2HostLostReadyGolden、
    //    app/web/tests/practice-room.test.mjs 的 #611 用例逐字相同，都是 buildFromV2 在 hostFresh = false 时的输出。
    //    SwiftUI 适配器直接读 members[].ready：不得显示任何 Ready（含本机与来自房主的第三方成员）。
    let hostLostViewJSON = "{\"localMemberID\":3,\"members\":[{\"device\":{\"deviceID\":\"11111111-1111-4111-8111-111111111111\",\"displayName\":\"Host\",\"os\":{\"distribution\":null,\"family\":\"macOS\",\"version\":\"15.2\"}},\"emergency\":{\"evidence\":\"staleReport\",\"incidentSequence\":null,\"lastKnownState\":null,\"originMemberID\":null,\"stale\":true,\"state\":\"unknown\",\"updatedAtMs\":\"20000\"},\"isHost\":true,\"memberID\":1,\"presence\":{\"evidence\":\"staleReport\",\"stale\":true,\"state\":\"unknown\",\"updatedAtMs\":\"20000\"},\"ready\":false,\"robot\":{\"connection\":\"unknown\",\"evidence\":\"staleReport\",\"linkKind\":\"unknown\",\"stale\":true,\"updatedAtMs\":\"20000\"},\"roomLinks\":[{\"kind\":\"ethernet\",\"peerMemberID\":3,\"stale\":true,\"state\":\"down\",\"updatedAtMs\":\"20000\"}],\"station\":0},{\"device\":{\"deviceID\":\"22222222-2222-4222-8222-222222222222\",\"displayName\":\"Peer\",\"os\":{\"distribution\":null,\"family\":\"unknown\",\"version\":null}},\"emergency\":{\"evidence\":\"staleReport\",\"incidentSequence\":null,\"lastKnownState\":null,\"originMemberID\":null,\"stale\":true,\"state\":\"unknown\",\"updatedAtMs\":\"20000\"},\"isHost\":false,\"memberID\":2,\"presence\":{\"evidence\":\"staleReport\",\"stale\":true,\"state\":\"unknown\",\"updatedAtMs\":\"20000\"},\"ready\":false,\"robot\":{\"connection\":\"unknown\",\"evidence\":\"staleReport\",\"linkKind\":\"unknown\",\"stale\":true,\"updatedAtMs\":\"20000\"},\"roomLinks\":[],\"station\":3},{\"device\":{\"deviceID\":\"33333333-3333-4333-8333-333333333333\",\"displayName\":\"Local Member\",\"os\":{\"distribution\":\"ubuntu\",\"family\":\"linux\",\"version\":\"24.04\"}},\"emergency\":{\"evidence\":\"localDirect\",\"incidentSequence\":null,\"lastKnownState\":\"notLatched\",\"originMemberID\":null,\"stale\":false,\"state\":\"notLatched\",\"updatedAtMs\":\"21000\"},\"isHost\":false,\"memberID\":3,\"presence\":{\"evidence\":\"localDirect\",\"stale\":false,\"state\":\"online\",\"updatedAtMs\":\"20000\"},\"ready\":false,\"robot\":{\"connection\":\"disconnected\",\"evidence\":\"localDirect\",\"linkKind\":\"unknown\",\"stale\":false,\"updatedAtMs\":\"21000\"},\"roomLinks\":[{\"kind\":\"ethernet\",\"peerMemberID\":1,\"stale\":false,\"state\":\"down\",\"updatedAtMs\":\"20000\"}],\"station\":4}],\"protocol\":\"msrm-v2\",\"revision\":\"19\",\"roomCode\":\"009900\",\"roomID\":\"777\",\"schemaVersion\":2,\"source\":\"v2Authority\",\"stale\":true,\"updatedAtMs\":\"20000\"}"
    let hostLostSnap = RoomTopologyLiveAdapter.buildFromV2JSON(
        Data(hostLostViewJSON.utf8),
        localObservation: PracticeRoomLocalObservation(teamNumber: 1234, commState: .idle, estopEngaged: false, canEnable: false),
        viewerIsHost: false,
        canAssignStations: false,
        canKickMembers: false
    )
    check(hostLostSnap != nil, "#611 host-lost v2 view decodes cleanly")
    if let hostLostSnap {
        check(hostLostSnap.members.map(\.id) == ["1", "2", "3"], "#611 host-lost view lists members 1, 2, 3")
        check(hostLostSnap.members.map(\.isReady) == [false, false, false],
              "#611 SwiftUI shows no Ready once the host proof is lost, including local and host-reported third party")
        check(hostLostSnap.members.map(\.presenceState) == [.unknown, .unknown, .online],
              "#611 only Ready is dropped: remote presence stays unknown per contract, local stays online")
    }
}

// MARK: - MSRM v2 Parity Fixtures & Tests (remoteEvidenceStale, #611/#629, Multi-Link, Origin, Bilingual)

private enum PracticeRoomV2ParityFixtures {
    static let healthyMultiLinkJSON = """
    {
      "schemaVersion": 2,
      "protocol": "msrm-v2",
      "roomID": "90071992547409961",
      "roomCode": "004218",
      "revision": "120",
      "localMemberID": 1,
      "source": "v2Authority",
      "updatedAtMs": "1797240010000",
      "stale": false,
      "members": [
        {
          "memberID": 1,
          "isHost": true,
          "device": {
            "deviceID": "11111111-2222-4333-8444-555555555501",
            "displayName": "Host-Mac",
            "os": { "family": "macOS", "version": "15.4", "distribution": null }
          },
          "station": null,
          "ready": true,
          "presence": { "state": "online", "evidence": "localDirect", "updatedAtMs": "1797240010000", "stale": false },
          "roomLinks": [
            { "peerMemberID": 2, "kind": "bluetooth", "state": "available", "updatedAtMs": "1797240010000", "stale": false },
            { "peerMemberID": 2, "kind": "wifi", "state": "connecting", "updatedAtMs": "1797240010000", "stale": false },
            { "peerMemberID": 2, "kind": "ethernet", "state": "available", "updatedAtMs": "1797240010000", "stale": false },
            { "peerMemberID": 3, "kind": "ethernet", "state": "down", "updatedAtMs": "1797240010000", "stale": false },
            { "peerMemberID": 3, "kind": "wifi", "state": "protocolConflict", "updatedAtMs": "1797240010000", "stale": false },
            { "peerMemberID": 3, "kind": "bluetooth", "state": "available", "updatedAtMs": "1797240010000", "stale": false },
            { "peerMemberID": 4, "kind": "ethernet", "state": "available", "updatedAtMs": "1797240010000", "stale": false },
            { "peerMemberID": 4, "kind": "wifi", "state": "available", "updatedAtMs": "1797240010000", "stale": false },
            { "peerMemberID": 4, "kind": "bluetooth", "state": "available", "updatedAtMs": "1797240010000", "stale": false }
          ],
          "robot": { "connection": "connected", "linkKind": "ethernet", "evidence": "localDirect", "updatedAtMs": "1797240010000", "stale": false },
          "emergency": { "state": "notLatched", "originMemberID": null, "incidentSequence": null, "evidence": "localDirect", "updatedAtMs": "1797240010000", "stale": false, "lastKnownState": "notLatched" }
        },
        {
          "memberID": 2,
          "isHost": false,
          "device": {
            "deviceID": "11111111-2222-4333-8444-555555555502",
            "displayName": "Peer-Win11",
            "os": { "family": "windows", "version": "10.0.22631", "distribution": null }
          },
          "station": 3,
          "ready": true,
          "presence": { "state": "online", "evidence": "freshHeartbeat", "updatedAtMs": "1797240010000", "stale": false },
          "roomLinks": [
            { "peerMemberID": 1, "kind": "ethernet", "state": "available", "updatedAtMs": "1797240010000", "stale": false },
            { "peerMemberID": 1, "kind": "wifi", "state": "available", "updatedAtMs": "1797240010000", "stale": false },
            { "peerMemberID": 1, "kind": "bluetooth", "state": "available", "updatedAtMs": "1797240010000", "stale": false }
          ],
          "robot": { "connection": "connected", "linkKind": "wifi", "evidence": "hostReport", "updatedAtMs": "1797240010000", "stale": false },
          "emergency": { "state": "notLatched", "originMemberID": null, "incidentSequence": null, "evidence": "hostReport", "updatedAtMs": "1797240010000", "stale": false, "lastKnownState": "notLatched" }
        },
        {
          "memberID": 3,
          "isHost": false,
          "device": {
            "deviceID": "11111111-2222-4333-8444-555555555503",
            "displayName": "Peer-Ubuntu",
            "os": { "family": "linux", "version": "24.04", "distribution": "ubuntu" }
          },
          "station": null,
          "ready": false,
          "presence": { "state": "online", "evidence": "freshHeartbeat", "updatedAtMs": "1797240010000", "stale": false },
          "roomLinks": [
            { "peerMemberID": 1, "kind": "ethernet", "state": "down", "updatedAtMs": "1797240010000", "stale": false },
            { "peerMemberID": 1, "kind": "wifi", "state": "protocolConflict", "updatedAtMs": "1797240010000", "stale": false },
            { "peerMemberID": 1, "kind": "bluetooth", "state": "available", "updatedAtMs": "1797240010000", "stale": false }
          ],
          "robot": { "connection": "disconnected", "linkKind": "unknown", "evidence": "hostReport", "updatedAtMs": "1797240010000", "stale": false },
          "emergency": { "state": "notLatched", "originMemberID": null, "incidentSequence": null, "evidence": "hostReport", "updatedAtMs": "1797240010000", "stale": false, "lastKnownState": "notLatched" }
        },
        {
          "memberID": 4,
          "isHost": false,
          "device": {
            "deviceID": "11111111-2222-4333-8444-555555555504",
            "displayName": "Peer-Win10",
            "os": { "family": "windows", "version": "10.0.19045", "distribution": null }
          },
          "station": 0,
          "ready": true,
          "presence": { "state": "online", "evidence": "freshHeartbeat", "updatedAtMs": "1797240010000", "stale": false },
          "roomLinks": [
            { "peerMemberID": 1, "kind": "ethernet", "state": "available", "updatedAtMs": "1797240010000", "stale": false },
            { "peerMemberID": 1, "kind": "wifi", "state": "available", "updatedAtMs": "1797240010000", "stale": false },
            { "peerMemberID": 1, "kind": "bluetooth", "state": "available", "updatedAtMs": "1797240010000", "stale": false }
          ],
          "robot": { "connection": "connected", "linkKind": "ethernet", "evidence": "hostReport", "updatedAtMs": "1797240010000", "stale": false },
          "emergency": { "state": "notLatched", "originMemberID": null, "incidentSequence": null, "evidence": "hostReport", "updatedAtMs": "1797240010000", "stale": false, "lastKnownState": "notLatched" }
        }
      ]
    }
    """

    static let remoteEvidenceStaleAndOriginJSON = """
    {
      "schemaVersion": 2,
      "protocol": "msrm-v2",
      "roomID": "90071992547409962",
      "roomCode": "004218",
      "revision": "130",
      "localMemberID": 1,
      "source": "v2Authority",
      "updatedAtMs": "1797240020000",
      "stale": false,
      "members": [
        {
          "memberID": 1,
          "isHost": true,
          "device": {
            "deviceID": "11111111-2222-4333-8444-555555555501",
            "displayName": "Host-Mac",
            "os": { "family": "macOS", "version": "15.4", "distribution": null }
          },
          "station": 0,
          "ready": false,
          "presence": { "state": "online", "evidence": "localDirect", "updatedAtMs": "1797240020000", "stale": false },
          "roomLinks": [
            { "peerMemberID": 2, "kind": "ethernet", "state": "down", "updatedAtMs": "1797240010000", "stale": true },
            { "peerMemberID": 2, "kind": "wifi", "state": "protocolConflict", "updatedAtMs": "1797240010000", "stale": true },
            { "peerMemberID": 3, "kind": "wifi", "state": "available", "updatedAtMs": "1797240020000", "stale": false },
            { "peerMemberID": 3, "kind": "bluetooth", "state": "available", "updatedAtMs": "1797240020000", "stale": false },
            { "peerMemberID": 4, "kind": "ethernet", "state": "available", "updatedAtMs": "1797240020000", "stale": false }
          ],
          "robot": { "connection": "connected", "linkKind": "ethernet", "evidence": "localDirect", "updatedAtMs": "1797240020000", "stale": false },
          "emergency": { "state": "latched", "originMemberID": 4, "incidentSequence": "90071992547409955", "evidence": "localDirect", "updatedAtMs": "1797240020000", "stale": false, "lastKnownState": "latched" }
        },
        {
          "memberID": 2,
          "isHost": false,
          "device": {
            "deviceID": "11111111-2222-4333-8444-555555555502",
            "displayName": "Dropped-Peer",
            "os": { "family": "windows", "version": "10.0.22631", "distribution": null }
          },
          "station": 3,
          "ready": false,
          "presence": { "state": "offline", "evidence": "hostReport", "updatedAtMs": "1797240010000", "stale": false },
          "roomLinks": [
            { "peerMemberID": 1, "kind": "ethernet", "state": "down", "updatedAtMs": "1797240010000", "stale": true },
            { "peerMemberID": 1, "kind": "wifi", "state": "protocolConflict", "updatedAtMs": "1797240010000", "stale": true }
          ],
          "robot": { "connection": "unknown", "linkKind": "unknown", "evidence": "staleReport", "updatedAtMs": "1797240010000", "stale": true },
          "emergency": { "state": "unknown", "originMemberID": 4, "incidentSequence": "90071992547409955", "evidence": "staleReport", "updatedAtMs": "1797240010000", "stale": true, "lastKnownState": "latched" }
        },
        {
          "memberID": 3,
          "isHost": false,
          "device": {
            "deviceID": "11111111-2222-4333-8444-555555555503",
            "displayName": "Aged-Robot",
            "os": { "family": "linux", "version": "24.04", "distribution": "ubuntu" }
          },
          "station": null,
          "ready": false,
          "presence": { "state": "online", "evidence": "freshHeartbeat", "updatedAtMs": "1797240020000", "stale": false },
          "roomLinks": [
            { "peerMemberID": 1, "kind": "wifi", "state": "available", "updatedAtMs": "1797240020000", "stale": false },
            { "peerMemberID": 1, "kind": "bluetooth", "state": "available", "updatedAtMs": "1797240020000", "stale": false }
          ],
          "robot": { "connection": "unknown", "linkKind": "unknown", "evidence": "staleReport", "updatedAtMs": "1797240005000", "stale": true },
          "emergency": { "state": "notLatched", "originMemberID": null, "incidentSequence": null, "evidence": "hostReport", "updatedAtMs": "1797240020000", "stale": false, "lastKnownState": "notLatched" }
        },
        {
          "memberID": 4,
          "isHost": false,
          "device": {
            "deviceID": "11111111-2222-4333-8444-555555555504",
            "displayName": "Origin-Peer",
            "os": { "family": "windows", "version": "10.0.19045", "distribution": null }
          },
          "station": 1,
          "ready": false,
          "presence": { "state": "online", "evidence": "freshHeartbeat", "updatedAtMs": "1797240020000", "stale": false },
          "roomLinks": [
            { "peerMemberID": 1, "kind": "ethernet", "state": "available", "updatedAtMs": "1797240020000", "stale": false }
          ],
          "robot": { "connection": "connected", "linkKind": "ethernet", "evidence": "hostReport", "updatedAtMs": "1797240020000", "stale": false },
          "emergency": { "state": "latched", "originMemberID": 4, "incidentSequence": "90071992547409955", "evidence": "freshHeartbeat", "updatedAtMs": "1797240020000", "stale": false, "lastKnownState": "latched" }
        }
      ]
    }
    """

    static let retainedReadyV2JSON = """
    {
      "schemaVersion": 2,
      "protocol": "msrm-v2",
      "roomID": "90071992547409970",
      "roomCode": "004218",
      "revision": "44",
      "localMemberID": 3,
      "source": "v2Authority",
      "updatedAtMs": "1797240040000",
      "stale": false,
      "members": [
        {
          "memberID": 1,
          "isHost": true,
          "device": {
            "deviceID": "11111111-1111-4111-8111-111111111111",
            "displayName": "Host",
            "os": { "family": "macOS", "version": "15.4", "distribution": null }
          },
          "station": 0,
          "ready": true,
          "presence": { "state": "online", "evidence": "freshHeartbeat", "updatedAtMs": "1797240040000", "stale": false },
          "roomLinks": [
            { "peerMemberID": 3, "kind": "ethernet", "state": "available", "updatedAtMs": "1797240040000", "stale": false }
          ],
          "robot": { "connection": "connected", "linkKind": "ethernet", "evidence": "hostReport", "updatedAtMs": "1797240040000", "stale": false },
          "emergency": { "state": "notLatched", "originMemberID": null, "incidentSequence": null, "evidence": "hostReport", "updatedAtMs": "1797240040000", "stale": false, "lastKnownState": "notLatched" }
        },
        {
          "memberID": 2,
          "isHost": false,
          "device": {
            "deviceID": "22222222-2222-4222-8222-222222222222",
            "displayName": "Peer-2",
            "os": { "family": "windows", "version": "10.0.22631", "distribution": null }
          },
          "station": 3,
          "ready": true,
          "presence": { "state": "online", "evidence": "hostReport", "updatedAtMs": "1797240040000", "stale": false },
          "roomLinks": [],
          "robot": { "connection": "connected", "linkKind": "wifi", "evidence": "hostReport", "updatedAtMs": "1797240040000", "stale": false },
          "emergency": { "state": "notLatched", "originMemberID": null, "incidentSequence": null, "evidence": "hostReport", "updatedAtMs": "1797240040000", "stale": false, "lastKnownState": "notLatched" }
        },
        {
          "memberID": 3,
          "isHost": false,
          "device": {
            "deviceID": "33333333-3333-4333-8333-333333333333",
            "displayName": "Local-3",
            "os": { "family": "linux", "version": "24.04", "distribution": "ubuntu" }
          },
          "station": 4,
          "ready": true,
          "presence": { "state": "online", "evidence": "localDirect", "updatedAtMs": "1797240040000", "stale": false },
          "roomLinks": [
            { "peerMemberID": 1, "kind": "ethernet", "state": "available", "updatedAtMs": "1797240040000", "stale": false }
          ],
          "robot": { "connection": "connected", "linkKind": "ethernet", "evidence": "localDirect", "updatedAtMs": "1797240040000", "stale": false },
          "emergency": { "state": "notLatched", "originMemberID": null, "incidentSequence": null, "evidence": "localDirect", "updatedAtMs": "1797240040000", "stale": false, "lastKnownState": "notLatched" }
        }
      ]
    }
    """
}

@MainActor
private func runV2StaleMultiLinkAndOriginParityTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    // 1. Multi-link (Ethernet + Wi-Fi + Bluetooth), conservative conflict merge, and protocolConflict tracking
    let healthyObs = PracticeRoomLocalObservation(teamNumber: 1234, commState: .connected(host: "10.12.34.2"), estopEngaged: false, canEnable: true)
    let multiSnap = RoomTopologyLiveAdapter.buildFromV2JSON(
        Data(PracticeRoomV2ParityFixtures.healthyMultiLinkJSON.utf8),
        localObservation: healthyObs,
        viewerIsHost: true,
        canAssignStations: true,
        canKickMembers: true
    )
    check(multiSnap != nil, "MSRM v2 multi-link fixture decodes cleanly")
    if let multiSnap {
        check(!multiSnap.isStale && !multiSnap.hasStaleRemoteEvidence,
              "healthy multi-link fixture has no stale host or remote evidence")
        check(!multiSnap.safetySummary.shouldShowStrip,
              "healthy multi-link fixture without E-Stop or stale evidence hides safety strip")
        check(multiSnap.peerLinks.map(\.id) == ["1-2", "1-3", "1-4"],
              "multi-link star topology never fabricates non-host edges")

        let edge12 = multiSnap.peerLinks.first { $0.id == "1-2" }
        check(edge12?.transports.map(\.kind) == [.ethernet, .wifi, .bluetooth],
              "3-way multi-link keeps canonical Ethernet -> Wi-Fi -> Bluetooth order")
        check(edge12?.transports.map(\.status) == [.connected, .degraded, .connected],
              "conflicting endpoint link states resolve conservatively (connecting -> degraded)")
        check(edge12?.transports.allSatisfy { !$0.conflict } == true,
              "healthy/degraded transports do not set protocolConflict")

        let edge13 = multiSnap.peerLinks.first { $0.id == "1-3" }
        check(edge13?.transports.map(\.kind) == [.ethernet, .wifi, .bluetooth],
              "edge 1-3 preserves all 3 transports")
        let wifi13 = edge13?.transports.first { $0.kind == .wifi }
        check(wifi13?.status == .interrupted && wifi13?.conflict == true,
              "protocolConflict maps to interrupted + conflict=true")
        check(edge13?.overallStatus == .connected,
              "remaining available Bluetooth transport keeps overall peer link connected")

        // Full 6-node unassigned circle with all 5 edges carrying 3 transports stays overlap-free at all widths
        let tripleSim = PracticeRoomState(previewMode: true)
        tripleSim.createRoom()
        tripleSim.applyPreset(.sixAllUnassigned)
        var tripleSnap = tripleSim.topologySnapshot
        tripleSnap.peerLinks = tripleSnap.peerLinks.map { link in
            RoomTopologyPeerLink(
                id: link.id,
                fromID: link.fromID,
                toID: link.toID,
                transports: [
                    RoomPeerTransport(kind: .ethernet, status: .connected),
                    RoomPeerTransport(kind: .wifi, status: .degraded),
                    RoomPeerTransport(kind: .bluetooth, status: .connected),
                ],
                isStale: false
            )
        }
        for w: CGFloat in [490, 764, 823, 890, 1163] {
            let layout = RoomTopologyLayout.compute(snapshot: tripleSnap, width: w)
            verifyTopologyGeometry(layout, label: "tripleMultiLink@\(Int(w))", check: check)
        }
    }

    // 2. remoteEvidenceStale (disconnected peer + online aged-robot peer) + room-wide E-Stop origin + freshHeartbeat remote latch
    let estopObs = PracticeRoomLocalObservation(teamNumber: 1234, commState: .connected(host: "10.12.34.2"), estopEngaged: true, canEnable: false)
    let staleSnap = RoomTopologyLiveAdapter.buildFromV2JSON(
        Data(PracticeRoomV2ParityFixtures.remoteEvidenceStaleAndOriginJSON.utf8),
        localObservation: estopObs,
        viewerIsHost: true,
        canAssignStations: true,
        canKickMembers: true
    )
    check(staleSnap != nil, "remoteEvidenceStale + origin fixture decodes cleanly")
    if let staleSnap {
        check(!staleSnap.isStale, "healthy host keeps overall snapshot isStale=false")
        check(staleSnap.hasStaleRemoteEvidence, "snapshot reports hasStaleRemoteEvidence when any remote peer has stale evidence")

        let hostNode = staleSnap.members.first { $0.id == "1" }
        let droppedNode = staleSnap.members.first { $0.id == "2" }
        let agedNode = staleSnap.members.first { $0.id == "3" }
        let originNode = staleSnap.members.first { $0.id == "4" }

        check(hostNode?.remoteEvidenceStale == false && hostNode?.hasStaleRemoteEvidence == false,
              "local direct host facts are never marked remoteEvidenceStale")
        check(droppedNode?.presenceState == .offline && droppedNode?.presenceStale == false,
              "disconnected peer preserves honest offline presence when host is healthy")
        check(droppedNode?.robotStale == true && droppedNode?.robotState == .unknown,
              "disconnected peer degrades robot status to unknown + robotStale")
        check(droppedNode?.emergencyStale == true && droppedNode?.emergencyDisplayKind == .staleExpired && droppedNode?.emergencyLastKnownState == .latched,
              "disconnected peer degrades E-Stop to staleExpired while retaining lastKnownState=latched")
        check(droppedNode?.remoteEvidenceStale == true && droppedNode?.hasStaleRemoteEvidence == true,
              "disconnected peer with stale robot/E-Stop sets remoteEvidenceStale=true")
        check(agedNode?.presenceState == .online && agedNode?.presenceStale == false,
              "online peer with aged robot report stays presence=online")
        check(agedNode?.robotStale == true && agedNode?.emergencyStale == false && agedNode?.remoteEvidenceStale == true,
              "robot-only aged report sets remoteEvidenceStale=true without mutating fresh E-Stop")
        check(originNode?.emergencyDisplayKind == .remoteLatched,
              "freshHeartbeat remote E-Stop latch classifies as remoteLatched")
        if let originNode, let hostNode {
            check(staleSnap.isEmergencyOrigin(originNode) && !staleSnap.isEmergencyOrigin(hostNode),
                  "isEmergencyOrigin highlights member 4 (Origin-Peer) and not member 1")
        }
        let edge12 = staleSnap.peerLinks.first { $0.id == "1-2" }
        check(edge12?.isStale == true && edge12?.transports.first(where: { $0.kind == .wifi })?.conflict == true,
              "stale peer link preserves both isStale and protocolConflict")

        let summary = staleSnap.safetySummary
        check(summary.shouldShowStrip && summary.hasRoomWideEstop,
              "safety summary triggers strip and marks room-wide E-Stop active")
        check(summary.localLatched.map(\.id) == ["1"] && summary.remoteLatched.map(\.id) == ["4"],
              "safety summary separates localDirect latch from freshHeartbeat remote latch")
        check(summary.staleExpired.map(\.id) == ["2"] && summary.staleLastKnownLatched.map(\.id) == ["2"],
              "safety summary surfaces stale expired and last-known-latched peers")
        check(summary.staleRemoteEvidence.map(\.id) == ["2", "3"],
              "safety summary collects every remote peer with stale robot/E-Stop/presence evidence")
        check(summary.activeOrigins == [RoomEmergencyOriginInfo(memberID: 4, displayName: "Origin-Peer")],
              "safety summary resolves emergencyOriginMemberID to Origin-Peer (#4)")
        check(summary.incidentSequences == ["90071992547409955"],
              "safety summary preserves UInt64 incident sequence string")
    }

    // 3. evidence == "staleReport" alone triggers stale flags even if boolean `stale` was false
    if var obj = try? JSONSerialization.jsonObject(with: Data(PracticeRoomV2ParityFixtures.remoteEvidenceStaleAndOriginJSON.utf8)) as? [String: Any],
       var members = obj["members"] as? [[String: Any]], members.count == 4,
       var robot = members[2]["robot"] as? [String: Any] {
        robot["stale"] = false
        robot["evidence"] = "staleReport"
        robot["connection"] = "connected"
        members[2]["robot"] = robot
        obj["members"] = members
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        let parsed = RoomTopologyLiveAdapter.buildFromV2JSON(
            data, localObservation: estopObs, viewerIsHost: true, canAssignStations: true, canKickMembers: true)
        let m3 = parsed?.members.first { $0.id == "3" }
        check(m3?.robotStale == true && m3?.robotState == .unknown && m3?.remoteEvidenceStale == true,
              "evidence=staleReport forces robot unknown + remoteEvidenceStale even when stale flag is false")
    } else {
        check(false, "failed to prepare staleReport-evidence test fixture")
    }

    // 4. Defense-in-depth (#611 + #629): stale MSRM v2 view MUST clear Ready on EVERY node (even if JSON carried ready=true)
    let memberObs = PracticeRoomLocalObservation(teamNumber: 254, commState: .connected(host: "10.2.54.2"), estopEngaged: false, canEnable: true)
    let freshV2 = RoomTopologyLiveAdapter.buildFromV2JSON(
        Data(PracticeRoomV2ParityFixtures.retainedReadyV2JSON.utf8),
        localObservation: memberObs,
        viewerIsHost: false,
        canAssignStations: false,
        canKickMembers: false,
        forceStale: false
    )
    check(freshV2?.isStale == false && freshV2?.members.map(\.isReady) == [true, true, true],
          "fresh v2 control case preserves Ready across all 3 members")

    // Case A: wire stale = true while JSON still has ready = true on all 3 members
    if var obj = try? JSONSerialization.jsonObject(with: Data(PracticeRoomV2ParityFixtures.retainedReadyV2JSON.utf8)) as? [String: Any] {
        obj["stale"] = true
        let staleWireData = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        let staleCases: [(String, RoomTopologySnapshot?)] = [
            ("wire.stale=true", RoomTopologyLiveAdapter.buildFromV2JSON(
                staleWireData, localObservation: memberObs, viewerIsHost: false, canAssignStations: false, canKickMembers: false, forceStale: false)),
            ("forceStale=true (hostLost/rejoining)", RoomTopologyLiveAdapter.buildFromV2JSON(
                Data(PracticeRoomV2ParityFixtures.retainedReadyV2JSON.utf8), localObservation: memberObs, viewerIsHost: false, canAssignStations: false, canKickMembers: false, forceStale: true)),
        ]
        for (label, snap) in staleCases {
            check(snap != nil, "#611/#629 \(label) decodes")
            if let snap {
                check(snap.isStale, "#611/#629 \(label) marks snapshot stale")
                check(snap.members.map(\.isReady) == [false, false, false],
                      "#611/#629 \(label) clears Ready on host, third-party peer, and local member even when JSON retained ready=true")
                check(snap.members.filter { !$0.isLocal }.allSatisfy {
                    $0.presenceState == .unknown && $0.robotState == .unknown && $0.emergencyState == .unknown && $0.remoteEvidenceStale
                }, "#611/#629 \(label) degrades all remote members to unknown + remoteEvidenceStale")
                let local = snap.members.first(where: \.isLocal)
                check(local?.presenceState == .online && local?.robotState == .connected && local?.remoteEvidenceStale == false,
                      "#611/#629 \(label) preserves local direct online/robot facts without marking local remoteEvidenceStale")
                check(snap.peerLinks.allSatisfy(\.isStale),
                      "#611/#629 \(label) marks all peer links stale")
                check(!snap.canAssignStations && !snap.canUnassignStations && !snap.canKickMembers,
                      "#611/#629 \(label) blocks host mutations while stale")
            }
        }
    } else {
        check(false, "failed to prepare #611/#629 retained-ready v2 fixture")
    }
}

@MainActor
private func runV2BilingualAndRenderTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let previousMode = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(previousMode) }

    func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x2E80...0x9FFF).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value)
        }
    }
    let forbiddenChinese = ["全场已停止", "远程复位", "解除急停", "强制使能"]
    let forbiddenEnglish = ["all stopped", "remote reset", "clear e-stop", "force enable"]

    // 1. Bilingual catalog & dynamic label checks (ZH + EN)
    LanguageManager.shared.setMode(.chinese)
    for entry in PracticeRoomL10n.allEntries {
        let zh = PracticeRoomL10n.text(entry)
        check(!zh.isEmpty && zh == entry.zh, "PracticeRoomL10n ZH matches entry: \(entry.zh)")
        check(!forbiddenChinese.contains { zh.contains($0) }, "PracticeRoomL10n ZH never uses forbidden safety wording: \(zh)")
    }
    let originZH = RoomEmergencyOriginInfo(memberID: 4, displayName: "Origin-Peer").localizedLabel
    check(originZH == "触发来源：Origin-Peer (#4)", "ZH origin label formats display name and member ID")
    let conflictZH = RoomPeerTransport(kind: .wifi, status: .interrupted, conflict: true).localizedStatusLabel
    check(conflictZH == "协议冲突", "ZH protocolConflict label renders cleanly")

    LanguageManager.shared.setMode(.english)
    for entry in PracticeRoomL10n.allEntries {
        let en = PracticeRoomL10n.text(entry)
        check(!en.isEmpty && en == entry.en, "PracticeRoomL10n EN matches entry: \(entry.en)")
        check(!containsCJK(en), "PracticeRoomL10n EN has zero CJK leakage: \(en)")
        let lowered = en.lowercased()
        check(!forbiddenEnglish.contains { lowered.contains($0) }, "PracticeRoomL10n EN never uses forbidden safety wording: \(en)")
    }
    let originEN = RoomEmergencyOriginInfo(memberID: 4, displayName: "Origin-Peer").localizedLabel
    check(originEN == "Origin: Origin-Peer (#4)" && !containsCJK(originEN),
          "EN origin label formats display name and member ID without CJK")
    let conflictEN = RoomPeerTransport(kind: .wifi, status: .interrupted, conflict: true).localizedStatusLabel
    check(conflictEN == "Protocol Conflict" && !containsCJK(conflictEN),
          "EN protocolConflict label renders without CJK")

    // 2. PracticeRoomBadgeFlowLayout wraps cleanly within tight container bounds (zero horizontal overflow)
    let flowHost = NSHostingView(rootView: PracticeRoomBadgeFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
        ForEach(0..<6, id: \.self) { _ in
            Color.clear.frame(width: 90, height: 22)
        }
    }.frame(width: 240))
    flowHost.layoutSubtreeIfNeeded()
    check(flowHost.fittingSize.width <= 240.5 && flowHost.fittingSize.height >= 70,
          "PracticeRoomBadgeFlowLayout wraps 6x90pt badges inside 240pt width into 3 rows without clipping")

    // 3. Offscreen SwiftUI rendering checks across Light/Dark & ZH/EN (healthy multi-link + remoteEvidenceStale + inspector open)
    let estopObs = PracticeRoomLocalObservation(teamNumber: 1234, commState: .connected(host: "10.12.34.2"), estopEngaged: true, canEnable: false)
    if let staleSnap = RoomTopologyLiveAdapter.buildFromV2JSON(
        Data(PracticeRoomV2ParityFixtures.remoteEvidenceStaleAndOriginJSON.utf8),
        localObservation: estopObs,
        viewerIsHost: true,
        canAssignStations: true,
        canKickMembers: true
    ) {
        let renderConfigs: [(String, LanguageMode, ColorScheme, NSAppearance.Name)] = [
            ("zh-light", .chinese, .light, .aqua),
            ("en-dark", .english, .dark, .darkAqua),
        ]
        for (tag, lang, scheme, appearance) in renderConfigs {
            LanguageManager.shared.setMode(lang)
            let view = PracticeRoomTopologyView(snapshot: staleSnap, initialSelectedMemberID: "2")
                .padding(12)
                .frame(width: 860, height: 820, alignment: .topLeading)
                .background(DSTheme.canvas)
                .environment(\.colorScheme, scheme)
            let rendered = renderOffscreenBitmap(view, width: 860, height: 820, scale: 1, appearance: appearance)
            check(rendered.windowWasHidden && rendered.appWasInactive,
                  "offscreen v2 topology render [\(tag)] keeps window hidden and app inactive")
            if let bitmap = rendered.bitmap {
                let metrics = OffscreenBitmapContentCheck.inspect(bitmap, stride: 10)
                check(metrics.hasVisibleContent,
                      "offscreen v2 topology render [\(tag)] produces non-blank visible content (buckets=\(metrics.distinctBuckets))")
            } else {
                check(false, "offscreen v2 topology render [\(tag)] produces bitmap")
            }
        }

        // Also verify PracticeRoomState.loadReadOnlyTopologyForPreview + PracticeRoomView offscreen render
        LanguageManager.shared.setMode(.chinese)
        let previewRoom = PracticeRoomState(previewMode: true)
        defer { previewRoom.shutdown() }
        previewRoom.loadReadOnlyTopologyForPreview(staleSnap)
        check(previewRoom.isPreviewMode && previewRoom.topologySnapshot == staleSnap,
              "loadReadOnlyTopologyForPreview exposes exact read-only v2 snapshot in preview mode")
        let roomView = PracticeRoomView(room: previewRoom)
            .frame(width: 920, height: 820)
            .background(DSTheme.canvas)
            .environment(\.colorScheme, .light)
        let roomRendered = renderOffscreenBitmap(roomView, width: 920, height: 820, scale: 1, appearance: .aqua)
        check(roomRendered.windowWasHidden && roomRendered.bitmap.map { OffscreenBitmapContentCheck.inspect($0, stride: 10).hasVisibleContent } == true,
              "offscreen PracticeRoomView with v2 stale snapshot renders visibly without showing window")
    } else {
        check(false, "failed to decode v2 stale snapshot for offscreen render check")
    }
}

/// Captures deterministic 2x full-window screenshots of the updated Practice Room MSRM v2 states
/// for visual inspection (`--room-snapshots <output-dir>`). Runs strictly offscreen at 2x scale.
@MainActor
func renderPracticeRoomVisualSnapshots(into directory: URL) -> (written: Int, failed: [String]) {
    let previousSkipChrome = ProcessInfo.processInfo.environment["MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY"]
    setenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY", "1", 1)
    defer {
        if let previousSkipChrome {
            setenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY", previousSkipChrome, 1)
        } else {
            unsetenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY")
        }
    }
    let previousLang = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(previousLang) }

    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch {
        return (0, ["create directory failed: \(error.localizedDescription)"])
    }

    let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let iconsDir = repositoryRoot.appendingPathComponent("Sources/MatchSticksDriverStaion/Resources/AppIcons")

    let healthyObs = PracticeRoomLocalObservation(teamNumber: 1234, commState: .connected(host: "10.12.34.2"), estopEngaged: false, canEnable: true)
    let estopObs = PracticeRoomLocalObservation(teamNumber: 1234, commState: .connected(host: "10.12.34.2"), estopEngaged: true, canEnable: false)
    let memberObs = PracticeRoomLocalObservation(teamNumber: 254, commState: .connected(host: "10.2.54.2"), estopEngaged: false, canEnable: true)

    guard let healthySnap = RoomTopologyLiveAdapter.buildFromV2JSON(
        Data(PracticeRoomV2ParityFixtures.healthyMultiLinkJSON.utf8),
        localObservation: healthyObs,
        viewerIsHost: true,
        canAssignStations: true,
        canKickMembers: true
    ),
    let staleEstopSnap = RoomTopologyLiveAdapter.buildFromV2JSON(
        Data(PracticeRoomV2ParityFixtures.remoteEvidenceStaleAndOriginJSON.utf8),
        localObservation: estopObs,
        viewerIsHost: true,
        canAssignStations: true,
        canKickMembers: true
    ),
    let hostLostSnap = RoomTopologyLiveAdapter.buildFromV2JSON(
        Data(PracticeRoomV2ParityFixtures.retainedReadyV2JSON.utf8),
        localObservation: memberObs,
        viewerIsHost: false,
        canAssignStations: false,
        canKickMembers: false,
        forceStale: true
    ) else {
        return (0, ["failed to decode MSRM v2 fixtures"])
    }

    struct Scene {
        let filename: String
        let snapshot: RoomTopologySnapshot
        let language: LanguageMode
        let scheme: ColorScheme
        let appearance: NSAppearance.Name
        let estopOnModel: Bool
        let inspectorMemberID: String?
    }

    let scenes: [Scene] = [
        Scene(filename: "practice-room-v2-healthy-light-zh@2x.png", snapshot: healthySnap, language: .chinese, scheme: .light, appearance: .aqua, estopOnModel: false, inspectorMemberID: nil),
        Scene(filename: "practice-room-v2-stale-estop-light-zh@2x.png", snapshot: staleEstopSnap, language: .chinese, scheme: .light, appearance: .aqua, estopOnModel: true, inspectorMemberID: nil),
        Scene(filename: "practice-room-v2-stale-estop-dark-en@2x.png", snapshot: staleEstopSnap, language: .english, scheme: .dark, appearance: .darkAqua, estopOnModel: true, inspectorMemberID: nil),
        Scene(filename: "practice-room-v2-host-lost-light-en@2x.png", snapshot: hostLostSnap, language: .english, scheme: .light, appearance: .aqua, estopOnModel: false, inspectorMemberID: nil),
        Scene(filename: "practice-room-v2-inspector-stale-dark-en@2x.png", snapshot: staleEstopSnap, language: .english, scheme: .dark, appearance: .darkAqua, estopOnModel: true, inspectorMemberID: "2"),
    ]

    var written = 0
    var failed: [String] = []

    for scene in scenes {
        LanguageManager.shared.setMode(scene.language)
        if let selectedID = scene.inspectorMemberID {
            let topoView = PracticeRoomTopologyView(snapshot: scene.snapshot, initialSelectedMemberID: selectedID)
                .padding(20)
                .frame(width: 1180, height: 920, alignment: .topLeading)
                .background(DSTheme.canvas)
                .environment(\.colorScheme, scene.scheme)
            let rendered = renderOffscreenBitmap(topoView, width: 1180, height: 920, scale: 2, appearance: scene.appearance, settleSeconds: 0.08)
            guard let rep = rendered.bitmap, let png = rep.representation(using: .png, properties: [:]) else {
                failed.append("\(scene.filename): render or PNG encode failed")
                continue
            }
            do {
                try png.write(to: directory.appendingPathComponent(scene.filename))
                written += 1
            } catch {
                failed.append("\(scene.filename): \(error.localizedDescription)")
            }
            continue
        }

        let suite = TestSettingsSuite.make("org.ghfrc.driverstation.test.room.snapshot")
        let model = DSModel(settingsDefaults: suite.defaults, persistenceEnabled: false) { center in
            center.artworkLoader = { NSImage(contentsOf: iconsDir.appendingPathComponent("\($0).png")) }
            center.wirelessArtworkLoader = { NSImage(contentsOf: iconsDir.appendingPathComponent("\($0).png")) }
            center.systemDarkProvider = { scene.scheme == .dark }
            center.applier = { _ in }
        }
        model.teamNumber = 1234
        model.commState = .connected(host: "10.12.34.2")
        model.robotTrace.hasRobotCode = true
        model.batteryVolts = 12.42
        if scene.estopOnModel {
            model.triggerEstop()
        }

        let room = PracticeRoomState(previewMode: true)
        room.loadReadOnlyTopologyForPreview(scene.snapshot)
        let rootView = RootView(
            model: model,
            updates: UpdateCenter(),
            windowFlow: DriverStationWindowFlow(),
            initialPage: .room,
            room: room
        )
        .environment(\.colorScheme, scene.scheme)

        // Full-window 1180x1320 @ 2x (2360x2640 px) so header, safety strip, full topology canvas, legend, and safety bar are all visible together.
        let rendered = renderOffscreenBitmap(rootView, width: 1180, height: 1320, scale: 2, appearance: scene.appearance, settleSeconds: 0.08)
        room.shutdown()
        suite.delete()

        guard let rep = rendered.bitmap, let png = rep.representation(using: .png, properties: [:]) else {
            failed.append("\(scene.filename): render or PNG encode failed")
            continue
        }
        do {
            try png.write(to: directory.appendingPathComponent(scene.filename))
            written += 1
        } catch {
            failed.append("\(scene.filename): \(error.localizedDescription)")
        }
    }

    return (written, failed)
}

@MainActor
private func runLiveLoopbackTransportTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let fastTimings = MatchRoomTimings()

    let host = PracticeRoomState(
        previewMode: false,
        bindingOverride: .loopback,
        port: 0,
        timings: fastTimings,
        discoveryTimeout: 0.4,
        deviceID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeee1",
        localOSVersion: "26.2"
    )
    defer { host.shutdown() }

    check(!host.isPreviewMode, "default PracticeRoomState runs in real .live mode")
    host.updateDisplayName("Host-1234")
    host.updateLocalObservation(PracticeRoomLocalObservation(
        teamNumber: 1234,
        commState: .connected(host: "10.12.34.2"),
        estopEngaged: false,
        canEnable: true
    ))
    host.createRoom()
    check(host.stage == .lobby && host.isHost && host.roomCode.count == 6,
          "live host creates real DSCore LAN room with 6-digit code")
    guard let boundPort = host.actualBoundPort, boundPort > 0 else {
        check(false, "live host must bind an actual loopback TCP port")
        return
    }
    let hostTopoInitial = host.topologySnapshot
    check(!hostTopoInitial.isSimulatedPreview && hostTopoInitial.protocolKind == .msrmV1,
          "live v1 host topology is non-simulated msrm-v1")
    check(!hostTopoInitial.canUnassignStations,
          "live v1 room does not force v2 unassign semantics")
    check(hostTopoInitial.members.first?.deviceID == "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeee1",
          "live local host exposes its UUID deviceID")
    check(hostTopoInitial.members.first?.platform == .macOS && hostTopoInitial.members.first?.osVersion == "26.2",
          "live local host reports actual macOS version")
    check(hostTopoInitial.members.first?.robotState == .connected && hostTopoInitial.members.first?.robotLabel == "1234",
          "live local host reflects real DSModel robot connection")

    // Join second live PracticeRoomState instance over real loopback TCP
    let member = PracticeRoomState(
        previewMode: false,
        bindingOverride: .loopback,
        port: boundPort,
        timings: fastTimings,
        discoveryTimeout: 0.4,
        deviceID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeee2",
        localOSVersion: "26.2"
    )
    var memberSafetyDisabled = false
    member.onSafetyDisable = { memberSafetyDisabled = true }
    defer { member.shutdown() }

    member.updateDisplayName("Member-254")
    member.updateCodeInput(host.roomCode)
    member.updateHostAddressInput("127.0.0.1")
    check(member.canJoin, "live member with valid code + loopback IP can join")
    member.joinRoom()

    // Wait up to 2.0s for real TCP handshake & snapshot sync
    let joinDeadline = Date().addingTimeInterval(2.0)
    while Date() < joinDeadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        host.refreshLiveProjection()
        member.refreshLiveProjection()
        if host.members.count == 2 && member.stage == .lobby && member.members.count == 2 {
            break
        }
    }

    check(host.members.count == 2 && member.stage == .lobby && member.members.count == 2,
          "live host and member complete real TCP handshake and synchronize 2 members")

    if let memberInfo = host.members.first(where: { !$0.isHost }) {
        let memberTopo = member.topologySnapshot
        check(memberTopo.peerLinks.count == 1 && memberTopo.peerLinks[0].transports.map(\.kind) == [.lan],
              "live v1 room reports honest single .lan link (never fabricates Bluetooth/multi-link)")
        check(memberTopo.members.first(where: { $0.isHost })?.platform == .unknown,
              "live v1 remote peer OS stays .unknown (never guessed)")
        check(memberTopo.members.first(where: { $0.isHost })?.robotState == .unknown,
              "live v1 remote peer robot state stays .unknown")

        // Real host assigns station & edits duration & grants phase
        host.assign(memberID: memberInfo.id, station: .blue2)
        host.setDuration(25, for: .auto)
        host.setPermission(true, memberID: memberInfo.id, phase: .teleop)

        let syncDeadline = Date().addingTimeInterval(1.5)
        while Date() < syncDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            host.refreshLiveProjection()
            member.refreshLiveProjection()
            if member.localMember?.station == .blue2 && member.duration(for: .auto) == 25 && member.canEdit(phase: .teleop) {
                break
            }
        }
        check(member.localMember?.station == .blue2, "live v1 host station assignment propagates over TCP")
        check(member.duration(for: .auto) == 25, "live v1 shared schedule duration propagates over TCP")
        check(member.canEdit(phase: .teleop) && !member.canEdit(phase: .auto),
              "live v1 host edit grants propagate accurately to member")

        // Local E-Stop observation immediately surfaces as localLatched without claiming remote stopped
        member.updateLocalObservation(PracticeRoomLocalObservation(
            teamNumber: 254,
            commState: .idle,
            estopEngaged: true,
            canEnable: false
        ))
        let estopTopo = member.topologySnapshot
        check(estopTopo.members.first(where: \.isLocal)?.emergencyDisplayKind == .localLatched,
              "local DSModel estopEngaged surfaces as localLatched")
        check(estopTopo.members.first(where: \.isHost)?.emergencyDisplayKind == .unknown,
              "remote peer emergency stays unknown when unconfirmed")
    }

    // Preview isolation check: entering preview stops nothing in host, exits back to clean live mode
    let previewSwitch = PracticeRoomState(previewMode: false, bindingOverride: .loopback, port: 0)
    defer { previewSwitch.shutdown() }
    previewSwitch.enterPreviewMode(preset: .v2EmergencyAndStale)
    check(previewSwitch.isPreviewMode && previewSwitch.topologySnapshot.isSimulatedPreview,
          "explicit preview mode marks snapshot as simulated")
    check(previewSwitch.topologySnapshot.members.contains { $0.emergencyDisplayKind == .localLatched }
          && previewSwitch.topologySnapshot.members.contains { $0.emergencyDisplayKind == .remoteLatched }
          && previewSwitch.topologySnapshot.members.contains { $0.emergencyDisplayKind == .staleExpired }
          && previewSwitch.topologySnapshot.members.contains { $0.emergencyDisplayKind == .unknown },
          "v2EmergencyAndStale preset covers all 4 ADR-0031 E-Stop display categories")
    previewSwitch.exitPreviewMode()
    check(!previewSwitch.isPreviewMode && previewSwitch.stage == .entry && previewSwitch.members.isEmpty,
          "exiting preview returns cleanly to empty live entry state")

    // Shut down host and verify member receives close/disable cleanly
    host.leaveRoom()
    let endDeadline = Date().addingTimeInterval(1.5)
    while Date() < endDeadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        member.refreshLiveProjection()
        if member.stage == .entry || memberSafetyDisabled {
            break
        }
    }
    check(member.stage == .entry || member.isHostLostOrStale,
          "closing live host cleanly ends or marks stale on connected member")
}

@MainActor
private func runGeometryAndResponsiveLayoutTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let widths: [CGFloat] = [490, 764, 823, 1163]
    for preset in PracticeRoomSimulationPreset.allCases {
        let sim = PracticeRoomState(previewMode: true)
        sim.createRoom()
        sim.applyPreset(preset)
        let snap = sim.topologySnapshot

        if preset == .oneHostUnassigned {
            check(snap.members.count == 1 && snap.members[0].isHost && snap.members[0].station == nil,
                  "oneHostUnassigned preset has 1 unassigned host (not Red 1)")
        }
        if preset == .sixAllUnassigned {
            check(snap.members.count == 6 && snap.members.allSatisfy { $0.station == nil },
                  "sixAllUnassigned preset places all 6 devices on the dashed circle")
        }
        if preset == .sixFullyAssigned {
            check(snap.members.count == 6 && Set(snap.members.compactMap(\.station)).count == 6,
                  "sixFullyAssigned preset fills Red 1-3 and Blue 1-3 uniquely")
        }
        if preset == .memberPerspective {
            check(!snap.viewerIsHost && !snap.canAssignStations && !snap.canKickMembers,
                  "memberPerspective preset is strictly read-only for station assignment and kicks")
        }
        if preset == .linkDropAndRobotFaults {
            let robotStates = Set(snap.members.map(\.robotState))
            check(robotStates == Set(RoomRobotConnectionState.allCases),
                  "linkDropAndRobotFaults covers all 5 robot connection states")
            check(snap.peerLinks.contains { link in
                link.transports.contains { $0.kind == .ethernet && $0.status == .interrupted } &&
                link.transports.contains { $0.kind == .wifi && $0.status == .connected }
            }, "linkDropAndRobotFaults includes partial link drop (Ethernet dropped while Wi-Fi/BT stay active)")
        }

        for w in widths {
            let layout = RoomTopologyLayout.compute(snapshot: snap, width: w)
            verifyTopologyGeometry(layout, label: "\(preset.rawValue)@\(Int(w))", check: check)
        }
    }

    // Also test 1..6 computer counts (all unassigned) across all widths
    for count in 1...6 {
        let sim = PracticeRoomState(previewMode: true)
        sim.createRoom()
        sim.setSimulatedMemberCount(count)
        check(sim.members.count == count, "setSimulatedMemberCount(\(count)) sets exact member count")
        for w in widths {
            let layout = RoomTopologyLayout.compute(snapshot: sim.topologySnapshot, width: w)
            verifyTopologyGeometry(layout, label: "count\(count)@\(Int(w))", check: check)
        }
    }

    // Responsive Entry Column Alignment Check
    let wideHost = NSHostingView(rootView: PracticeRoomResponsiveColumnsLayout(minColumnWidth: 300, spacing: 16) {
        Color.clear.frame(minHeight: 80)
        Color.clear.frame(minHeight: 160)
    }.frame(width: 800))
    wideHost.layoutSubtreeIfNeeded()
    check(abs(wideHost.fittingSize.width - 800) < 1 && abs(wideHost.fittingSize.height - 160) < 1,
          "responsive 2-column layout fills exact container width and equalizes row height")

    let narrowHost = NSHostingView(rootView: PracticeRoomResponsiveColumnsLayout(minColumnWidth: 300, spacing: 16) {
        Color.clear.frame(height: 80)
        Color.clear.frame(height: 160)
    }.frame(width: 500))
    narrowHost.layoutSubtreeIfNeeded()
    check(abs(narrowHost.fittingSize.width - 500) < 1 && abs(narrowHost.fittingSize.height - 256) < 1,
          "responsive 1-column narrow layout stacks both cards cleanly at full width")
}

@MainActor
private func verifyTopologyGeometry(
    _ layout: RoomTopologyLayout,
    label: String,
    check: @MainActor (@autoclosure () -> Bool, String) -> Void
) {
    for i in 0..<layout.computers.count {
        for j in (i + 1)..<layout.computers.count {
            let a = layout.computers[i]
            let b = layout.computers[j]
            check(!RoomTopologyLayout.rectsOverlap(a.rect, b.rect, padding: 1),
                  "[\(label)] computer cards \(a.member.id) and \(b.member.id) must not overlap")
        }
    }

    for i in 0..<layout.computers.count {
        let a = layout.computers[i]
        for j in 0..<layout.computers.count {
            let b = layout.computers[j]
            check(!RoomTopologyLayout.rectsOverlap(a.rect, b.robotRect, padding: 1),
                  "[\(label)] computer \(a.member.id) and robot \(b.member.id) must not overlap")
            if j > i {
                check(!RoomTopologyLayout.rectsOverlap(a.robotRect, b.robotRect, padding: 1),
                      "[\(label)] robots \(a.member.id) and \(b.member.id) must not overlap")
            }
        }
        if let station = a.member.station {
            if station.isRed {
                check(a.robotRect.maxX < layout.redAllianceRect.minX,
                      "[\(label)] Red robot \(a.member.id) must stay outside (left of) Red Alliance rect")
            } else {
                check(a.robotRect.minX > layout.blueAllianceRect.maxX,
                      "[\(label)] Blue robot \(a.member.id) must stay outside (right of) Blue Alliance rect")
            }
        } else {
            let dist = hypot(a.robotCenter.x - layout.circleCenter.x, a.robotCenter.y - layout.circleCenter.y)
            check(dist > layout.circleRadius + 10,
                  "[\(label)] unassigned robot \(a.member.id) must sit strictly outside the dashed circle")
        }
    }

    for i in 0..<layout.peerLinks.count {
        let pl = layout.peerLinks[i]
        for c in layout.computers {
            check(!RoomTopologyLayout.rectsOverlap(pl.badgeRect, c.rect, padding: 1),
                  "[\(label)] peer badge \(pl.link.id) must not overlap computer \(c.member.id)")
            check(!RoomTopologyLayout.rectsOverlap(pl.badgeRect, c.robotRect, padding: 1),
                  "[\(label)] peer badge \(pl.link.id) must not overlap robot \(c.member.id)")
        }
        for j in (i + 1)..<layout.peerLinks.count {
            let other = layout.peerLinks[j]
            check(!RoomTopologyLayout.rectsOverlap(pl.badgeRect, other.badgeRect, padding: 1),
                  "[\(label)] peer badges \(pl.link.id) and \(other.link.id) must not overlap")
        }
    }
}
