import Foundation

// 场景矩阵目录：所有期望 params、种子、时间参数档、规则 ID 都在这里固定，离线复核据此防遗漏、防篡改期望。
// 时间参数一律为仿真显式注入值（profileA / profileB），不提前写死等待实测确定的正式时间参数。

enum IndMatrixCatalog {
    static func cohortSpecs() -> [IndScenarioSpec] {
        let all = fullSpecs()
        let ids = [
            "links.threeLinks", "estop.manualResetOldDupAndNewLatch", "fault.singleLinkLoss.ethernet",
        ]
        return ids.compactMap { target in all.first { $0.id == target } }
    }

    static func fullSpecs() -> [IndScenarioSpec] {
        var specs: [IndScenarioSpec] = []
        func add(_ id: String, _ category: String, seed: UInt64, runnerKey: String,
                 specificRules: [String], params: [String: Any], profileB: Bool = false) {
            let timings = profileB ? IndSimTimings.profileB : IndSimTimings.profileA
            specs.append(IndScenarioSpec(
                id: id, category: category, seed: seed,
                timings: timings, timingsLabel: profileB ? "profileB" : "profileA",
                params: params, specificRules: specificRules, runnerKey: runnerKey
            ))
        }

        // MARK: 任务一：链路组合（1 房主 + 5 成员，支持每台电脑不同链路组合）

        let uniformPlans: [(String, [String])] = [
            ("onlyEthernet", ["ethernet"]),
            ("onlyWiFi", ["wifi"]),
            ("onlyBluetooth", ["bluetooth"]),
            ("ethernetWiFi", ["ethernet", "wifi"]),
            ("ethernetBluetooth", ["ethernet", "bluetooth"]),
            ("wifiBluetooth", ["wifi", "bluetooth"]),
            ("threeLinks", ["ethernet", "wifi", "bluetooth"]),
        ]
        for (index, pair) in uniformPlans.enumerated() {
            let name = pair.0
            let kinds = pair.1
            var plan: [String: Any] = [:]
            var expected: [String: Any] = [:]
            for m in 2...6 {
                plan["\(m)"] = kinds
                expected["\(m)"] = kinds
            }
            add("links.\(name)", "links", seed: UInt64(1000 + index), runnerKey: "linkCombo",
                specificRules: ["S-INITIAL-UNASSIGNED-INROOM", "S-LINK-COMBO-AND-ROUTE", "S-START-AND-PARTICIPANTS"],
                params: [
                    "checkpoint": "initial",
                    "expectedLinks": expected, "planLinks": plan,
                    "probeCriticalLabel": "probeCritical", "probeKind": "heartbeat",
                    "probeNonCriticalLabel": "probeNonCritical",
                    "startedCheckpoint": "started", "expectStarted": true,
                    "expectedParticipants": [1, 2, 3, 4, 5, 6],
                    "minNetDeliver": 10,
                ])
        }

        let mixedA: [String: [String]] = [
            "2": ["ethernet"], "3": ["wifi"], "4": ["bluetooth"],
            "5": ["ethernet", "wifi"], "6": ["wifi", "bluetooth"],
        ]
        let mixedB: [String: [String]] = [
            "2": ["bluetooth"], "3": ["ethernet", "bluetooth"], "4": ["ethernet"],
            "5": ["wifi", "bluetooth"], "6": ["ethernet", "wifi", "bluetooth"],
        ]
        for (suffix, mixed, seed) in [("mixedPerDeviceA", mixedA, UInt64(1011)), ("mixedPerDeviceB", mixedB, UInt64(1012))] as [(String, [String: [String]], UInt64)] {
            var expected: [String: Any] = [:]
            for (k, v) in mixed { expected[k] = v }
            add("links.\(suffix)", "links", seed: seed, runnerKey: "linkCombo",
                specificRules: ["S-INITIAL-UNASSIGNED-INROOM", "S-LINK-COMBO-AND-ROUTE", "S-START-AND-PARTICIPANTS"],
                params: [
                    "checkpoint": "initial", "expectedLinks": expected, "planLinks": mixed,
                    "probeCriticalLabel": "probeCritical", "probeKind": "heartbeat",
                    "probeNonCriticalLabel": "probeNonCritical",
                    "startedCheckpoint": "started", "expectStarted": true,
                    "expectedParticipants": [1, 2, 3, 4, 5, 6], "minNetDeliver": 10,
                ], profileB: suffix.hasSuffix("B"))
        }

        // 接口启用 / 未关联 / Wi-Fi 仅达队内 Radio 不算可用房间链路
        add("links.unassociatedAndRadioOnlyWiFi", "links", seed: 1015, runnerKey: "unassociatedLinks",
            specificRules: ["S-LINK-COMBO-AND-ROUTE"],
            params: [
                "checkpoint": "initial",
                "expectedLinks": [
                    "2": ["ethernet"],                 // 2 号三路接口都在，但只有 ethernet 完成关联
                    "3": ["ethernet", "bluetooth"],    // 3 号 Wi-Fi 只连队内 Radio 到不了房主，不计入
                    "4": ["bluetooth"], "5": ["wifi", "bluetooth"], "6": ["ethernet", "wifi", "bluetooth"],
                ],
                "minNetDeliver": 5,
            ])

        // MARK: 任务二：故障仿真（14 类全覆盖）

        for (suffix, kind, fixedSeed) in [("ethernet", "ethernet", UInt64(2001)), ("wifi", "wifi", UInt64(2002)), ("bluetooth", "bluetooth", UInt64(2003))] {
            add("fault.singleLinkLoss.\(suffix)", "faults", seed: fixedSeed, runnerKey: "singleLinkLoss",
                specificRules: ["S-MEMBER-CONTINUES-AFTER-FAULT", "S-HOST-OFFLINE-BOOKKEEPING", "S-EVENT-COUNTS"],
                params: [
                    "droppedKind": kind, "member": 2, "checkpoint": "afterFault",
                    "expectedLinks": IndLinkKind.allCases.map(\.rawValue).filter { $0 != kind },
                    "expectEnabled": true, "offlineMembers": [], "stillActiveMembers": [2, 3],
                    "expectHostContinues": true, "minNetDeliver": 5,
                ], profileB: suffix == "bluetooth")
        }

        let twoLossCombos: [(String, [String], String)] = [
            ("ethernetWiFi", ["ethernet", "wifi"], "bluetooth"),
            ("ethernetBluetooth", ["ethernet", "bluetooth"], "wifi"),
            ("wifiBluetooth", ["wifi", "bluetooth"], "ethernet"),
        ]
        for (suffix, dropped, survivor) in twoLossCombos {
            add("fault.twoLinkLoss.\(suffix)", "faults", seed: UInt64(survivor.count * 131 + dropped.count), runnerKey: "twoLinkLoss",
                specificRules: ["S-MEMBER-CONTINUES-AFTER-FAULT", "S-MEMBERS-FAIL-CLOSED", "S-HOST-OFFLINE-BOOKKEEPING"],
                params: [
                    "droppedKinds": dropped, "member": 2,
                    "memberContinueCheckpoint": "afterTwoLoss", "checkpoint": "afterThirdLoss",
                    "expectedLinks": [survivor],
                    "expectEnabled": true, "members": [2], "expectedStage": "waitingReconnect",
                    "expectedAbortSubstring": "allLinks", "forbidFakeEstops": true,
                    "offlineMembers": [2], "stillActiveMembers": [3], "expectHostContinues": true,
                    "requireLinksGoneOnHost": true,
                ])
        }

        add("fault.allLinksHardLoss.member2", "faults", seed: 2201, runnerKey: "memberAllLinksLoss",
            specificRules: ["S-MEMBERS-FAIL-CLOSED", "S-HOST-OFFLINE-BOOKKEEPING", "S-MEMBER-CONTINUES-AFTER-FAULT", "S-EVENT-COUNTS"],
            params: [
                "victim": 2, "member": 3, "checkpoint": "afterLoss", "members": [2], "expectedStage": "waitingReconnect",
                "expectedAbortSubstring": "allLinks", "forbidFakeEstops": true,
                "requireEmptyRoomLinks": true, "requirePresenceNotOnline": true,
                "offlineMembers": [2], "stillActiveMembers": [3, 4], "expectHostContinues": true,
                "expectedLinks": ["ethernet", "wifi", "bluetooth"],
            ])
        // 成员 3 单独继续断言用单独参数名，避免与通用 member 冲突

        add("fault.allMembersLinkLoss.HostAbort", "faults", seed: 2202, runnerKey: "allMembersLinkLoss",
            specificRules: ["S-MEMBERS-FAIL-CLOSED", "S-EVENT-COUNTS"],
            params: [
                "checkpoint": "afterAllLost", "members": [1, 2, 3, 4, 5, 6],
                "expectedAbortSubstring": "allLinks", "forbidFakeEstops": true, "minNetDeliver": 1,
            ])

        add("fault.silentBlackholeTimeout", "faults", seed: 2203, runnerKey: "silentBlackholeTimeout",
            specificRules: ["S-MEMBER-CONTINUES-AFTER-FAULT", "S-MEMBERS-FAIL-CLOSED", "S-EVENT-COUNTS"],
            params: [
                "member": 2, "memberContinueCheckpoint": "beforeTimeout", "checkpoint": "afterTimeout",
                "expectEnabled": true, "members": [2], "expectedStage": "waitingReconnect",
                "expectedAbortSubstring": "heartbeatExpired", "forbidFakeEstops": true,
                "requirePresenceNotOnline": true, "requiredDropReasons": ["blackholeBoth"],
            ], profileB: true)

        add("fault.oneWay.allLinksMemberToHost", "faults", seed: 2204, runnerKey: "oneWayFull",
            specificRules: ["S-MEMBERS-FAIL-CLOSED", "S-HOST-OFFLINE-BOOKKEEPING", "S-EVENT-COUNTS"],
            params: [
                "member": 2, "checkpoint": "afterOneWayTimeout", "members": [2], "expectedStage": "waitingReconnect",
                "expectedAbortSubstring": "heartbeatExpired", "forbidFakeEstops": true, "requirePresenceNotOnline": true,
                "offlineMembers": [2], "stillActiveMembers": [3], "expectHostContinues": true,
                "requireLinksGoneOnHost": false, "requiredDropReasons": ["directionMemberToHost"],
            ])

        add("fault.oneWay.singleLinkContinues", "faults", seed: 2205, runnerKey: "oneWayPartial",
            specificRules: ["S-MEMBER-CONTINUES-AFTER-FAULT", "S-EVENT-COUNTS"],
            params: [
                "member": 2, "checkpoint": "afterOneWay", "expectEnabled": true,
                "requiredDropReasons": ["directionMemberToHost"], "minNetDeliver": 10,
            ])

        add("fault.flapping.singleLinkWhileTwoHealthy", "faults", seed: 2206, runnerKey: "flappingLink",
            specificRules: ["S-MEMBER-CONTINUES-AFTER-FAULT", "S-EVENT-COUNTS"],
            params: [
                "member": 2, "checkpoint": "afterFlap", "flapKinds": ["ethernet"],
                "expectedLinks": ["wifi", "bluetooth"], "expectEnabled": true, "minNetDeliver": 10,
            ])

        add("fault.flapping.twoLinksAlternatingWhileBtSteady", "faults", seed: 2207, runnerKey: "flappingLink",
            specificRules: ["S-MEMBER-CONTINUES-AFTER-FAULT", "S-EVENT-COUNTS"],
            params: [
                "member": 2, "checkpoint": "afterFlap", "flapKinds": ["ethernet", "wifi"],
                "expectedLinks": ["bluetooth"], "expectEnabled": true, "minNetDeliver": 10,
            ], profileB: true)

        add("fault.delayJitterLossReorder.moderateContinues", "faults", seed: 2208, runnerKey: "impairmentMix",
            specificRules: ["S-MEMBER-CONTINUES-AFTER-FAULT", "S-EVENT-COUNTS"],
            params: [
                "member": 2, "checkpoint": "afterImpairment", "expectEnabled": true,
                "requiredDropReasons": ["randomLoss"], "minNetDeliver": 5,
            ])

        add("fault.delayJitterLossReorder.staleLateIgnored", "faults", seed: 2209, runnerKey: "reorderStaleState",
            specificRules: ["S-STATE-FIELDS-EQUAL", "S-EVENT-COUNTS"],
            params: [
                "fromCheckpoint": "afterNewerApplied", "toCheckpoint": "afterOlderLate",
                "fields": ["revision", "fingerprint", "station", "localMatchState"],
                "members": [2], "staleMember": 2, "minStaleCount": 1,
            ])

        add("fault.lossStormAllLinksTimeout", "faults", seed: 2210, runnerKey: "lossStorm",
            specificRules: ["S-MEMBERS-FAIL-CLOSED", "S-EVENT-COUNTS"],
            params: [
                "checkpoint": "afterLossStorm", "members": [2], "expectedStage": "waitingReconnect",
                "expectedAbortSubstring": "heartbeatExpired", "forbidFakeEstops": true,
                "requiredDropReasons": ["randomLoss"],
            ])

        add("fault.triplicateFanout.nonIdempotentDedup", "faults", seed: 2211, runnerKey: "triplicateFanout",
            specificRules: ["S-START-AND-PARTICIPANTS", "S-EVENT-COUNTS"],
            params: [
                "checkpoint": "final", "expectStarted": true, "expectedParticipants": [1, 2, 3, 4, 5, 6],
                "minDuplicateDecisions": 5, "minNetDeliver": 30,
            ])

        add("fault.duplicateMatchStartAfterAbort", "faults", seed: 2212, runnerKey: "duplicateStartAfterAbort",
            specificRules: ["S-STATE-FIELDS-EQUAL", "S-EVENT-COUNTS"],
            params: [
                "fromCheckpoint": "afterAbort", "toCheckpoint": "afterReplay",
                "fields": ["matchID", "localMatchState", "localEnabled", "isReady"], "members": [2, 3],
                "minNetDeliver": 1,
            ])

        add("fault.windowEvictedReplay", "faults", seed: 2213, runnerKey: "windowEvictedReplay",
            specificRules: ["S-EVENT-COUNTS"],
            params: [
                "checkpoint": "afterReplay", "minNetDeliver": 150,
            ])
        // 窗口外迟到旧消息“只记迟到，不执行”：用专属精确规则由 S-DEDUP-LATE-CONSISTENCY 全局规则拦截再执行

        add("fault.sameKeyDifferentPayload.member", "faults", seed: 2214, runnerKey: "sameKeyConflict",
            specificRules: ["S-CONFLICT-FAIL-CLOSED", "S-EVENT-COUNTS"],
            params: [
                "member": 2, "baselineCheckpoint": "beforeConflict", "checkpoint": "afterConflict",
                "minConflicts": 1, "minNetDeliver": 1,
            ])

        add("fault.sameKeyDifferentPayload.hostCommand", "faults", seed: 2215, runnerKey: "sameKeyConflict",
            specificRules: ["S-CONFLICT-FAIL-CLOSED", "S-EVENT-COUNTS"],
            params: [
                "member": 1, "baselineCheckpoint": "beforeConflict", "checkpoint": "afterConflict",
                "minConflicts": 1, "minNetDeliver": 1,
            ], profileB: true)

        add("fault.lateOldConnection.attachmentAndInstance", "faults", seed: 2216, runnerKey: "oldAttachmentLate",
            specificRules: ["S-CATCHUP-AND-REPLAY-OLD-MATCH", "S-STATE-FIELDS-EQUAL", "S-EVENT-COUNTS",
                            "S-ATTACHMENT-GATE-ACCOUNTING"],
            params: [
                "member": 2, "afterReconnectCheckpoint": "afterRejoin", "afterOldFramesCheckpoint": "afterOldFrames",
                "fromCheckpoint": "beforeOldFrames", "toCheckpoint": "afterOldFrames",
                "fields": ["revision", "freshHeartbeatCount", "acceptedCount"], "members": [1],
                "compareFresh": true, "minNetDeliver": 3,
                // #584：房主收到的 6 帧旧 attachment（两路各 3 帧）必须逐帧被拒绝，拒绝计数正好 +6
                "staleSender": 2, "receivingNode": 1, "minStaleFrames": 6,
            ])

        add("fault.lateOldConnection.linkInstanceReplaceKeepsSiblings", "faults", seed: 2217, runnerKey: "linkInstanceLate",
            specificRules: ["S-OLD-INSTANCE-ISOLATION", "S-MEMBER-CONTINUES-AFTER-FAULT"],
            params: [
                "member": 2, "beforeLateCheckpoint": "beforeLate", "afterLateCheckpoint": "afterLate",
                "expectedLinksAfter": ["ethernet", "wifi", "bluetooth"], "minOldInstanceDeliveries": 2,
                "expectEnabled": true,
            ])
        // S-MEMBER-CONTINUES 的 checkpoint 需要名为 afterFault/afterCheckpoint 等——参数名显式给
        specs[specs.count - 1].params["checkpoint"] = "afterLate"

        add("fault.staleHeartbeat.replayLowSeqForgedExpiredOldAttachment", "faults", seed: 2218, runnerKey: "staleHeartbeatProof",
            specificRules: ["S-STATE-FIELDS-EQUAL", "S-MEMBERS-FAIL-CLOSED", "S-EVENT-COUNTS"],
            params: [
                "fromCheckpoint": "beforeStale", "toCheckpoint": "afterStale",
                "fields": ["lastFreshHostLocalNs", "freshHeartbeatCount"], "members": [2],
                "checkpoint": "afterFloodTimeout", "expectedAbortSubstring": "heartbeatExpired",
                "expectedStage": "waitingReconnect", "forbidFakeEstops": true,
                "requirePresenceNotOnline": true, "minNetDeliver": 10,
            ]) // membersFailClosed 用；上面 members 也是 [2]，一致

        add("fault.hostExit.gracefulClose", "faults", seed: 2219, runnerKey: "hostExit",
            specificRules: ["S-HOST-EXIT-BOUNDARIES", "S-MEMBERS-FAIL-CLOSED"],
            params: [
                "mode": "graceful", "checkpoint": "afterExit", "members": [2, 3, 4, 5, 6], "forbidEstops": true,
                "forbidFakeEstops": true, "requirePresenceNotOnline": true,
            ])

        add("fault.hostExit.crashSocketClosed", "faults", seed: 2220, runnerKey: "hostExit",
            specificRules: ["S-HOST-EXIT-BOUNDARIES", "S-MEMBERS-FAIL-CLOSED"],
            params: [
                "mode": "crashSocketClosed", "checkpoint": "afterExit", "members": [2, 3, 4, 5, 6],
                "forbidEstops": true, "noHostWritesAfterCrash": true, "forbidFakeEstops": true,
                "expectedStage": "waitingReconnect", "expectedAbortSubstring": "allLinks",
            ])

        add("fault.hostExit.crashSilentTimeout", "faults", seed: 2221, runnerKey: "hostExit",
            specificRules: ["S-HOST-EXIT-BOUNDARIES", "S-MEMBERS-FAIL-CLOSED", "S-EVENT-COUNTS"],
            params: [
                "mode": "crashSilent", "checkpoint": "afterExit", "members": [2, 3, 4, 5, 6],
                "forbidEstops": true, "noHostWritesAfterCrash": true, "forbidFakeEstops": true,
                "expectedAbortSubstring": "heartbeatExpired", "requiredDropReasons": ["blackholeBoth"],
            ], profileB: true)

        add("fault.slowMember.blockedWriteAndBoundedBacklog", "faults", seed: 2222, runnerKey: "slowMemberBacklog",
            specificRules: ["S-SLOW-MEMBER-AND-BACKLOG", "S-MEMBER-CONTINUES-AFTER-FAULT", "S-EVENT-COUNTS"],
            params: [
                "checkpoint": "afterBacklog", "slowMember": 3, "healthyMember": 4,
                "minHeldOrBlockedWrites": 4, "minQueueOverflow": 3, "expectHealthyEnabled": true,
                "member": 4, "expectEnabled": true, "maxRemainingHeap": 0, "minNetDeliver": 5,
            ])

        add("fault.reconnectIdentity.sameMatchNoResume", "faults", seed: 2223, runnerKey: "reconnectSameMatch",
            specificRules: ["S-RECONNECT-IDENTITY", "S-CATCHUP-AND-REPLAY-OLD-MATCH"],
            params: [
                "member": 2, "beforeCheckpoint": "beforeReconnect", "afterCheckpoint": "afterReconnect",
                "afterReconnectCheckpoint": "afterReconnect", "afterOldFramesCheckpoint": "afterOldFrames",
                "stationPreserved": true, "membershipPreserved": true, "expectedStage": "inRoom", "compareFresh": false,
            ])

        add("fault.reconnectIdentity.newerMatchNotJoined", "faults", seed: 2224, runnerKey: "reconnectNewerMatch",
            specificRules: ["S-RECONNECT-IDENTITY", "S-START-AND-PARTICIPANTS"],
            params: [
                "member": 2, "beforeCheckpoint": "beforeReconnect", "afterCheckpoint": "afterReconnect",
                "checkpoint": "afterReconnect", "stationPreserved": true, "membershipPreserved": true,
                "expectedStage": "inRoom", "expectStarted": true, "expectedParticipants": [1, 3, 4, 5, 6],
            ], profileB: true)

        add("fault.reconnectIdentity.wrongMembershipRejected", "faults", seed: 2225, runnerKey: "reconnectWrongMembership",
            specificRules: ["S-STATE-FIELDS-EQUAL", "S-EVENT-COUNTS"],
            params: [
                "fromCheckpoint": "beforeBad", "toCheckpoint": "afterBad", "fields": ["revision", "freshHeartbeatCount"],
                "members": [1], "windowFromCp": "beforeBad", "windowToCp": "afterBad",
                "windowKind": "joinAccept", "windowToNode": 2, "windowMaxWrites": 0,
            ])

        // #584 的两个边界场景：判据必须看门禁本身，不能靠「旧帧恰好落在滑动窗口外」才成立
        add("fault.lateOldConnection.delayedOldReadyRevivesNothing", "faults", seed: 2231, runnerKey: "delayedOldReady",
            specificRules: ["S-RECONNECT-IDENTITY", "S-CATCHUP-AND-REPLAY-OLD-MATCH", "S-EVENT-COUNTS",
                            "S-ATTACHMENT-GATE-ACCOUNTING"],
            params: [
                "member": 2, "beforeCheckpoint": "beforeReconnect", "afterCheckpoint": "afterReconnect",
                "afterReconnectCheckpoint": "afterReconnect", "afterOldFramesCheckpoint": "afterOldFrames",
                "stationPreserved": true, "membershipPreserved": true, "expectedStage": "inRoom",
                "minNetDeliver": 5,
                // 重连前发出的真实 Ready(true) 副本：messageID 很小，放行就一定会被当成新命令执行
                "staleSender": 2, "receivingNode": 1,
                "fromCheckpoint": "beforeOldFrames", "toCheckpoint": "afterOldFrames", "minStaleFrames": 2,
            ])
        add("fault.lateOldConnection.newAttachmentFrameBeforeRejoinHandshake", "faults", seed: 2232, runnerKey: "prematureNewAttachment",
            specificRules: ["S-RECONNECT-IDENTITY", "S-EVENT-COUNTS", "S-ATTACHMENT-GATE-ACCOUNTING"],
            params: [
                "member": 2, "beforeCheckpoint": "beforeReconnect", "afterCheckpoint": "afterReconnect",
                "stationPreserved": true, "membershipPreserved": true, "expectedStage": "inRoom", "compareFresh": false,
                "minNetDeliver": 5,
                // 带着新 attachmentID 的心跳抢在 reconnectRequest 之前到房主：承诺的还是旧值，照样要拒绝
                "staleSender": 2, "receivingNode": 1,
                "fromCheckpoint": "beforePremature", "toCheckpoint": "afterPremature",
                "minStaleFrames": 1, "mustPrecedeDecision": "reconnectAccepted",
            ])

        add("fault.version.v1BytesToV2NodeClosesOnlyThatLink", "faults", seed: 2226, runnerKey: "versionFrames",
            specificRules: ["S-VERSION-REJECT-COUNT", "S-MEMBER-CONTINUES-AFTER-FAULT", "S-STATE-FIELDS-EQUAL"],
            params: [
                "mode": "v1Bytes", "checkpoint": "afterV", "minRejected": 2, "member": 2,
                "expectEnabled": true, "expectedLinks": ["wifi", "bluetooth"],
                "fromCheckpoint": "beforeV", "toCheckpoint": "afterV",
                "fields": ["revision", "fingerprint", "matchID"], "members": [2],
            ])

        add("fault.version.unknownVersionsZeroTo255", "faults", seed: 2227, runnerKey: "versionFrames",
            specificRules: ["S-VERSION-REJECT-COUNT", "S-STATE-FIELDS-EQUAL"],
            params: [
                "mode": "badVersions", "checkpoint": "afterV", "minRejected": 4, "member": 2,
                "fromCheckpoint": "beforeV", "toCheckpoint": "afterV",
                "fields": ["revision", "fingerprint", "estopLatched"], "members": [2],
            ])

        add("fault.version.unknownAndMissingCapabilityBits", "faults", seed: 2228, runnerKey: "versionFrames",
            specificRules: ["S-EVENT-COUNTS", "S-STATE-FIELDS-EQUAL"],
            params: [
                "mode": "badCapabilities", "checkpoint": "afterV",
                "decisionCounts": ["decodeRejected": 3], "minNetDeliver": 3,
                "fromCheckpoint": "beforeV", "toCheckpoint": "afterV",
                "fields": ["revision", "fingerprint", "estopLatched", "localEnabled"], "members": [2],
            ])

        // MARK: 任务三：全场急停与安全

        let originCases: [(String, Int, String)] = [
            ("host", 1, "host"),
            ("normalReadyMember", 2, "normalReady"),
            ("unassignedMember", 6, "unassigned"),
            ("assignedNotReadyMember", 4, "notReady"),
            ("hostUnassigned", 1, "unassigned"),
        ]
        for (suffix, origin, mode) in originCases {
            add("estop.origin.\(suffix)", "emergency", seed: UInt64(3300 + origin * 7 + mode.count), runnerKey: "estopOrigin",
                specificRules: ["S-ESTOP-LATCHED-SUBSET", "S-ESTOP-MULTI-INCIDENTS", "S-EVENT-COUNTS"],
                params: [
                    "origin": origin, "originMode": mode, "phase": "lobby", "checkpoint": "latched",
                    "mustLatch": [1, 2, 3, 4, 5, 6], "mustNotLatch": [Int](),
                    "members": [1, 2, 3, 4, 5, 6], "minDistinctIncidents": 1,
                    "expectedOriginMembers": [origin], "minNetDeliver": 6,
                ])
        }

        let phaseCases = ["lobby", "countdown", "auto", "transition", "teleop", "finished", "lobbyAfterFinished"]
        for (index, phase) in phaseCases.enumerated() {
            add("estop.phase.\(phase)", "emergency", seed: UInt64(3400 + index * 13), runnerKey: "estopOrigin",
                specificRules: ["S-ESTOP-LATCHED-SUBSET", "S-ESTOP-MULTI-INCIDENTS", "S-EVENT-COUNTS"],
                params: [
                    "origin": index % 2 == 0 ? 3 : 5, "originMode": index % 3 == 0 ? "unassigned" : "notReady",
                    "phase": phase, "checkpoint": "latched",
                    "mustLatch": [1, 2, 3, 4, 5, 6], "mustNotLatch": [Int](),
                    "members": [1, 2, 3, 4, 5, 6], "minDistinctIncidents": 1,
                    "expectedOriginMembers": [index % 2 == 0 ? 3 : 5], "minNetDeliver": 6,
                ], profileB: index == 3)

            if phase == "lobby" {
                // 大厅、未分配/未 Ready 来源已在上组覆盖
            }
        }

        add("estop.simultaneousMultiple", "emergency", seed: 3501, runnerKey: "estopSimultaneous",
            specificRules: ["S-ESTOP-LATCHED-SUBSET", "S-ESTOP-MULTI-INCIDENTS"],
            params: [
                "checkpoint": "latched", "mustLatch": [1, 2, 3, 4, 5, 6], "mustNotLatch": [Int](),
                "members": [1, 2, 3, 4, 5, 6], "minDistinctIncidents": 4, "expectedOriginMembers": [1, 2, 4, 5],
            ])

        add("estop.highOrdinarySeqBeforeAndAfter", "emergency", seed: 3502, runnerKey: "estopHighSeq",
            specificRules: ["S-ESTOP-LATCHED-SUBSET", "S-ESTOP-ORDERING-WITH-ORDINARY"],
            params: [
                "mode": "ordinaryFirst", "origin": 2, "fromCheckpoint": "beforeEstop", "afterEstopCheckpoint": "afterLateOrdinary",
                "checkpoint": "afterLateOrdinary", "mustLatch": [1, 2, 3, 4, 5, 6], "mustNotLatch": [Int](),
                "members": [1, 2, 3, 4, 5, 6], "minOrdinaryBeforeEstop": 120, "minOrdinaryAfterEstop": 10,
            ])

        add("estop.lowMessageIDKeyCollisionWithOrdinary", "emergency", seed: 3503, runnerKey: "estopHighSeq",
            specificRules: ["S-ESTOP-LATCHED-SUBSET", "S-EVENT-COUNTS"],
            params: [
                "mode": "collidingMessageKey", "origin": 1, "checkpoint": "latched",
                "mustLatch": [2, 3, 4, 5, 6], "mustNotLatch": [Int](), "minNetDeliver": 5,
            ], profileB: true)

        add("estop.linkSwitchDuringPropagation", "emergency", seed: 3504, runnerKey: "estopLinkSwitch",
            specificRules: ["S-ESTOP-LATCHED-SUBSET", "S-EVENT-COUNTS"],
            params: [
                "checkpoint": "latched", "mustLatch": [1, 2, 3, 4, 5, 6], "mustNotLatch": [Int](),
                "requiredDropReasons": ["directionMemberToHost"], "minDeliveriesOnLink": ["bluetooth": 5],
            ])

        add("estop.duplicateAndPeerNotLatchedDisplay", "emergency", seed: 3505, runnerKey: "estopDuplicatesDisplay",
            specificRules: ["S-ESTOP-LATCHED-SUBSET", "S-ESTOP-MULTI-INCIDENTS"],
            params: [
                "checkpoint": "latched", "mustLatch": [1, 2, 3, 4, 5, 6], "mustNotLatch": [Int](),
                "members": [1, 2, 3, 4, 5, 6], "minDistinctIncidents": 1, "expectedOriginMembers": [2],
            ])

        add("estop.manualResetOldDupAndNewLatch", "emergency", seed: 3506, runnerKey: "estopManualReset",
            specificRules: ["S-MANUAL-RESET-CYCLE", "S-ESTOP-LATCHED-SUBSET", "S-EVENT-COUNTS"],
            params: [
                "members": [2, 3], "afterResetCheckpoint": "afterReset", "afterOldDupCheckpoint": "afterOldDup",
                "afterNewCheckpoint": "afterNew", "expectedNewIncidents": 1,
                "checkpoint": "afterNew", "mustLatch": [1, 2, 3, 4, 5, 6], "mustNotLatch": [Int](),
                "minNetDeliver": 3,
            ])
        // afterReset 作用域同时检查未复位成员 5 仍锁存：用单独额外参数交给 checkpoint 字段？由场景专属附加规则检查全局单调即可（G-ESTOP-LATCH-MONOTONIC 已防清锁存）

        add("estop.isolation.priorIncidentCatchup", "emergency", seed: 3507, runnerKey: "estopIsolation",
            specificRules: ["S-PARTITION-AND-CATCHUP", "S-CATCHUP-ORDER", "S-ESTOP-LATCHED-SUBSET"],
            params: [
                "mode": "priorIncidentCatchup",
                "duringIsolationCheckpoint": "duringIsolation", "afterSyncCheckpoint": "afterSync",
                "mustLatchDuringIsolation": [1, 2, 3, 4, 5], "mustNotLatchDuringIsolation": [6],
                "mustLatchAfterSync": [1, 2, 3, 4, 5, 6], "mustStayUnlatchedAfterSync": [Int](),
                "member": 6, "expectCatchup": true,
                "checkpoint": "afterSync", "mustLatch": [1, 2, 3, 4, 5, 6], "mustNotLatch": [Int](),
            ])

        add("estop.isolation.localTriggerThenSyncLatchesOthers", "emergency", seed: 3508, runnerKey: "estopIsolation",
            specificRules: ["S-PARTITION-AND-CATCHUP", "S-ESTOP-LATCHED-SUBSET"],
            params: [
                "mode": "localTriggerSync",
                "duringIsolationCheckpoint": "duringIsolation", "afterSyncCheckpoint": "afterSync",
                "mustLatchDuringIsolation": [6], "mustNotLatchDuringIsolation": [1, 2, 3, 4, 5],
                "mustLatchAfterSync": [1, 2, 3, 4, 5, 6], "mustStayUnlatchedAfterSync": [Int](),
                "checkpoint": "afterSync", "mustLatch": [1, 2, 3, 4, 5, 6], "mustNotLatch": [Int](),
            ])

        add("estop.isolation.localTriggerManualResetSuppressesOldCatchup", "emergency", seed: 3509, runnerKey: "estopIsolation",
            specificRules: ["S-PARTITION-AND-CATCHUP", "S-ESTOP-LATCHED-SUBSET"],
            params: [
                "mode": "localResetSuppressesCatchup",
                "duringIsolationCheckpoint": "isolatedAfterReset", "resetBaselineCheckpoint": "isolatedAfterReset",
                "afterSyncCheckpoint": "afterSync",
                "mustLatchDuringIsolation": [Int](), "mustNotLatchDuringIsolation": [1, 2, 3, 4, 5, 6], "allowPreviouslyAppliedDuring": true,
                "mustLatchAfterSync": [1, 2, 3, 4, 5], "mustStayUnlatchedAfterSync": [6],
                "checkpoint": "afterSync", "mustLatch": [1, 2, 3, 4, 5], "mustNotLatch": [6],
                "allowPreviouslyApplied": true,
            ])
        // 上方 S-ESTOP-LATCHED-SUBSET 的 mustNotLatch[6] 加 allowPreviouslyApplied=true；mustNotLatch 判定只看锁存=false

        add("safety.estopBeforeNetwork.originWritesBlocked", "safety", seed: 3601, runnerKey: "estopBlockingSafety",
            specificRules: ["S-BLOCK-PROBE-LOCAL-SAFE", "S-ESTOP-LATCHED-SUBSET", "S-EVENT-COUNTS"],
            params: [
                "mode": "originBlocked", "origin": 2, "minProbes": 3,
                "checkpoint": "latched", "mustLatch": [1, 2, 3, 4, 5, 6], "mustNotLatch": [Int](), "minNetWrite": 3,
            ])

        add("safety.estopBeforeNetwork.hostRelayWritesBlocked", "safety", seed: 3602, runnerKey: "estopBlockingSafety",
            specificRules: ["S-BLOCK-PROBE-LOCAL-SAFE", "S-ESTOP-LATCHED-SUBSET", "S-EVENT-COUNTS"],
            params: [
                "mode": "hostRelayBlocked", "origin": 2, "minProbes": 10,
                "checkpoint": "latched", "mustLatch": [1, 2, 3, 4, 5, 6], "mustNotLatch": [Int](), "minNetWrite": 10,
            ], profileB: true)

        add("safety.returnAndLifecycleNotBlockedByNetwork", "safety", seed: 3603, runnerKey: "returnLifecycleBlocked",
            specificRules: ["S-MEMBERS-FAIL-CLOSED", "S-EVENT-COUNTS"],
            params: [
                "checkpoint": "afterStops", "members": [2], "expectedStage": "inRoom",
                "expectedAbortSubstring": "localDisable", "forbidFakeEstops": true,
                "requiredDropReasons": ["writeStallFailed"],
            ])

        add("safety.noRemoteResetForceEnableOrAutoResume", "safety", seed: 3604, runnerKey: "noRemoteResetEnable",
            specificRules: ["S-ESTOP-LATCHED-SUBSET", "S-STATE-FIELDS-EQUAL", "S-EVENT-COUNTS"],
            params: [
                "checkpoint": "stillLatched", "mustLatch": [1, 2, 3, 4, 5, 6], "mustNotLatch": [Int](),
                "fromCheckpoint": "afterManualReset", "toCheckpoint": "afterForgedEnable",
                "fields": ["localEnabled", "matchID", "readyConsent"], "members": [2, 3],
                "decisionCounts": ["decodeRejected": 3], "minNetDeliver": 5,
            ])

        add("safety.robotLinkIndependentOfRoomLinks", "safety", seed: 3605, runnerKey: "robotIndependence",
            specificRules: ["S-ROBOT-INDEPENDENT-CHECKPOINT", "S-MEMBERS-FAIL-CLOSED"],
            params: [
                "member": 2, "checkpoint": "afterRobotDrop", "robotConnection": "disconnected", "robotLinkKind": "wifi",
                "members": [2], "expectedStage": "inRoom", "expectedAbortSubstring": "robotLink", "forbidFakeEstops": true,
            ])

        add("safety.stationAndReadyStateMachine", "safety", seed: 3606, runnerKey: "stationReadyAuthority",
            specificRules: ["S-READY-STATION-MACHINE", "S-START-AND-PARTICIPANTS"],
            params: [
                "member": 2, "initialCp": "initial", "unassignedReadyAttemptCp": "unassignedReadyAttempt",
                "assignedCp": "assigned", "expectedStationAssigned": 1,
                "readyCheckpoint": "readyConfirmed", "movedCheckpoint": "stationMoved", "expectedStationAfterMove": 4,
                "unassignedCp": "unassignedAgain", "checkpoint": "hostBadStart", "expectStarted": false,
            ])

        add("safety.nonHostCannotForgeHostAuthority", "safety", seed: 3607, runnerKey: "nonHostForgery",
            specificRules: ["S-STATE-FIELDS-EQUAL", "S-EVENT-COUNTS"],
            params: [
                "fromCheckpoint": "beforeForgery", "toCheckpoint": "afterForgery",
                "fields": ["revision", "station", "isReady", "matchID", "localMatchState", "localEnabled"],
                "members": [3], "decisionCounts": ["rejected": 5], "minNetDeliver": 5,
            ])
        // 同时核对房主端 revision 不变：由 S-EVENT-COUNTS window 规则核对 host netWrite 增量不来自伪造命令
        specs[specs.count - 1].params["windowFromCp"] = "beforeForgery"
        specs[specs.count - 1].params["windowToCp"] = "afterForgery"
        specs[specs.count - 1].params["windowKind"] = "abort"
        specs[specs.count - 1].params["windowMaxWrites"] = 0

        return specs
    }
}
