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
