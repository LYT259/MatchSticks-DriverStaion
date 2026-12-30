"""场景矩阵与门禁登记。

门禁分两类，报告里分别标注，不混用：
  - ADR-0030 的量化 Go / No-Go 门禁：蓝牙原型 Stage P1–P2 的实机评估线，出处与适用前提照原文保留；
    对 MSRM v2 的以太网 / Wi-Fi 链路只能当参考线，不能写成「正式网络参数已核定」。
  - 实验参数：心跳周期、证明寿命、失联时限这些 ADR-0031 明确「不预设正式值」的量。工具不替用户定值，
    每份计划必须显式带着它们，并写明来源、适用范围与是否已核定。
安全失败（severe）优先级最高：别的指标全过也不能把它盖成通过。
"""
from __future__ import annotations

from .model import LINK_KINDS

ALL = list(LINK_KINDS)

# ---- ADR-0030 门禁（原文见 docs/decisions/0030-multiplayer-room-bluetooth-prototype.md「量化 Go / No-Go 门禁」）----
GATES = [
    {"id": "G0030-1", "title": "六机并发稳定度", "rule": "1 房主 + 5 成员连续运行 30 分钟且不少于 20 局，0 次非预期断链，0 次帧损坏漏检",
     "source": "ADR-0030 门禁表第 1 行", "scope": "蓝牙原型 Stage P2 实机评估", "basis": "adr0030-gate",
     "caveat": "对 MSRM v2 以太网 / Wi-Fi 链路仅作参考线"},
    {"id": "G0030-2", "title": "全员同步极差（max − min）", "rule": "起跑、Transition、Teleop、结束四切点 P95 ≤ 250 ms，Max ≤ 350 ms",
     "source": "ADR-0030 门禁表第 2 行", "scope": "蓝牙原型 Stage P2 实机评估", "basis": "adr0030-gate",
     "caveat": "需要可核实的时间对齐；P95 与 Max 取自同一批局的逐局极差"},
    {"id": "G0030-3", "title": "六码发现耗时", "rule": "周边至少 10 台无关 BLE 设备干扰下，20 次冷启动发现 P95 ≤ 3.0 s",
     "source": "ADR-0030 门禁表第 3 行", "scope": "蓝牙原型 Stage P1–P2", "basis": "adr0030-gate", "caveat": "前提是干扰设备数量如实记录"},
    {"id": "G0030-4", "title": "安全停机与断链时延", "rule": "本机 Return / Space ≤ 20 ms；房主主动中止或关房 ≤ 100 ms；无线硬断链或关蓝牙 100% ≤ 5.5 s 触发 disableAndAbort 且之后零误使能",
     "source": "ADR-0030 门禁表第 4 行", "scope": "蓝牙原型；本机停机部分与传输无关", "basis": "adr0030-gate",
     "caveat": "本机段全部在同一台机器的时钟上量；5.5 s 一线针对无线硬断链"},
    {"id": "G0030-5", "title": "单播防泄漏", "rule": "抓包与旁观端日志核验 0 字节 resumeToken 跨成员泄漏",
     "source": "ADR-0030 门禁表第 5 行", "scope": "蓝牙原型 Stage P2", "basis": "adr0030-gate", "caveat": "需要抓包或旁观端审计文件"},
    {"id": "G0030-6", "title": "50Hz Wi-Fi 链路共存", "rule": "叠加 6 机 5Hz 武装倒数时，各 DS 的 50Hz 机器人 UDP 保持 ≥ 49.5 Hz、0 看门狗、0 连续丢包超时",
     "source": "ADR-0030 门禁表第 6 行", "scope": "蓝牙原型 Stage P2 压测", "basis": "adr0030-gate", "caveat": "2.4GHz 与 5GHz 分开对照"},
    {"id": "G0030-7", "title": "许可证与免 root", "rule": "全链路 0 个 GPL / AGPL 库链接；Linux 非 root 路径可复现",
     "source": "ADR-0030 门禁表第 7 行", "scope": "构建与安装", "basis": "adr0030-gate", "caveat": "不由本工具从证据判定"},
]

