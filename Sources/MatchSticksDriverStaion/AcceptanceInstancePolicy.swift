import AppKit
import DSCore

// MARK: 自动化测试实例：验收钩子生效时的标识、重新打开提示与「以正常模式重开」（#619）
//
// 验收钩子（MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 / _WINDOW_SCREEN=builtin）由启动方经环境变量带入：
// AI 会话、E2E 与升级链脚本都这样启动应用（规则见 AGENTS.md「工作流」）。钩子只作用于那一次启动的
// 进程，正常启动（访达 / Dock）不带它。但 macOS 对已在运行的应用，访达再双击不会新开一份，只是切回
// 已经开着的窗口——人从测试会话手里接过来的往往就是那个被静音的实例（2026-12-25 真机台架：用户在
// 同一进程里使能 / 急停却听不到音效）。所以钩子生效时：① 窗口上常驻「自动化测试实例」标识；
// ② 被重新打开时提示，并给出「退出并以正常模式重开」的出路。未设钩子时这里全部是空操作。

@MainActor
enum AcceptanceInstancePolicy {
    /// 这次启动带进来的验收钩子；任一生效即「自动化测试实例」。
    struct Hooks: Equatable, Sendable {
        var muted = false
        var windowPlaced = false
        var isActive: Bool { muted || windowPlaced }

        init(muted: Bool = false, windowPlaced: Bool = false) {
            self.muted = muted
            self.windowPlaced = windowPlaced
        }

        init(environment: [String: String]) {
            // 与 SoundOutputMute / WindowScreenPolicy 读同一组变量（含旧前缀回退），不另立判定。
            // 字面量 "builtin" 即 WindowScreenPolicy.builtinValue（主线程隔离，这里取不到；测试核对两者一致）。
            muted = SoundOutputMute.isMuted(environment: environment)
            windowPlaced = DSEnvironment.string("WINDOW_SCREEN", environment: environment) == "builtin"
        }
    }

    /// 离屏基准截图（UiReferenceSnapshots，Tauri 像素对照的底图）跳过窗口附属件；标识同属此类，一并不画。
    static func isChromeSuppressed(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY"] == "1"
    }

    /// 标识文案：静音时点明，否则只说明是自动化测试实例。
    static func badgeTitle(_ hooks: Hooks) -> String {
        hooks.muted ? tr("自动化测试实例 · 已静音") : tr("自动化测试实例")
    }

    /// 紧凑形式（Mini 标题栏）：只说最要紧的那一点。
    static func compactBadgeTitle(_ hooks: Hooks) -> String {
        hooks.muted ? tr("已静音") : tr("自动化测试实例")
    }

    /// 生效钩子的清单，如「音效静音（音量 0）、窗口只落内建屏」。
    static func activeHookDescription(_ hooks: Hooks) -> String {
        var items: [String] = []
        if hooks.muted { items.append(tr("音效静音（音量 0）")) }
        if hooks.windowPlaced { items.append(tr("窗口只落内建屏")) }
        return items.joined(separator: LanguageManager.shared.currentEffective == .chinese ? "、" : ", ")
    }

    static func badgeHelp(_ hooks: Hooks) -> String {
        tr("这个实例是自动化测试带验收参数启动的：%@。它不是正常使用状态；要正常使用请退出后从访达重新打开。",
           activeHookDescription(hooks))
    }

    static func reopenMessage(_ hooks: Hooks) -> String {
        tr("这个窗口是自动化测试启动的实例：%@。日常使用请退出后重新打开。", activeHookDescription(hooks))
    }

    /// 「退出并以正常模式重开」的门禁：与更新重启（UpdateSafetyGate）同一安全语义——未使能、未连接、
    /// 无急停；只换成重开的措辞。判定与 UpdateSafetyGate.evaluate 的一致性由 acceptanceInstanceTests 按全组合核对。
    static func relaunchBlockReason(enabled: Bool, commConnected: Bool, estopEngaged: Bool) -> String? {
        if enabled { return tr("机器人使能中——重开会中断控制包，先失能") }
        if commConnected { return tr("通信活跃（已连接机器人）——重开会中断控制包，先断开连接") }
        if estopEngaged { return tr("急停锁存中——复位急停后才能重开") }
        return nil
    }

    /// 等 pid 退出后再启动应用的 /bin/sh 脚本。位置参数：$1 要等的进程号，$2 应用包路径，$3 等待上限
    /// （0.2 秒一拍），其余是「正常模式」的环境（KEY=VALUE）。路径与环境值全走位置参数，不插值进脚本体。
    static let relaunchHelperScript = """
    i=0
    bundle="$2"
    while kill -0 "$1" 2>/dev/null && [ "$i" -lt "$3" ]; do /bin/sleep 0.2; i=$((i + 1)); done
    [ "$i" -lt "$3" ] || exit 0
    shift 3
    exec /usr/bin/env -i "$@" /usr/bin/open "$bundle"
    """

    static func relaunchHelperArguments(pid: Int32, bundlePath: String, environment: [String: String],
                                        maximumWaitSeconds: TimeInterval = 30) -> [String] {
        let ticks = max(1, Int((maximumWaitSeconds / 0.2).rounded()))
        let variables = environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        return ["-c", relaunchHelperScript, "matchsticks-relaunch", String(pid), bundlePath, String(ticks)] + variables
    }

