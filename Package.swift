// swift-tools-version:6.0
// MatchSticks Driver Station — macOS 专用 FRC Driver Station（可行性研究报告 v1.1 §5.3 技术选型）
import PackageDescription

let swiftV5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "MatchSticksDriverStaion",
    defaultLocalization: "en", // 中英双语：中文文案即查找键，en.lproj 提供译文（键缺失回退中文）
    platforms: [.macOS(.v14)],
    products: [
        // C ABI over DSCore for the Tauri shell (macOS / Windows / Linux); built with --product DSCoreFFI
        .library(name: "DSCoreFFI", type: .dynamic, targets: ["DSCoreFFI"]),
        // 蓝牙联机 Stage P1 独立原型 C ABI（ADR-0030）：只依赖 DSCore，不接触控制环与安全门，不随应用打包
        .library(name: "DSCoreBluetoothProtoFFI", type: .dynamic, targets: ["DSCoreBluetoothProtoFFI"]),
    ],
    dependencies: [
        // 应用内自动更新（报告 §5.5 / CLAUDE.md 分发章；MIT，商用友好）。
        // 版本由 Package.resolved 钉住（随本文件入库）；升级属主动决策（通用 §6 版本冻结）。
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.7.0"),
    ],
    targets: [
        // 平台无关协议核心：NI 编解码、传输、20ms 控制环、看门狗
        .target(
            name: "DSCore",
            resources: [.process("Resources")], // 双语 en 表（Localization.swift 经 Bundle.module 查找）
            swiftSettings: swiftV5,
            // 本机 IPC 与安全随机在 Windows 上用到的系统库（advapi32：进程令牌；bcrypt：BCryptGenRandom）
            linkerSettings: [
                .linkedLibrary("advapi32", .when(platforms: [.windows])),
                .linkedLibrary("bcrypt", .when(platforms: [.windows])),
            ]
        ),
        // C ABI 桥接层：只依赖 DSCore，可在 macOS / Linux / Windows 构建（Tauri 壳经此调用核心）
        .target(
            name: "DSCoreFFI",
            dependencies: ["DSCore"],
            path: "Sources/DSCoreFFI",
            swiftSettings: swiftV5
        ),
        // 蓝牙联机 Stage P1 独立原型 C ABI（ADR-0030）：只依赖 DSCore，供 crates/mds-ble 实机原型调用，零控制面符号
        .target(
            name: "DSCoreBluetoothProtoFFI",
            dependencies: ["DSCore"],
            path: "Sources/DSCoreBluetoothProtoFFI",
            swiftSettings: swiftV5
        ),
        // SwiftUI 主应用（Sparkle 仅此目标依赖，DSCore 保持零外部依赖）
        .executableTarget(
            name: "MatchSticksDriverStaion",
            dependencies: [
                "DSCore",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            resources: [.process("Resources")],
            swiftSettings: swiftV5
        ),
        // roboRIO 模拟器（本机端到端验证用，报告 §6 设计决策 3「录制即测试」的最小起步）
        .executableTarget(
            name: "MatchSticksDriverStaionSim",
            dependencies: ["DSCore"],
            swiftSettings: swiftV5
        ),
        // AI 专用 CLI（Phase 1：纯只读底座，ADR-0022）。只依赖 DSCore，macOS / Linux / Windows 都能构建；
        // built with --product MatchSticksDriverStaionCLI
        .executableTarget(
            name: "MatchSticksDriverStaionCLI",
            dependencies: ["DSCore"],
            swiftSettings: swiftV5
        ),
        // 联机练习房间 5A 联测驱动的证据分析：读各实例的控制包记录，算切点、同步偏差与「不该有使能包」的判定。
        // 纯计算，只依赖 Foundation；驱动 DSCoreRoomBench 与回归测试 DSCoreTests 共用这一份实现，三平台一起编。
        .target(
            name: "DSCoreRoomBenchEvidence",
            path: "Tests/DSCoreRoomBenchEvidence",
            swiftSettings: swiftV5
        ),
        // 自带 runner 的回归测试（CLT 工具链无 XCTest/TestingMacros，swift run DSCoreTests 执行）。
        // 依赖 DSCoreFFI：Tauri 壳的后端门禁（CoreBridge）与协议核心同一套三平台断言（ADR-0021）。
        .executableTarget(
            name: "DSCoreTests",
            dependencies: ["DSCore", "DSCoreFFI", "DSCoreBluetoothProtoFFI", "DSCoreRoomBenchEvidence"],
            path: "Tests/DSCoreTests",
            swiftSettings: swiftV5
        ),
        // 联机练习房间 5A 的本机多实例联测驱动（docs/bench-checklist.md 2P-1；scripts/room-bench.sh 按需运行）。
        // 只用 DSCore / DSCoreFFI 的公开入口，不进全量清单，不随应用打包；built with --product DSCoreRoomBench
        .executableTarget(
            name: "DSCoreRoomBench",
            dependencies: ["DSCore", "DSCoreFFI", "DSCoreRoomBenchEvidence"],
            path: "Tests/DSCoreRoomBench",
            swiftSettings: swiftV5
        ),
    ]
)