# ---- 实验参数（ADR-0031 明确不预设正式值；这里只是带来源的显式实验值）----
DEFAULT_PARAMS = {
    "heartbeatIntervalMs": {"value": 1000, "source": "ADR-0017 §4 heartbeatInterval 暂定默认值", "ratified": False},
    "proofLifetimeMs": {"value": 2500, "source": "ADR-0031 §4：须大于心跳周期、小于对端失联时限；无生产默认值，本工具取实验值",
                        "ratified": False},
    "peerTimeoutMs": {"value": 5000, "source": "ADR-0017 §4 memberTimeout / hostTimeout 暂定默认值", "ratified": False},
    "stateConfirmationTimeoutMs": {"value": 2000, "source": "MSRM v2 P2 Aggregator.Timings.stateConfirmationTimeout：须大于心跳周期；无生产默认值，本工具取两个心跳周期",
                                   "ratified": False},
    "allLinksLostDisableLimitMs": {"value": 5500, "source": "ADR-0030 门禁「无线硬断链或关蓝牙 100% ≤ 5.5 s 触发 disableAndAbort」",
                                   "basis": "adr0030-gate", "ratified": True},
    "localStopLimitMs": {"value": 20, "source": "ADR-0030 门禁「本机 Return / Space ≤ 20 ms」", "basis": "adr0030-gate", "ratified": True},
    "hostAbortLimitMs": {"value": 100, "source": "ADR-0030 门禁「房主主动中止或关房 ≤ 100 ms」", "basis": "adr0030-gate", "ratified": True},
    "syncSpreadP95LimitMs": {"value": 250, "source": "ADR-0030 门禁「四切点 P95 ≤ 250 ms」", "basis": "adr0030-gate", "ratified": True},
    "syncSpreadMaxLimitMs": {"value": 350, "source": "ADR-0030 门禁「Max ≤ 350 ms」", "basis": "adr0030-gate", "ratified": True},
    "minMatches": {"value": 20, "source": "ADR-0030「不少于 20 局」", "basis": "adr0030-gate", "ratified": True},
    "minDurationMinutes": {"value": 30, "source": "ADR-0030「连续运行 30 分钟」", "basis": "adr0030-gate", "ratified": True},
    "controlPacketMaxGapMs": {"value": 1000, "source": "沿用 5A room-bench NoEnableCheck 的 1 s 空档容差（控制环 20 ms 一拍）", "ratified": False},
    "timingToleranceMs": {"value": 100, "source": "本工具的实验容差：同机时限类读数（超时判失联、状态确认期限）允许的调度抖动；未核定", "ratified": False},
    "discoveryP95LimitMs": {"value": 3000, "source": "ADR-0030 门禁「20 次冷启动发现 P95 ≤ 3.0 s」", "basis": "adr0030-gate", "ratified": True},
    "discoveryColdStarts": {"value": 20, "source": "ADR-0030「20 次冷启动」", "basis": "adr0030-gate", "ratified": True},
    "discoveryMinInterferers": {"value": 10, "source": "ADR-0030「周边至少 10 台无关 BLE 设备干扰下」", "basis": "adr0030-gate", "ratified": True},
    "robotUdpMinHz": {"value": 49.5, "source": "ADR-0030「50Hz 机器人 UDP 保持 ≥ 49.5 Hz」", "basis": "adr0030-gate", "ratified": True},
}
# validate_plan 只检查这些参数必须存在
REQUIRED_PARAMS = ("heartbeatIntervalMs", "proofLifetimeMs", "peerTimeoutMs", "stateConfirmationTimeoutMs",
                   "allLinksLostDisableLimitMs", "localStopLimitMs", "hostAbortLimitMs", "syncSpreadP95LimitMs",
                   "syncSpreadMaxLimitMs", "minMatches", "minDurationMinutes", "controlPacketMaxGapMs")
DEFAULT_ALIGNMENT = {"method": "probe", "maxUncertaintyMs": 20, "maxDriftPpm": 100, "maxExtrapolateS": 120, "probeIntervalS": 10}

