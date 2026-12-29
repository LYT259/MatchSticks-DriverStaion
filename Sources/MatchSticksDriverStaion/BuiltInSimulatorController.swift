import Foundation
import DSCore

/// 可注入的内置模拟器子进程句柄（生产实现包装 Foundation.Process，测试使用可控替身）。
protocol BuiltInSimulatorProcessHandle: AnyObject {
    var isRunning: Bool { get }
    var terminationStatus: Int32 { get }
    var onTerminate: (@Sendable (Int32) -> Void)? { get set }
    func launch() throws
    func terminate()
}

/// 生产环境的内置模拟器子进程包装。
/// 在 `run()` 之前安装 `terminationHandler`，避免进程极快退出时漏掉退出回调。
final class SystemBuiltInSimulatorProcess: BuiltInSimulatorProcessHandle {
    private let process: Process
    private let lock = NSLock()
    private var terminateCallback: (@Sendable (Int32) -> Void)?

    init(executableURL: URL, arguments: [String] = ["--quiet"]) {
        let p = Process()
        p.executableURL = executableURL
        p.arguments = arguments
        self.process = p
    }

    var isRunning: Bool { process.isRunning }
    var terminationStatus: Int32 { process.terminationStatus }

    var onTerminate: (@Sendable (Int32) -> Void)? {
        get {
            lock.lock(); defer { lock.unlock() }
            return terminateCallback
        }
        set {
            lock.lock()
            terminateCallback = newValue
            lock.unlock()
        }
    }

    func launch() throws {
        process.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            guard let self else { return }
            let callback: (@Sendable (Int32) -> Void)? = {
                self.lock.lock(); defer { self.lock.unlock() }
                return self.terminateCallback
            }()
            callback?(status)
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            throw error
        }
    }

    func terminate() {
        guard process.isRunning else { return }
        process.terminate()
    }
}

/// 内置模拟器可执行文件定位错误。
enum BuiltInSimulatorLocatorError: Error, Equatable {
    case missingExecutableDirectory
    case simulatorNotBundled(String)
}

/// 内置模拟器会话的临时连接目标覆盖（仅驻留内存，绝不写入 SettingsStore / UserDefaults）。
/// 只记录本次模拟器会话实际接管的字段：
/// - `manualIP`: 当用户保存的手动 IP 不是 `127.0.0.1` 时为 `"127.0.0.1"`；否则为 `nil`。
/// - `protocolKind`: 当用户保存的协议不是 `.ni` 时为 `.ni`；否则为 `nil`。
struct SimulatorTargetOverride: Equatable, Sendable {
    var manualIP: String?
    var protocolKind: DSClient.ProtocolKind?

    var hasAnyOverride: Bool {
        manualIP != nil || protocolKind != nil
    }

    static func resolve(savedManualIP: String, savedProtocolKind: DSClient.ProtocolKind) -> SimulatorTargetOverride? {
        let trimmedIP = savedManualIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = SimulatorTargetOverride(
            manualIP: trimmedIP == "127.0.0.1" ? nil : "127.0.0.1",
            protocolKind: savedProtocolKind == .ni ? nil : .ni
        )
        return candidate.hasAnyOverride ? candidate : nil
    }
}

enum BuiltInSimulatorStartResult: Equatable {
    case started(appliedTemporaryOverride: Bool)
    case blockedBySafetyLock
    case alreadyRunning
    case missingExecutableDirectory
    case simulatorNotBundled
    case launchFailed
}

enum BuiltInSimulatorStopResult: Equatable {
    case stopped(restoredTemporaryOverride: Bool)
    case blockedBySafetyLock
    case notRunning
}

/// 管理连接页内置模拟器的进程所有权、会话代次与临时连接覆盖。
/// 独立于 `DSModel` 的持久化设置，确保：
/// 1. 模拟器启动/退出不会把 `127.0.0.1` 或 `.ni` 写入持久化设置；
/// 2. 旧进程迟到的退出回调按会话代次过滤，不会覆盖新会话；
/// 3. 用户在模拟器运行时主动应用的新设置会接管所有权，退出模拟器时不再回滚；
/// 4. 应用退出时仅终止子进程并释放内存覆盖，不触发新的机器人连接。
@MainActor
@Observable
final class BuiltInSimulatorController {
    typealias ExecutableResolver = () -> Result<URL, BuiltInSimulatorLocatorError>
    typealias ProcessFactory = (URL) -> any BuiltInSimulatorProcessHandle
    typealias TerminationDispatcher = @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void

    private(set) var isRunning = false
    private(set) var targetOverride: SimulatorTargetOverride? = nil
    private(set) var statusMessage = ""

    private var activeSessionID: UInt64 = 0
    private var activeProcess: (any BuiltInSimulatorProcessHandle)?
    private var terminatingForAppQuit = false

    var executableResolver: ExecutableResolver
    var processFactory: ProcessFactory
    var dispatchTermination: TerminationDispatcher

    var onBeforeRestoreTarget: ((String) -> Void)?
    var onEffectiveTargetChanged: (() -> Void)?
    var onLog: ((String) -> Void)?

    init(
        executableResolver: @escaping ExecutableResolver = BuiltInSimulatorController.defaultExecutableResolver,
        processFactory: @escaping ProcessFactory = BuiltInSimulatorController.defaultProcessFactory,
        dispatchTermination: @escaping TerminationDispatcher = { block in
            Task { @MainActor in block() }
        }
    ) {
        self.executableResolver = executableResolver
        self.processFactory = processFactory
        self.dispatchTermination = dispatchTermination
    }