    /// 「正常模式」的环境 = 登录会话给 GUI 应用的基线变量（与访达双击一致），不含任何测试 / 验收变量。
    /// open 与 NSWorkspace 启动都会把调用方的环境原样传给新进程（2026-12-29 实测，`man open` 亦有说明），
    /// 所以不能直接 open：必须 env -i 清空后只给这一组。身份取自用户记录而不是当前环境——测试可能改写过 HOME。
    /// XPC_FLAGS / XPC_SERVICE_NAME 有意不设：launchd 会给自己启动的应用补默认值（XPC_FLAGS=1、
    /// XPC_SERVICE_NAME=application.<bundle id>.…），与访达启动的完全一致；带上终端式的 0x0 / 0 反而会盖掉它
    /// （2026-12-29 打包版实测：不设时新进程的 13 个变量与访达打开的逐项相同）。
    static func normalLaunchEnvironment(current: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "COMMAND_MODE": "unix2003",
        ]
        if let record = getpwuid(getuid()) {
            environment["HOME"] = String(cString: record.pointee.pw_dir)
            environment["USER"] = String(cString: record.pointee.pw_name)
            environment["LOGNAME"] = String(cString: record.pointee.pw_name)
            environment["SHELL"] = String(cString: record.pointee.pw_shell)
        }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        if confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 {
            let directory = String(cString: buffer)
            environment["TMPDIR"] = directory.hasSuffix("/") ? directory : directory + "/"
        }
        // 这两个是登录会话逐用户下发的，无法凭空重算；当前进程带着就沿用，没有就不设（系统按默认处理）。
        for name in ["__CF_USER_TEXT_ENCODING", "SSH_AUTH_SOCK"] {
            if let value = current[name], !value.isEmpty { environment[name] = value }
        }
        return environment
    }
}

/// 应用级的自动化测试实例状态：主窗口与 Mini 共用。未带钩子时它什么都不做。
@MainActor
@Observable
final class AcceptanceInstanceContext {
    let hooks: AcceptanceInstancePolicy.Hooks
    /// 主窗口标题行与 Mini 标题栏是否显示常驻标识。
    let showsBadge: Bool
    /// 要重新启动的应用包；裸跑的可执行文件（非 .app）开不了。
    let bundlePath: String

    /// 「以正常模式重开」提示正在显示。
    private(set) var reopenPromptShown = false
    private(set) var relaunchAttempts = 0

    /// 测试注入：代替派生 helper 与 NSApp.terminate。
    var spawnForTest: (( _ executable: String, _ arguments: [String], _ environment: [String: String]) -> Void)?
    var terminateForTest: (() -> Void)?

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
         bundlePath: String = Bundle.main.bundlePath) {
        hooks = AcceptanceInstancePolicy.Hooks(environment: environment)
        showsBadge = hooks.isActive && !AcceptanceInstancePolicy.isChromeSuppressed(environment: processEnvironment)
        self.bundlePath = bundlePath
    }

    /// 人从 Dock / 访达重新打开了这个已在运行的应用。只有钩子生效的实例才有提示。
    func noteReopen(hasVisibleWindows: Bool) {
        guard hooks.isActive else { return }
        reopenPromptShown = true
        Diag.write("自动化测试实例被重新打开：已显示「以正常模式重开」提示"
            + "（静音=\(hooks.muted ? "是" : "否")，落屏=\(hooks.windowPlaced ? "是" : "否")，"
            + "有可见窗口=\(hasVisibleWindows ? "是" : "否")）")
    }

    func dismissReopenPrompt() {
        reopenPromptShown = false
    }

    /// 只有打包在 .app 里才谈得上重开；裸跑（.build 里直接执行）时 open 不了。
    var canOfferRelaunch: Bool { bundlePath.hasSuffix(".app") }

    /// 重开按钮当前被什么拦住；nil = 可以重开。先看更新（退出即安装会与重开抢着替换应用包），再看安全门。
    func relaunchBlockReason(model: DSModel, updateReady: Bool) -> String? {
        if updateReady { return tr("新版本已下载，退出时会自动安装；安装完成后请从访达重新打开") }
        if !canOfferRelaunch { return tr("只有打包在应用包里运行时才能以正常模式重开") }
        return AcceptanceInstancePolicy.relaunchBlockReason(
            enabled: model.enabled, commConnected: model.commConnected, estopEngaged: model.estopEngaged
        )
    }

    /// 退出并以正常模式重开：派一个脱离本进程的 helper 等本进程退出后再启动应用，随后本进程正常退出。
    /// 不在本进程还在时启动新实例——两个实例会同时抢 UDP 1110 / 1150 等固定端口。
    /// 返回 false = 派生失败（提示保持显示，应用不退出）。
    @discardableResult
    func relaunchInNormalMode(pid: Int32 = ProcessInfo.processInfo.processIdentifier) -> Bool {
        let arguments = AcceptanceInstancePolicy.relaunchHelperArguments(
            pid: pid, bundlePath: bundlePath, environment: AcceptanceInstancePolicy.normalLaunchEnvironment()
        )
        if let spawnForTest {
            spawnForTest("/bin/sh", arguments, Self.helperEnvironment)
        } else {
            guard Self.spawnDetachedHelper(arguments: arguments) else {
                Diag.write("自动化测试实例：以正常模式重开失败——没有派生出等待退出的启动器")
                return false
            }
        }
        relaunchAttempts += 1
        reopenPromptShown = false
        Diag.write("自动化测试实例：以正常模式重开——已派生等待退出的启动器，本进程即将正常退出")
        if let terminateForTest { terminateForTest() } else { NSApp.terminate(nil) }
        return true
    }

    /// helper 自己也不带测试变量：它只用绝对路径，最后以 env -i 起干净的新实例。
    static let helperEnvironment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]

    private static func spawnDetachedHelper(arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = arguments
        process.environment = helperEnvironment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            return true
        } catch {
            return false
        }
    }
}