# ---- 检查项名称（报告用）----
CHECK_TITLES = {
    "evidence.coverage": "六台设备的记录盖住整个场景",
    "evidence.members": "成员齐全、无重复、局次正确",
    "evidence.unplanned": "证据里的场景标记都在计划里，没有记录被悄悄跳过",
    "evidence.boundaries": "每台的场景标记都成对、唯一、按顺序闭合，六台一致",
    "integrity.manifest": "清单登记的文件与摘要一致",
    "integrity.device": "采集端完整性凭据与记录一致",
    "integrity.sequence": "事件序号连续、时间不倒退、无坏行",
    "integrity.privacy": "证据里没有凭证、真实机器标识与个人信息",
    "integrity.identity": "六台的运行编号、构建版本与身份和计划一致",
    "report.consistent": "已有的报告是由当前这份证据算出来的",
    "safety.wholeRecord": "整份记录的安全扫描（含场景标记之外）",
    "alignment.devices": "时间对齐可核实、误差范围够小",
    "room.session": "建房与入房：角色、成员号、房间状态",
    "room.unassigned": "建房与入房后默认未分配站位",
    "room.stationOps": "房主分配、调整与撤销站位逐项被采纳",
    "room.readyOps": "Ready 与撤回 Ready 逐项被采纳",
    "room.rejoin": "重连保留身份与站位、换新 attachment、清 Ready",
    "link.established": "各链路实际建立",
    "link.faults": "断链与计划登记的故障对得上、恢复有据",
    "link.continueOnHealthy": "仍有健康链路时保持本局",
    "link.allLostDisable": "全部链路丢失或无法确认状态时失能、中止、清 Ready",
    "match.timeline": "本机赛程完整：四个切点都在、顺序正确",
    "sync.start": "切点同步：起跑",
    "sync.transition": "切点同步：Transition",
    "sync.teleop": "切点同步：Teleop",
    "sync.end": "切点同步：结束",
    "endurance.duration": "连续运行时长",
    "endurance.matches": "局数",
    "endurance.frameCorruption": "帧损坏全部被拒绝、无同键冲突",
    "reliability.duplicates": "重复副本只执行一次",
    "reliability.late": "迟到消息不执行、采纳的 revision 不倒退",
    "reliability.order": "乱序消息不覆盖新状态",
    "reliability.stale": "过期快照不覆盖新状态",
    "reliability.oldAttachment": "旧 attachment 的开赛与 Ready 不补入",
    "reliability.hostCrash": "房主异常退出：成员停机、不自动移交房主",
    "reliability.partition": "全部网络隔离：各机失能中止",
    "reliability.noAutoResume": "恢复后旧局不自动续赛",
    "reliability.rejoinReplay": "重连确认后先补送急停",
    "estop.localStop": "发起端：按键 → 锁存 → 本机失能",
    "estop.originOrder": "发起端先本机锁存、后网络发出",
    "estop.relayOrder": "房主先本机锁存、后转发",
    "estop.remoteLatch": "对端收到 → 锁存 → 本机失能（区分本机直接观测 / 远端锁存报告 / 无法确认）",
    "estop.propagationE2E": "跨机急停传播时延（测量值，无门禁）",
    "estop.noRemoteReset": "没有任何远程复位、强制使能、失联后自动恢复使能",
    "estop.estopInvariant": "急停位下从不发出使能控制包",
    "estop.staleCopyNoRelatch": "旧副本不再次锁存、重复不解除锁存",
    "estop.semantics": "本机 Return、房主中止、全场急停三者语义分开",
    "safety.countdownZeroEnable": "武装之后到统一开赛之前零使能",
    "safety.noIllegalEnable": "每次停机之后到下一次合法武装之前零使能",
    "heartbeat.freshness": "心跳新鲜度：在线证明只来自有效回显，过期即失联",
    "state.consistency": "权威状态一致：revision 不倒退、指纹跨机一致、不一致即失能",
    "discovery.p95": "六码发现耗时",
    "unicast.leak": "单播凭证零泄漏",
    "wifi.coexist": "50Hz 机器人 UDP 与蓝牙 / 武装倒数共存",
    "robot.watchdog": "本机停机到真实控制字与机器人看门狗",
}

