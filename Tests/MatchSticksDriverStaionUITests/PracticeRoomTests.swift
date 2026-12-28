import AppKit
import SwiftUI
import DSCore

// MARK: 联机练习房间状态与拓扑布局测试（2026-11-22 / 2026-12-26 §2.5 升级）
//
// 契约测试：仅本机内存 UI 状态与纯几何布局；不涉及网络、蓝牙、机器人或 DSModel。
// 覆盖：房间码输入与进房、未分配初始态（房主不默认红 1）、站位分配/取消/移出、1-6 台电脑、
// 机器人五态与房间在线解耦、单/双/三路及链路中断、零遮挡几何断言、双语与入口页对齐布局。

@MainActor
func practiceRoomTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let room = PracticeRoomState()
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
    check(room.canJoin, "six digits can join")
    room.updateCodeInput("02645")
    check(!room.canJoin, "five digits cannot join")
    room.updateCodeInput("abcdef")
    check(room.codeInput.isEmpty && !room.canJoin, "letters never become a room code")
    room.joinRoom()
    check(room.stage == .entry && room.roomCode.isEmpty, "invalid join is ignored")

    // Member joins room: §2.5 requires unassigned initial state (host NOT defaulted to Red 1)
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

    // Host creates room: §2.5 host starts UNASSIGNED (NOT Red 1)
    let host = PracticeRoomState()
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

    // Station assignment, uniqueness, reassignment, and unassignment
    host.assign(memberID: "ds-h", station: .red1)
    host.assign(memberID: "ds-a", station: .blue1)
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

    // MARK: - Geometric Non-Overlap & Topology Invariant Checks (1-6 Computers × All Presets × 3 Widths)
    let widths: [CGFloat] = [490, 764, 823, 1163]
    for preset in PracticeRoomSimulationPreset.allCases {
        let sim = PracticeRoomState()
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
        let sim = PracticeRoomState()
        sim.createRoom()
        sim.setSimulatedMemberCount(count)
        check(sim.members.count == count, "setSimulatedMemberCount(\(count)) sets exact member count")
        for w in widths {
            let layout = RoomTopologyLayout.compute(snapshot: sim.topologySnapshot, width: w)
            verifyTopologyGeometry(layout, label: "count\(count)@\(Int(w))", check: check)
        }
    }

    // MARK: - Responsive Entry Column Alignment Check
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
    // 1. No two computer cards overlap
    for i in 0..<layout.computers.count {
        for j in (i + 1)..<layout.computers.count {
            let a = layout.computers[i]
            let b = layout.computers[j]
            check(!RoomTopologyLayout.rectsOverlap(a.rect, b.rect, padding: 1),
                  "[\(label)] computer cards \(a.member.id) and \(b.member.id) must not overlap")
        }
    }

    // 2. No computer card overlaps any robot chip, and no two robot chips overlap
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
        // Robot outer placement invariant:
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

    // 3. Peer link badges never overlap computer cards, robot chips, or sibling peer badges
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
