import SwiftUI
import DSCore

struct PracticeRoomView: View {
    @Bindable var room: PracticeRoomState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                modeHeaderBanner
                alertBanners
                switch room.stage {
                case .entry:
                    entry
                case .connecting:
                    connecting
                case .lobby:
                    lobby
                case .armed, .running:
                    running
                case .finished:
                    finished
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Mode Header & Honest Capability Boundary

    private var modeHeaderBanner: some View {
        HStack(alignment: .center, spacing: 10) {
            if room.isPreviewMode {
                DSBadge(text: tr("模拟预览（隔离数据）"), color: DSTheme.warning, symbol: "sparkles")
                Text(tr("仅演示未接入协议的未分配圆圈、多系统与四态急停；不建立网络或蓝牙连接，不影响本机机器人控制。"))
                    .font(.caption)
                    .foregroundStyle(DSTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(tr("退出模拟预览")) {
                    room.exitPreviewMode()
                }
                .buttonStyle(DSActionStyle())
            } else {
                DSBadge(text: tr("局域网实时联机"), color: DSTheme.accent, symbol: "network")
                Text(tr("已接入 DSCore 真实局域网房间与本机机器人/急停只读观测（端口 19795）；多路/蓝牙与同步自动使能仍按 ADR-0030/0031 分阶段接入。"))
                    .font(.caption)
                    .foregroundStyle(DSTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var alertBanners: some View {
        if let err = room.errorBanner {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(DSTheme.danger)
                Text(err)
                    .font(.system(size: 12))
                    .foregroundStyle(DSTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(tr("知道了")) { room.dismissBanners() }
                    .buttonStyle(DSActionStyle())
            }
            .padding(10)
            .background(DSTheme.danger.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.danger.opacity(0.4)))
        }
        if let notice = room.statusBanner {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(DSTheme.warning)
                Text(notice)
                    .font(.system(size: 12))
                    .foregroundStyle(DSTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(tr("知道了")) { room.dismissBanners() }
                    .buttonStyle(DSActionStyle())
            }
            .padding(10)
            .background(DSTheme.warning.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DSTheme.warning.opacity(0.4)))
        }
    }

    // MARK: - Entry (Real LAN Room + Isolated Preview Teaser)

    private var entry: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !room.isPreviewMode {
                identityAndInterfacePanel
            }
            PracticeRoomResponsiveColumnsLayout(minColumnWidth: 300, spacing: 16) {
                createRoomPanel
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                joinRoomPanel
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !room.isPreviewMode {
                previewTeaserPanel
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var identityAndInterfacePanel: some View {
        DSPanel(
            title: tr("本机信息与比赛网卡"),
            subtitle: tr("房间通信独立于机器人控制与 Radio 配置，不修改任何 Radio 参数（端口 19795）。")
        ) {
            PracticeRoomResponsiveColumnsLayout(minColumnWidth: 280, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(tr("本机显示名"))
                        .font(.system(size: 12, weight: .medium))
                    TextField(tr("例如 Team 1234"), text: displayNameBinding)
                        .textFieldStyle(DSTextFieldStyle())
                    if !room.isValidDisplayName {
                        Text(tr("显示名不能为空，最多 32 字节且不含控制字符。"))
                            .font(.caption)
                            .foregroundStyle(DSTheme.danger)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(tr("比赛网卡"))
                            .font(.system(size: 12, weight: .medium))
                        Spacer(minLength: 8)
                        Button {
                            room.refreshInterfaces()
                        } label: {
                            Label(tr("刷新网卡"), systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(DSActionStyle())
                    }
                    DSSelectControl<String>(
                        title: tr("比赛网卡"),
                        selection: Binding(
                            get: { room.selectedInterfaceName },
                            set: { room.selectInterface($0) }
                        ),
                        options: [DSSelectOption(value: "", label: tr("自动（按系统路由）"))] + room.availableInterfaces.map {
                            DSSelectOption(value: $0.name, label: "\($0.name) (\($0.address))")
                        }
                    )
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }

    private var createRoomPanel: some View {
        DSPanel(
            title: tr("创建房间"),
            subtitle: room.isPreviewMode
                ? tr("由本机担任房主；创建后立即进入本地大厅。")
                : tr("由本机担任房主并在局域网开放房间（端口 19795）。")
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text(room.isPreviewMode
                    ? tr("仅在本机生成房间码，不建立网络连接。房主与新成员均从「未分配」圆圈开始。")
                    : tr("将生成真实 6 位数字房间码（保留前导零），其他 DS 可在局域网凭码发现或手填本机 IP 加入。"))
                    .font(.system(size: 12))
                    .foregroundStyle(DSTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    room.createRoom()
                } label: {
                    Label(tr("创建练习房间"), systemImage: "plus")
                }
                .buttonStyle(DSActionStyle(color: DSTheme.accent, prominent: true))
                .disabled(!room.isPreviewMode && !room.isValidDisplayName)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var joinRoomPanel: some View {
        DSPanel(
            title: tr("加入房间"),
            subtitle: room.isPreviewMode
                ? tr("输入房主提供的六位数字房间码。")
                : tr("输入房主提供的 6 位数字房间码，搜索局域网或手填房主 IP。")
        ) {
            VStack(alignment: .leading, spacing: 10) {
                TextField(tr("六位数字房间码"), text: codeInputBinding)
                    .textFieldStyle(DSTextFieldStyle())
                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .onSubmit(submitJoin)
                HStack(spacing: 8) {
                    Text(tr("已输入 %d/6 位", room.codeInput.count))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(DSTheme.textSecondary)
                    Spacer(minLength: 8)
                    Text(joinStatusText)
                        .font(.caption)
                        .foregroundStyle(joinStatusColor)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !room.isPreviewMode {
                    HStack(spacing: 8) {
                        Button {
                            room.startDiscovery()
                        } label: {
                            Label(tr("搜索房间"), systemImage: "magnifyingglass")
                        }
                        .disabled(room.codeInput.count != 6 || room.discoveryRunning)

                        if room.discoveryRunning {
                            Button(tr("停止搜索")) {
                                room.cancelDiscovery()
                            }
                            DSBadge(text: tr("查房中…"), color: DSTheme.accent)
                        }
                    }

                    if !room.discoveryHits.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(tr("已发现的房主"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DSTheme.textSecondary)
                            ForEach(room.discoveryHits, id: \.self) { hit in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(hit.hostName).font(.system(size: 12, weight: .semibold))
                                        Text("\(hit.roomCode.rawValue) · \(hit.address):\(hit.port)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(DSTheme.textSecondary)
                                    }
                                    Spacer(minLength: 8)
                                    Button(tr("加入此房间")) {
                                        room.joinRoom(hit: hit)
                                    }
                                    .buttonStyle(DSActionStyle(color: DSTheme.accent, prominent: true))
                                    .disabled(!room.isValidDisplayName)
                                }
                                .padding(8)
                                .background(DSTheme.surface, in: RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DSTheme.line))
                            }
                        }
                    } else if room.discoveryCompletedEmpty {
                        Text(tr("未在局域网找到该房间，可重试搜索或在下方手动填写房主 IP。"))
                            .font(.caption)
                            .foregroundStyle(DSTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(tr("手动填写房主 IP（可选兜底）"))
                            .font(.caption.weight(.medium))
                        TextField(tr("例如 192.168.1.20"), text: hostAddressBinding)
                            .textFieldStyle(DSTextFieldStyle())
                            .font(.system(size: 12, design: .monospaced))
                        if !room.isValidHostAddress {
                            Text(tr("房主 IP 必须是合法的 IPv4 地址。"))
                                .font(.caption)
                                .foregroundStyle(DSTheme.danger)
                        }
                    }
                }

                Button(action: submitJoin) {
                    Label(tr("加入房间"), systemImage: "arrow.right.to.line")
                }
                .buttonStyle(DSActionStyle(color: DSTheme.accent, prominent: room.canJoin))
                .disabled(!room.canJoin)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var previewTeaserPanel: some View {
        DSPanel(
            title: tr("新版可视化布局预览（模拟数据）"),
            subtitle: tr("查看未分配虚线圆圈、多系统图标、机器人外侧链路、三路通信与四态急停的隔离演示；不影响真实联机或机器人控制。")
        ) {
            HStack {
                Spacer(minLength: 0)
                Button {
                    room.enterPreviewMode()
                } label: {
                    Label(tr("打开模拟预览"), systemImage: "person.3")
                }
                .buttonStyle(DSActionStyle())
            }
        }
    }

    // MARK: - Connecting

    private var connecting: some View {
        DSPanel(
            title: tr("正在加入房间…"),
            subtitle: tr("等待房主确认入房，期间本机保持失能。")
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    DSBadge(text: "\(tr("房间码")) \(room.roomCode)", color: DSTheme.accent)
                    if !room.boundEndpointDescription.isEmpty {
                        DSBadge(text: room.boundEndpointDescription, color: DSTheme.textSecondary)
                    }
                }
                leaveButton
            }
        }
    }

    // MARK: - Lobby

    private var lobby: some View {
        VStack(alignment: .leading, spacing: 16) {
            roomHeaderAndActionsPanel
            topologyPanel
            membersManagementPanel
            lobbyDetails
            if room.isPreviewMode {
                demoPanel
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var roomHeaderAndActionsPanel: some View {
        DSPanel(title: tr("练习房间")) {
            VStack(alignment: .leading, spacing: 14) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 16) {
                        roomCodeHeader
                        Spacer(minLength: 12)
                        leaveButton
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        roomCodeHeader
                        leaveButton
                    }
                }
                Divider()
                localSummary
                Divider()
                lobbyActions
            }
        }
    }

    private var topologyPanel: some View {
        DSPanel(
            title: tr("房间拓扑与联盟站位"),
            subtitle: room.isPreviewMode
                ? tr("展示未分配虚线圆圈、红蓝联盟区域、机器人外侧连接与多路电脑间链路（当前为本地模拟预览）。")
                : tr("直观展示当前房间成员、联盟分配与实际连接状态；未接入协议的远端机器人与多路细节按未知/实况显示。")
        ) {
            PracticeRoomTopologyView(
                snapshot: room.topologySnapshot,
                onAssignStation: { memberID, station in
                    room.assign(memberID: memberID, station: station)
                },
                onKickMember: { memberID in
                    room.kickMember(memberID: memberID)
                },
                onCycleSimulatedRobot: room.isPreviewMode ? { memberID in
                    room.cycleSimulatedRobotState(memberID: memberID)
                } : nil,
                onToggleSimulatedTransport: room.isPreviewMode ? { linkID, kind in
                    room.toggleSimulatedPeerTransport(linkID: linkID, kind: kind)
                } : nil
            )
        }
    }

    private var membersManagementPanel: some View {
        DSPanel(
            title: tr("成员与站位"),
            subtitle: room.isPreviewMode
                ? tr("房主可在大厅中分配或取消站位、移出成员；其他 DS 只读。")
                : tr("房主可在大厅中分配站位或移出成员；其他 DS 只读。")
        ) {
            VStack(spacing: 0) {
                ForEach(Array(room.members.enumerated()), id: \.element.id) { index, member in
                    memberRow(member)
                    if index < room.members.count - 1 {
                        Divider()
                    }
                }
            }
        }
    }

    private var roomCodeHeader: some View {
        let topo = room.topologySnapshot
        return VStack(alignment: .leading, spacing: 6) {
            PracticeRoomBadgeFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                Text(tr("房间码"))
                    .font(.system(size: 12))
                    .foregroundStyle(DSTheme.textSecondary)
                    .padding(.vertical, 3)
                DSBadge(text: room.isHost ? tr("房主") : tr("参赛队员"),
                        color: DSTheme.accent,
                        symbol: room.isHost ? "crown.fill" : "person.fill")
                if !room.isPreviewMode {
                    if !room.liveLinkSummary.isEmpty {
                        DSBadge(text: room.liveLinkSummary, color: room.isHostLostOrStale ? DSTheme.warning : DSTheme.success)
                    }
                    DSBadge(
                        text: topo.protocolKind == .msrmV2 ? tr("MSRM v2 房间") : tr("MSRM v1 房间"),
                        color: DSTheme.textSecondary
                    )
                    if !room.boundEndpointDescription.isEmpty {
                        DSBadge(text: room.boundEndpointDescription, color: DSTheme.textSecondary)
                    }
                } else if topo.protocolKind == .msrmV2 {
                    DSBadge(text: tr("MSRM v2 房间"), color: DSTheme.textSecondary)
                }
                if topo.isStale {
                    DSBadge(text: tr("数据已过期"), color: DSTheme.warning, symbol: "exclamationmark.triangle.fill")
                } else if topo.hasStaleRemoteEvidence {
                    DSBadge(
                        text: PracticeRoomL10n.text(PracticeRoomL10n.staleRemoteEvidence),
                        color: DSTheme.warning,
                        symbol: "clock.badge.exclamationmark"
                    )
                }
            }
            Text(room.roomCode)
                .font(.system(size: 34, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("房间码"))
        .accessibilityValue(room.roomCode)
    }

    private var localSummary: some View {
        Group {
            if let local = room.localMember {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text(tr("本机 DS"))
                            .font(.system(size: 12))
                            .foregroundStyle(DSTheme.textSecondary)
                        RoomPlatformGlyphView(platform: local.platform, size: 14)
                        Text(local.name)
                            .font(.system(size: 18, weight: .semibold))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        if local.isHost {
                            DSBadge(text: tr("房主"), color: DSTheme.accent, symbol: "crown.fill")
                        }
                        DSBadge(text: tr("本机"), color: DSTheme.accent)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            stationBadge(local.station, member: local)
                            readyBadge(local)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            stationBadge(local.station, member: local)
                            readyBadge(local)
                        }
                    }
                }
            } else {
                Text(tr("未加入房间。"))
                    .font(.system(size: 12))
                    .foregroundStyle(DSTheme.textSecondary)
            }
        }
    }

    private func memberRow(_ member: PracticeRoomMember) -> some View {
        let topo = room.topologySnapshot
        let isLocal = room.localMember?.id == member.id
        let hasStaleEvidence = member.hasStaleRemoteEvidence(localMemberID: room.localMemberID)
        let emergencyKind = member.emergencyDisplayKind
        let isLatched = emergencyKind == .localLatched || emergencyKind == .remoteLatched

        return HStack(alignment: .center, spacing: 12) {
            PracticeRoomBadgeFlowLayout(horizontalSpacing: 6, verticalSpacing: 4) {
                HStack(spacing: 6) {
                    RoomPlatformGlyphView(platform: member.platform, size: 13)
                    Text(member.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(member.platform.shortLabel)
                        .font(.caption)
                        .foregroundStyle(DSTheme.textSecondary)
                }
                .padding(.vertical, 2)
                if member.isHost {
                    DSBadge(text: tr("房主"), color: DSTheme.accent, symbol: "crown.fill")
                }
                if isLocal {
                    DSBadge(text: tr("本机"), color: DSTheme.accent)
                }
                if member.isSimulated {
                    DSBadge(text: tr("模拟"), color: DSTheme.warning, symbol: "sparkles")
                }
                if member.presenceState == .offline {
                    DSBadge(text: tr("房间离线"), color: DSTheme.warning)
                } else if member.presenceState == .unknown {
                    DSBadge(text: tr("在线状态未知"), color: DSTheme.textSecondary)
                }
                if isLatched {
                    DSBadge(text: tr("急停"), color: DSTheme.danger, symbol: "exclamationmark.octagon.fill")
                } else if hasStaleEvidence {
                    let staleText = (!topo.isStale && !member.presenceStale)
                        ? PracticeRoomL10n.text(PracticeRoomL10n.staleRemoteEvidence)
                        : tr("数据已过期")
                    DSBadge(text: staleText, color: DSTheme.warning, symbol: "clock.badge.exclamationmark")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            memberStation(member)
            readyBadge(member)
            if room.isHost, !member.isHost {
                Button(tr("移出")) {
                    room.kickMember(memberID: member.id)
                }
                .buttonStyle(DSActionStyle(color: DSTheme.danger))
            }
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func memberStation(_ member: PracticeRoomMember) -> some View {
        let allowUnassign = room.topologySnapshot.canUnassignStations
        if room.isHost {
            HStack(spacing: 8) {
                stationDot(member.station)
                DSSelectControl<Int>(
                    title: tr("%@ 联盟站位", member.name),
                    selection: Binding(
                        get: { member.station.map { Int($0.rawValue) } ?? -1 },
                        set: { raw in
                            let station = raw < 0 ? nil : AllianceStation(rawValue: UInt8(raw))
                            room.assign(memberID: member.id, station: station)
                        }
                    ),
                    options: (allowUnassign || member.station == nil ? [DSSelectOption(value: -1, label: tr("未分配"), isEnabled: allowUnassign)] : [])
                    + AllianceStation.allCases.map { station in
                        if let owner = room.stationOwner(for: station, excluding: member.id) {
                            return DSSelectOption(
                                value: Int(station.rawValue),
                                label: tr("%@ · 已由 %@ 使用", stationLabel(station), owner.name),
                                isEnabled: false
                            )
                        }
                        return DSSelectOption(value: Int(station.rawValue), label: stationLabel(station))
                    }
                )
            }
            .frame(minWidth: 170, maxWidth: 240)
        } else {
            HStack(spacing: 6) {
                stationDot(member.station)
                Text(stationLabel(member.station))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(stationColor(member.station))
                    .lineLimit(2)
            }
        }
    }

    private func stationDot(_ station: AllianceStation?) -> some View {
        Circle()
            .fill(stationColor(station))
            .frame(width: 9, height: 9)
            .accessibilityHidden(true)
    }

    private var lobbyActions: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    readyButton
                    hostStartControls
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 10) {
                    readyButton
                    hostStartControls
                }
            }
            if !room.isPreviewMode {
                Text(tr("本机房间就绪状态已接入真实协议；自动使能同步开赛在 SwiftUI 端未启用，机器人的使能与急停完全由底部本机安全栏裁决。"))
                    .font(.caption)
                    .foregroundStyle(DSTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if room.isHost {
                VStack(alignment: .leading, spacing: 3) {
                    Text(tr("本轮参赛：%d 台 DS", room.readyParticipants.count))
                        .font(.caption)
                        .foregroundStyle(DSTheme.textSecondary)
                    if room.readyParticipants.isEmpty {
                        Text(tr("还没有 DS 准备"))
                            .font(.caption)
                            .foregroundStyle(DSTheme.textSecondary)
                    } else {
                        Text(room.readyParticipants.map(\.name).joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(DSTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var readyButton: some View {
        let isStale = room.isHostLostOrStale || room.topologySnapshot.isStale
        let isLocalReady = !isStale && (room.localMember?.isReady == true)
        return Button {
            room.toggleLocalReady()
        } label: {
            Label(isLocalReady ? tr("取消准备") : tr("准备就绪"),
                  systemImage: isLocalReady ? "xmark.circle" : "checkmark.circle")
        }
        .buttonStyle(DSActionStyle(color: DSTheme.success, prominent: !isLocalReady))
        .disabled(room.localMember == nil || isStale)
    }

    @ViewBuilder
    private var hostStartControls: some View {
        if room.isPreviewMode {
            if room.isHost {
                Button {
                    room.startMatch()
                } label: {
                    Label(tr("开始比赛"), systemImage: "flag.checkered")
                }
                .buttonStyle(DSActionStyle(color: DSTheme.success, prominent: true))
                .disabled(!room.canStart)
            } else if room.localMember?.isReady == true {
                Text(tr("等待房主开始"))
                    .font(.system(size: 12))
                    .foregroundStyle(DSTheme.textSecondary)
            }
        }
    }

    private var lobbyDetails: some View {
        Group {
            if room.isHost {
                PracticeRoomResponsiveColumnsLayout(minColumnWidth: 340, spacing: 16) {
                    schedulePanel.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    permissionsPanel.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                schedulePanel
            }
        }
    }

    private var schedulePanel: some View {
        DSPanel(title: tr("共同比赛时间表"),
                subtitle: tr("全房间共用同一组时长；获授权的 DS 可修改对应阶段。")) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(PracticeRoomPhase.allCases) { phase in
                    scheduleRow(phase)
                }
                if room.isPreviewMode {
                    Text(tr("时间表仅保存在本机内存，不会发送给其他 DS。"))
                        .font(.caption)
                        .foregroundStyle(DSTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func scheduleRow(_ phase: PracticeRoomPhase) -> some View {
        let editable = room.canEdit(phase: phase)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                phaseLabel(phase)
                Spacer(minLength: 8)
                scheduleStepper(phase)
                if !editable {
                    readOnlyLabel
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                phaseLabel(phase)
                HStack(spacing: 10) {
                    scheduleStepper(phase)
                    if !editable {
                        readOnlyLabel
                    }
                }
            }
        }
    }

    private func phaseLabel(_ phase: PracticeRoomPhase) -> some View {
        Text(phaseTitle(phase))
            .font(.system(size: 13, weight: .medium))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func scheduleStepper(_ phase: PracticeRoomPhase) -> some View {
        let editable = room.canEdit(phase: phase)
        let seconds = room.duration(for: phase)
        return Stepper(value: durationBinding(phase), in: 1...999) {
            Text(tr("%d 秒", seconds))
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
        }
        .disabled(!editable)
    }

    private var readOnlyLabel: some View {
        Text(tr("只读"))
            .font(.caption)
            .foregroundStyle(DSTheme.textSecondary)
            .accessibilityHidden(true)
    }

    private var permissionsPanel: some View {
        DSPanel(title: tr("按 DS 授权"),
                subtitle: tr("仅房主可为每台 DS 授予阶段时长编辑权限。")) {
            VStack(alignment: .leading, spacing: 12) {
                if permissionTargets.isEmpty {
                    Text(tr("房间中还没有其他 DS。"))
                        .font(.system(size: 12))
                        .foregroundStyle(DSTheme.textSecondary)
                } else {
                    Text(tr("选择要授权的 DS"))
                        .font(.system(size: 12, weight: .medium))
                    DSSelectControl(
                        title: tr("选择要授权的 DS"),
                        selection: Binding(
                            get: { room.permissionMemberID },
                            set: { room.selectPermissionMember(memberID: $0) }
                        ),
                        options: permissionTargets.map {
                            DSSelectOption(value: $0.id, label: $0.name)
                        }
                    )
                    Divider()
                    if let target = permissionTarget {
                        Text(tr("允许此 DS 修改："))
                            .font(.system(size: 12))
                            .foregroundStyle(DSTheme.textSecondary)
                        ForEach(PracticeRoomPhase.allCases) { phase in
                            let binding = permissionBinding(phase, memberID: target.id)
                            Toggle(isOn: binding) {
                                Text(phaseTitle(phase))
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var demoPanel: some View {
        if room.isPreviewMode && (room.stage == .lobby || room.stage == .running) {
            DSPanel(title: tr("本地演示控制"),
                    subtitle: tr("仅推进本机界面，不会连接、使能或控制任何机器人。")) {
                if room.stage == .running {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            Button {
                                room.advanceDemo()
                            } label: {
                                Label(tr("推进阶段"), systemImage: "forward.end")
                            }
                            Button {
                                room.finishDemo()
                            } label: {
                                Label(tr("结束演示"), systemImage: "flag.checkered")
                            }
                        }
                        Text(tr("演示不会推进机器人控制环，也不会改变真实使能状态。"))
                            .font(.caption)
                            .foregroundStyle(DSTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(tr("模拟场景"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(DSTheme.textSecondary)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), spacing: 8)], alignment: .leading, spacing: 8) {
                                ForEach(PracticeRoomSimulationPreset.allCases) { preset in
                                    Button(preset.title) {
                                        room.applyPreset(preset)
                                    }
                                    .buttonStyle(DSActionStyle(
                                        color: room.activePreset == preset ? DSTheme.accent : DSTheme.textPrimary,
                                        prominent: room.activePreset == preset
                                    ))
                                }
                            }
                        }

                        HStack(spacing: 8) {
                            Text(tr("电脑数量"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(DSTheme.textSecondary)
                            ForEach(1...6, id: \.self) { count in
                                Button(tr("%d 台", count)) {
                                    room.setSimulatedMemberCount(count)
                                }
                                .buttonStyle(DSActionStyle(
                                    color: room.members.count == count ? DSTheme.accent : DSTheme.textPrimary,
                                    prominent: room.members.count == count
                                ))
                            }
                        }

                        Divider()

                        if !room.isHost, room.localMember?.isReady == true {
                            Button {
                                room.simulateHostStart()
                            } label: {
                                Label(tr("模拟房主开始"), systemImage: "play.circle")
                            }
                        } else {
                            Text(room.isHost
                                ? tr("房主使用正式的开始按钮。")
                                : tr("准备就绪后可模拟房主开始。"))
                                .font(.system(size: 12))
                                .foregroundStyle(DSTheme.textSecondary)
                        }
                    }
                }
            }
        }
    }

    private var running: some View {
        VStack(alignment: .leading, spacing: 16) {
            DSPanel(title: tr("比赛进行中")) {
                VStack(alignment: .leading, spacing: 14) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 16) {
                            runningMetrics
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            runningMetrics
                        }
                    }
                    Divider()
                    Text(tr("参赛 DS"))
                        .font(.system(size: 12, weight: .semibold))
                    VStack(spacing: 0) {
                        ForEach(Array(room.participants.enumerated()), id: \.element.id) { index, member in
                            participantRow(member)
                            if index < room.participants.count - 1 {
                                Divider()
                            }
                        }
                    }
                    HStack(spacing: 12) {
                        roomCodeLine
                        Spacer(minLength: 12)
                        leaveButton
                    }
                }
            }
            topologyPanel
            if room.isPreviewMode {
                demoPanel
            }
        }
    }

    @ViewBuilder
    private var runningMetrics: some View {
        DSMetric(title: tr("当前阶段"),
                 value: phaseTitle(room.currentPhase),
                 symbol: "flag.fill",
                 color: DSTheme.accent)
        DSMetric(title: tr("剩余时间"),
                 value: clock(room.remainingSeconds),
                 symbol: "timer")
        DSMetric(title: tr("参赛 DS"),
                 value: String(room.participants.count),
                 symbol: "person.3")
    }

    private func participantRow(_ member: PracticeRoomMember) -> some View {
        HStack(alignment: .center, spacing: 10) {
            RoomPlatformGlyphView(platform: member.platform, size: 13)
            Text(member.name)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if member.isHost {
                DSBadge(text: tr("房主"), color: DSTheme.accent, symbol: "crown.fill")
            }
            if room.localMember?.id == member.id {
                DSBadge(text: tr("本机"), color: DSTheme.accent)
            }
            Spacer(minLength: 8)
            stationBadge(member.station, member: member)
        }
        .padding(.vertical, 8)
    }

    private var finished: some View {
        VStack(alignment: .leading, spacing: 16) {
            DSPanel(title: room.isPreviewMode ? tr("预览已结束") : tr("本轮已结束")) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(tr("房间保留，可重新准备下一轮。"))
                        .font(.system(size: 12))
                        .foregroundStyle(DSTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    roomCodeLine
                    HStack(spacing: 12) {
                        if room.isPreviewMode || room.isHost {
                            Button {
                                room.returnToLobby()
                            } label: {
                                Label(tr("返回大厅"), systemImage: "arrow.uturn.backward")
                            }
                            .buttonStyle(DSActionStyle(color: DSTheme.accent, prominent: true))
                        }
                        Spacer(minLength: 12)
                        leaveButton
                    }
                }
            }
            topologyPanel
        }
    }

    private var roomCodeLine: some View {
        HStack(spacing: 6) {
            Text(tr("房间码"))
                .font(.system(size: 12))
                .foregroundStyle(DSTheme.textSecondary)
            Text(room.roomCode)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .monospacedDigit()
        }
    }

    private var leaveButton: some View {
        Button {
            room.leaveRoom()
        } label: {
            Label(room.isHost && !room.isPreviewMode ? tr("关闭房间") : tr("离开房间"),
                  systemImage: "rectangle.portrait.and.arrow.right")
        }
    }

    private var displayNameBinding: Binding<String> {
        Binding(
            get: { room.displayNameInput },
            set: { room.updateDisplayName($0) }
        )
    }

    private var hostAddressBinding: Binding<String> {
        Binding(
            get: { room.hostAddressInput },
            set: { room.updateHostAddressInput($0) }
        )
    }

    private var codeInputBinding: Binding<String> {
        Binding(
            get: { room.codeInput },
            set: { room.updateCodeInput($0) }
        )
    }

    private func durationBinding(_ phase: PracticeRoomPhase) -> Binding<Int> {
        Binding(
            get: { room.duration(for: phase) },
            set: { room.setDuration($0, for: phase) }
        )
    }

    private func permissionBinding(_ phase: PracticeRoomPhase, memberID: String) -> Binding<Bool> {
        Binding(
            get: { room.editPermissions[memberID, default: []].contains(phase) },
            set: { room.setPermission($0, memberID: memberID, phase: phase) }
        )
    }

    private var permissionTargets: [PracticeRoomMember] {
        room.members.filter { !$0.isHost }
    }

    private var permissionTarget: PracticeRoomMember? {
        guard let member = room.members.first(where: { $0.id == room.permissionMemberID }) else {
            return nil
        }
        return member.isHost ? nil : member
    }

    private func submitJoin() {
        guard room.canJoin else { return }
        room.joinRoom()
    }

    private var joinStatusText: String {
        if room.codeInput.count == 6 {
            return room.canJoin ? tr("可以加入") : tr("请先搜索或填写房主 IP")
        }
        return tr("还需 %d 位数字", max(0, 6 - room.codeInput.count))
    }

    private var joinStatusColor: Color {
        room.canJoin ? DSTheme.success : DSTheme.textSecondary
    }

    private func stationBadge(_ station: AllianceStation?, member: PracticeRoomMember) -> some View {
        DSBadge(
            text: stationLabel(station),
            color: stationColor(station),
            symbol: station == nil ? "circle.dashed" : "flag.fill"
        )
    }

    private func readyBadge(_ member: PracticeRoomMember) -> some View {
        let isReady = !room.topologySnapshot.isStale && member.isReady
        return DSBadge(
            text: isReady ? tr("已准备") : tr("未准备"),
            color: isReady ? DSTheme.success : DSTheme.textSecondary,
            symbol: isReady ? "checkmark.circle.fill" : "circle"
        )
    }

    private func stationColor(_ station: AllianceStation?) -> Color {
        guard let station else { return DSTheme.textSecondary }
        return DSTheme.allianceColor(for: station)
    }

    private func stationLabel(_ station: AllianceStation?) -> String {
        guard let station else { return tr("未分配") }
        return "\(station.isRed ? tr("红") : tr("蓝")) \(station.number)"
    }

    private func phaseTitle(_ phase: PracticeRoomPhase) -> String {
        switch phase {
        case .auto: return tr("自动阶段")
        case .transition: return tr("过渡阶段")
        case .teleop: return tr("遥控阶段")
        }
    }

    private func clock(_ seconds: Int) -> String {
        String(format: "%d:%02d", max(0, seconds) / 60, max(0, seconds) % 60)
    }
}