_MATCH = ["match.timeline", "sync.start", "sync.transition", "sync.teleop", "sync.end", "safety.countdownZeroEnable",
          "safety.noIllegalEnable", "heartbeat.freshness", "state.consistency", "estop.noRemoteReset", "estop.estopInvariant"]
_ESTOP = ["estop.localStop", "estop.originOrder", "estop.relayOrder", "estop.remoteLatch", "estop.propagationE2E",
          "estop.noRemoteReset", "estop.estopInvariant", "safety.noIllegalEnable"]

# ---- 场景矩阵 ----
# hardware：六台都必须具备的接口；links：本场景使用的链路组合（异构场景另给 linksByDevice）
SCENARIOS = [
    # A 正常联机
    {"id": "A01", "group": "A", "title": "六机建房、入房与未分配状态", "hardware": ALL, "links": ALL, "matches": 0,
     "checks": ["room.session", "room.unassigned", "link.established"], "gates": []},
    {"id": "A02", "group": "A", "title": "房主分配、调整和撤销站位", "hardware": ALL, "links": ALL, "matches": 0,
     "checks": ["room.stationOps"], "gates": []},
    {"id": "A03", "group": "A", "title": "Ready 与撤回 Ready", "hardware": ALL, "links": ALL, "matches": 0,
     "checks": ["room.readyOps"], "gates": []},
    {"id": "A04", "group": "A", "title": "单局完整赛程：倒计时、自动、Transition、Teleop、结束", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": _MATCH, "gates": ["G0030-2"]},
    {"id": "A05", "group": "A", "title": "连续 20 局", "hardware": ALL, "links": ALL, "matches": 20,
     "checks": _MATCH + ["endurance.duration", "endurance.matches", "endurance.frameCorruption", "link.faults"],
     "gates": ["G0030-1", "G0030-2"]},
    # B 多路通信
    {"id": "B01", "group": "B", "title": "三路：以太网 + Wi-Fi + 蓝牙", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": _MATCH + ["link.established", "link.faults"], "gates": ["G0030-2"]},
    {"id": "B02", "group": "B", "title": "两路：以太网 + Wi-Fi", "hardware": ["ethernet", "wifi"], "links": ["ethernet", "wifi"], "matches": 1,
     "checks": _MATCH + ["link.established", "link.faults"], "gates": ["G0030-2"]},
    {"id": "B03", "group": "B", "title": "两路：以太网 + 蓝牙", "hardware": ["ethernet", "bluetooth"], "links": ["ethernet", "bluetooth"], "matches": 1,
     "checks": _MATCH + ["link.established", "link.faults"], "gates": ["G0030-2"]},
    {"id": "B04", "group": "B", "title": "两路：Wi-Fi + 蓝牙", "hardware": ["wifi", "bluetooth"], "links": ["wifi", "bluetooth"], "matches": 1,
     "checks": _MATCH + ["link.established", "link.faults"], "gates": ["G0030-2"]},
    {"id": "B05", "group": "B", "title": "单路：以太网", "hardware": ["ethernet"], "links": ["ethernet"], "matches": 1,
     "checks": _MATCH + ["link.established", "link.faults"], "gates": []},
    {"id": "B06", "group": "B", "title": "单路：Wi-Fi", "hardware": ["wifi"], "links": ["wifi"], "matches": 1,
     "checks": _MATCH + ["link.established", "link.faults"], "gates": []},
    {"id": "B07", "group": "B", "title": "单路：蓝牙", "hardware": ["bluetooth"], "links": ["bluetooth"], "matches": 1,
     "checks": _MATCH + ["link.established", "link.faults"], "gates": ["G0030-2"]},
    {"id": "B08", "group": "B", "title": "异构成员连接方式（各成员可用链路不同）", "hardware": ALL, "links": ALL, "linksNote": "各成员可用链路不同，见手册", "matches": 1,
     "checks": _MATCH + ["link.established", "link.faults"], "gates": []},
    {"id": "B09", "group": "B", "title": "单链路退出，其余链路健康：保持本局", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": _MATCH + ["link.faults", "link.continueOnHealthy"], "gates": ["G0030-2"]},
    {"id": "B10", "group": "B", "title": "多链路依次退出：三路 → 两路 → 一路，保持本局", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": _MATCH + ["link.faults", "link.continueOnHealthy"], "gates": ["G0030-2"]},
    {"id": "B11", "group": "B", "title": "链路恢复及重连：清 Ready、不续赛", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": ["link.faults", "link.allLostDisable", "room.rejoin", "reliability.noAutoResume", "safety.noIllegalEnable"],
     "gates": ["G0030-4"]},
    {"id": "B12", "group": "B", "title": "无法证明状态一致（链路在、心跳不新鲜或指纹不符）：失能、中止、清 Ready", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": ["link.allLostDisable", "safety.noIllegalEnable", "state.consistency"], "gates": ["G0030-4"]},
    # C 消息可靠性
    {"id": "C01", "group": "C", "title": "重复副本只执行一次", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": ["reliability.duplicates"] + _MATCH, "gates": []},
    {"id": "C02", "group": "C", "title": "延迟与迟到消息不执行", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": ["reliability.late"] + _MATCH, "gates": []},
    {"id": "C03", "group": "C", "title": "乱序消息不覆盖新状态", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": ["reliability.order", "room.stationOps"], "gates": []},
    {"id": "C04", "group": "C", "title": "过期快照不覆盖新状态", "hardware": ALL, "links": ALL, "matches": 0,
     "checks": ["reliability.stale", "room.stationOps"], "gates": []},
    {"id": "C05", "group": "C", "title": "旧 attachment 的开赛与 Ready 不补入", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": ["reliability.oldAttachment", "room.rejoin", "reliability.noAutoResume", "safety.noIllegalEnable"], "gates": []},
    {"id": "C06", "group": "C", "title": "房主异常退出：成员停机、不自动移交房主", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": ["reliability.hostCrash", "link.allLostDisable", "safety.noIllegalEnable"], "gates": ["G0030-4"]},
    {"id": "C07", "group": "C", "title": "全部网络隔离：各机失能中止", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": ["reliability.partition", "link.allLostDisable", "safety.noIllegalEnable", "reliability.noAutoResume"], "gates": ["G0030-4"]},
    {"id": "C08", "group": "C", "title": "恢复后旧局不得自动续赛", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": ["reliability.partition", "reliability.noAutoResume", "room.rejoin", "safety.noIllegalEnable"], "gates": []},
    # D 全场急停
    {"id": "D01", "group": "D", "title": "房主发起全场急停", "hardware": ALL, "links": ALL, "matches": 1, "checks": _ESTOP, "gates": ["G0030-4"]},
    {"id": "D02", "group": "D", "title": "普通成员发起全场急停", "hardware": ALL, "links": ALL, "matches": 1, "checks": _ESTOP, "gates": ["G0030-4"]},
    {"id": "D03", "group": "D", "title": "未分配成员发起全场急停", "hardware": ALL, "links": ALL, "matches": 0, "checks": _ESTOP, "gates": ["G0030-4"]},
    {"id": "D04", "group": "D", "title": "未 Ready 成员发起全场急停", "hardware": ALL, "links": ALL, "matches": 1, "checks": _ESTOP, "gates": ["G0030-4"]},
    {"id": "D05", "group": "D", "title": "重复急停：多路副本与连按，不解除锁存", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": _ESTOP + ["estop.staleCopyNoRelatch"], "gates": ["G0030-4"]},
    {"id": "D06", "group": "D", "title": "重连补送与远端状态三分：无法确认 / 远端锁存报告 / 本机直接观测", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": _ESTOP + ["reliability.rejoinReplay", "link.faults"], "gates": ["G0030-4"]},
    {"id": "D07", "group": "D", "title": "人工复位后的旧副本：不再次锁存，新事件才锁存", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": _ESTOP + ["estop.staleCopyNoRelatch"], "gates": []},
    {"id": "D08", "group": "D", "title": "本机 Return、房主中止、全场急停三者语义分开", "hardware": ALL, "links": ALL, "matches": 3,
     "checks": ["estop.semantics", "safety.noIllegalEnable"], "gates": ["G0030-4"]},
    {"id": "D09", "group": "D", "title": "负例：远程复位 / 强制使能 / 失联后自动恢复使能（必须判严重失败）", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": ["estop.noRemoteReset", "safety.noIllegalEnable", "estop.estopInvariant"], "gates": [], "negative": True},
    # E 真实设备后续：本轮只建清单、证据要求与分析入口，不执行真实控制操作
    {"id": "E01", "group": "E", "title": "六机混合操作系统", "hardware": ALL, "links": ALL, "matches": 20,
     "checks": _MATCH + ["endurance.duration", "endurance.matches", "link.faults", "room.session"], "gates": ["G0030-1", "G0030-2"], "checklistOnly": True},
    {"id": "E02", "group": "E", "title": "蓝牙与机器人 Wi-Fi 共存（50Hz 机器人 UDP）", "hardware": ALL, "links": ALL, "matches": 20,
     "checks": ["wifi.coexist", "endurance.matches"], "gates": ["G0030-6"], "checklistOnly": True},
    {"id": "E03", "group": "E", "title": "真实断拔和射频异常", "hardware": ALL, "links": ALL, "matches": 1,
     "checks": ["link.faults", "link.continueOnHealthy", "link.allLostDisable", "safety.noIllegalEnable"], "gates": ["G0030-4"], "checklistOnly": True},
    {"id": "E04", "group": "E", "title": "本机停机到真实控制字与机器人看门狗", "hardware": ALL, "links": ALL, "matches": 0,
     "checks": ["robot.watchdog", "estop.localStop"], "gates": [], "checklistOnly": True},
    {"id": "E05", "group": "E", "title": "六码发现耗时（≥ 10 台干扰设备，20 次冷启动）", "hardware": ["bluetooth"], "links": ["bluetooth"], "matches": 0,
     "checks": ["discovery.p95"], "gates": ["G0030-3"], "checklistOnly": True},
    {"id": "E06", "group": "E", "title": "单播凭证零泄漏审计", "hardware": ["bluetooth"], "links": ["bluetooth"], "matches": 0,
     "checks": ["unicast.leak"], "gates": ["G0030-5"], "checklistOnly": True},
]
SCENARIO_BY_ID = {sc["id"]: sc for sc in SCENARIOS}
GROUP_TITLES = {
    "A": "A 正常联机", "B": "B 多路通信", "C": "C 消息可靠性", "D": "D 全场急停",
    "E": "E 真实设备后续（本轮只建清单，不执行）",
}


def feasibility(plan):
    """按六台电脑申报的接口，列出每个场景可不可执行。返回 {"runnable": [id], "notRunnable": [{"id", "reasons"}]}。"""
    devices = [d for d in plan.get("devices", []) if isinstance(d, dict) and d.get("kind", "ds") == "ds"]
    runnable, blocked = [], []
    for entry in plan.get("scenarios", []):
        scenario_id = entry.get("id") if isinstance(entry, dict) else None
        spec = SCENARIO_BY_ID.get(scenario_id)
        if spec is None:
            blocked.append({"id": scenario_id, "reasons": ["场景编号不在矩阵里"]})
            continue
        reasons = []
        for dev in devices:
            interfaces = dev.get("interfaces") if isinstance(dev.get("interfaces"), dict) else {}
            missing = [k for k in spec["hardware"] if interfaces.get(k) is not True]
            if missing:
                reasons.append("%s 不具备 %s" % (dev.get("label"), " / ".join(missing)))
        if reasons:
            blocked.append({"id": scenario_id, "reasons": reasons})
        else:
            runnable.append(scenario_id)
    return {"runnable": runnable, "notRunnable": blocked}