    nonisolated static func defaultExecutableResolver() -> Result<URL, BuiltInSimulatorLocatorError> {
        guard let dir = Bundle.main.executableURL?.deletingLastPathComponent() else {
            return .failure(.missingExecutableDirectory)
        }
        let simURL = dir.appendingPathComponent("MatchSticksDriverStaionSim")
        guard FileManager.default.fileExists(atPath: simURL.path) else {
            return .failure(.simulatorNotBundled(simURL.path))
        }
        return .success(simURL)
    }

    nonisolated static func defaultProcessFactory(_ url: URL) -> any BuiltInSimulatorProcessHandle {
        SystemBuiltInSimulatorProcess(executableURL: url, arguments: ["--quiet"])
    }

    func clearStatusMessage() {
        statusMessage = ""
    }

    /// 用户在模拟器运行期间主动更改连接目标时调用：释放本会话持有的临时覆盖所有权，
    /// 后续停止或退出模拟器时不会回滚用户的新选择。返回是否实际释放了临时覆盖。
    @discardableResult
    func relinquishTargetOverride() -> Bool {
        guard targetOverride != nil else { return false }
        targetOverride = nil
        return true
    }

    @discardableResult
    func start(
        connectionEditingLocked: Bool,
        savedManualIP: String,
        savedProtocolKind: DSClient.ProtocolKind
    ) -> BuiltInSimulatorStartResult {
        guard !connectionEditingLocked else { return .blockedBySafetyLock }
        guard !isRunning else { return .alreadyRunning }
        guard !terminatingForAppQuit else { return .launchFailed }

        let simURL: URL
        switch executableResolver() {
        case .success(let url):
            simURL = url
        case .failure(.missingExecutableDirectory):
            statusMessage = tr("无法定位模拟器，请检查应用是否完整。")
            onLog?(tr("无法定位 MatchSticksDriverStaionSim（无可执行目录）"))
            return .missingExecutableDirectory
        case .failure(.simulatorNotBundled(let path)):
            statusMessage = tr("当前应用未包含模拟器。请使用包含 MatchSticksDriverStaionSim 的完整应用。")
            onLog?(tr("未找到 MatchSticksDriverStaionSim：%@", path))
            return .simulatorNotBundled
        }

        let sessionID = activeSessionID &+ 1
        let process = processFactory(simURL)
        let deliver = dispatchTermination
        process.onTerminate = { [weak self] exitCode in
            guard let controller = self else { return }
            deliver {
                controller.handleProcessTerminated(sessionID: sessionID, exitCode: exitCode)
            }
        }

        do {
            try process.launch()
        } catch {
            process.onTerminate = nil
            statusMessage = tr("模拟器启动失败，连接设置未更改。")
            onLog?(tr("模拟器启动失败：%@（未改动手动 IP）", error.localizedDescription))
            return .launchFailed
        }

        activeSessionID = sessionID
        activeProcess = process
        isRunning = true

        let resolvedOverride = SimulatorTargetOverride.resolve(
            savedManualIP: savedManualIP,
            savedProtocolKind: savedProtocolKind
        )
        targetOverride = resolvedOverride

        if resolvedOverride != nil {
            onEffectiveTargetChanged?()
            statusMessage = tr("模拟器已启动，已临时切换到本机 127.0.0.1。")
            onLog?(tr("模拟器已启动（临时目标 127.0.0.1，原连接设置已保留）"))
            return .started(appliedTemporaryOverride: true)
        } else {
            statusMessage = tr("模拟器已启动，继续使用当前本机设置。")
            onLog?(tr("模拟器已启动（继续使用用户配置的 127.0.0.1）"))
            return .started(appliedTemporaryOverride: false)
        }
    }

    @discardableResult
    func stop(connectionEditingLocked: Bool) -> BuiltInSimulatorStopResult {
        guard !connectionEditingLocked else { return .blockedBySafetyLock }
        guard isRunning else { return .notRunning }

        let processToStop = activeProcess
        let hadOverride = targetOverride != nil

        // 先推进会话代次并解除所有权，避免随后到达的 terminationHandler 重复处理或误伤新会话。
        activeSessionID &+= 1
        activeProcess = nil
        isRunning = false

        if hadOverride {
            onBeforeRestoreTarget?("simulator stopped")
            targetOverride = nil
            onEffectiveTargetChanged?()
            statusMessage = tr("模拟器已停止，已恢复原连接设置。")
            onLog?(tr("模拟器已停止，已恢复原连接设置"))
        } else {
            statusMessage = tr("模拟器已停止。")
            onLog?(tr("模拟器已停止，保留当前连接设置"))
        }

        processToStop?.terminate()
        return .stopped(restoredTemporaryOverride: hadOverride)
    }

    /// 应用正在退出时仅终止内置模拟器进程并清理内存会话，不重新触发机器人连接。
    func terminateForAppQuit() {
        terminatingForAppQuit = true
        activeSessionID &+= 1
        let processToStop = activeProcess
        activeProcess = nil
        isRunning = false
        targetOverride = nil
        processToStop?.terminate()
    }

    private func handleProcessTerminated(sessionID: UInt64, exitCode: Int32) {
        guard !terminatingForAppQuit, sessionID == activeSessionID, isRunning else { return }

        let hadOverride = targetOverride != nil
        activeSessionID &+= 1
        activeProcess = nil
        isRunning = false

        if hadOverride {
            onBeforeRestoreTarget?("simulator exited")
            targetOverride = nil
            onEffectiveTargetChanged?()
            statusMessage = tr("模拟器已退出，已恢复原连接设置。")
            onLog?(tr("本机模拟器已退出（状态码 %d），已恢复原连接设置", exitCode))
        } else {
            statusMessage = tr("模拟器已退出。")
            onLog?(tr("本机模拟器已退出（状态码 %d），保留当前连接设置", exitCode))
        }
    }
}
