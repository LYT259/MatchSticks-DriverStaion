import Foundation

// MARK: - SettingsStore：偏好持久化（UserDefaults 封装，可注入 suite 供测试隔离）
//
// 品牌改名后新键前缀为 `matchsticks.`；旧 `ghds.` 键兼容规则：
// - 新键存在即唯一真值；只有新键完全缺失时才读旧键并补写新键（迁移）
// - 新键类型不符时不回退旧键：避免旧值经读取/回写链路覆盖新键
// - 正常 set 同步写新旧键：降级回旧版本仍能读到最新值（回滚支持）
// - set nil 是用户主动清除：同时删除新旧键，防止旧值复活（见 removeBoth）
// - 自定义测试前缀默认不启用旧前缀，防止意外读写生产设置

public final class SettingsStore {
    public static let defaultPrefix = "matchsticks."
    public static let legacyPrefix = "ghds."

    private let defaults: UserDefaults
    private let prefix: String
    private let legacyPrefix: String?

    public init(
        defaults: UserDefaults = .standard,
        prefix: String = SettingsStore.defaultPrefix,
        legacyPrefix: String? = nil
    ) {
        self.defaults = defaults
        self.prefix = prefix
        if let legacyPrefix {
            self.legacyPrefix = legacyPrefix
        } else if prefix == Self.defaultPrefix {
            self.legacyPrefix = Self.legacyPrefix
        } else {
            self.legacyPrefix = nil
        }
    }

    private func full(_ key: String) -> String { prefix + key }
    private func legacyFull(_ key: String) -> String? { legacyPrefix.map { $0 + key } }

    /// 新键存在即权威：类型不符按损坏处理（返回 nil），绝不回退旧键——
    /// 否则旧值会被调用方 didSet 回写，反过来覆盖新键。
    /// 只有新键完全缺失时才读取旧键，并补写新键完成迁移。
    private func migrated<T>(_ key: String, decode: (Any) -> T?) -> T? {
        if let raw = defaults.object(forKey: full(key)) {
            return decode(raw)
        }
        guard let legacyKey = legacyFull(key),
              let raw = defaults.object(forKey: legacyKey),
              let value = decode(raw) else { return nil }
        defaults.set(value, forKey: full(key))
        return value
    }

    /// 普通写入：新键是权威值；同时写旧键，旧版本降级后仍读到最新值（回滚支持）。
    private func write(_ key: String, _ value: Any) {
        defaults.set(value, forKey: full(key))
        if let legacyKey = legacyFull(key) {
            defaults.set(value, forKey: legacyKey)
        }
    }

    /// 显式清除（用户主动 set nil）：新旧键一起删除。只删新键会让迁移回退
    /// 把旧值重新读回来（“复活”）；因此这里是用户意图，不是普通覆盖。
    private func removeBoth(_ key: String) {
        defaults.removeObject(forKey: full(key))
        if let legacyKey = legacyFull(key) {
            defaults.removeObject(forKey: legacyKey)
        }
    }

    // MARK: 类型解码
    //
    // 以「持久化形态」判定数字种类：UserDefaults 本身按 plist 落盘，布尔 NSNumber 写成 <true/>/<false/>，
    // 整数 <integer>，浮点 <real>。旧实现查 CoreFoundation 的 CFBoolean/CFNumber 类型 ID，
    // Linux/Windows 无此 API；改为看同一 plist 序列化结果，语义不变（布尔不当整数读、整数不当布尔读、
    // 浮点不截断成整数），且三平台同一代码路径。

    private enum NumberKind {
        case boolean, integer, real, other
    }

    private static func numberKind(_ raw: Any) -> NumberKind {
        guard let number = raw as? NSNumber,
              let data = try? PropertyListSerialization.data(fromPropertyList: number, format: .xml, options: 0),
              let xml = String(data: data, encoding: .utf8)
        else { return .other }
        if xml.contains("<true/>") || xml.contains("<false/>") { return .boolean }
        if xml.contains("<integer>") { return .integer }
        if xml.contains("<real>") { return .real }
        return .other
    }

    private static func decodeString(_ raw: Any) -> String? {
        raw as? String
    }

    private static func decodeInt(_ raw: Any) -> Int? {
        guard let number = raw as? NSNumber, numberKind(number) == .integer else { return nil }
        return number.intValue
    }

    private static func decodeDouble(_ raw: Any) -> Double? {
        guard let number = raw as? NSNumber else { return nil }
        switch numberKind(number) {
        case .integer, .real: return number.doubleValue
        case .boolean, .other: return nil
        }
    }

    private static func decodeBool(_ raw: Any) -> Bool? {
        guard let number = raw as? NSNumber, numberKind(number) == .boolean else { return nil }
        return number.boolValue
    }

    // MARK: 读写

    public func string(_ key: String) -> String? {
        migrated(key, decode: Self.decodeString)
    }
    public func set(_ key: String, _ value: String?) {
        guard let value else { removeBoth(key); return }
        write(key, value)
    }

    public func integer(_ key: String) -> Int? {
        migrated(key, decode: Self.decodeInt)
    }
    public func set(_ key: String, _ value: Int) {
        write(key, value)
    }

    public func double(_ key: String) -> Double? {
        migrated(key, decode: Self.decodeDouble)
    }
    public func set(_ key: String, _ value: Double) {
        write(key, value)
    }

    public func bool(_ key: String) -> Bool? {
        migrated(key, decode: Self.decodeBool)
    }
    public func set(_ key: String, _ value: Bool) {
        write(key, value)
    }
}

// MARK: - RadioProbe：Robot Radio 可达性探测（真实机器人 = 10.T.E.AM.1:80）
//
// NI DS Diagnostics 的 Robot Radio 灯来自对 radio 网关的 ping；ICMP 需要特权，
// 这里用短超时 TCP 连接作为可达性代理（radio 自带 web 服务，端口 80 常开）。
// 2026-10-31 真机实测修正：OM5P 的 :80 可以回 RST（Connection refused）而 radio 在线——
// TCP 结局里 connected 与 refused 都证明主机活着；只有超时 / 不可达 / 其他错误才判离线。
//
// 2026-12-28（#545）离线判定分三类，一次静默超时不再直接翻灯：
// - 有应答（connected / refused）：立即在线，连续超时计数清零；
// - 明确失败（unreachable / error / 无目标 / 目标切换）：立即离线、不去抖——#221 的
//   严格绑定 `.noMatch` 与拔线后路由消失都落在这一类，拔线检测时延不变；
// - 静默超时（timedOut）：只记一次「未确认超时」并立刻补测，连续满
//   `offlineTimeoutStrikes` 次才离线（静默黑洞的检测上界 = 次数 × timeout，再加等首拍的时间）。
// Radio 状态只来自这里的探测结果，不看机器人 UDP 通信是否正常。

/// RadioProbe 的节拍与时间源。生产实现是 GCD 一次性定时器 + 单调钟；测试注入虚拟时间
/// 实现，不靠真实睡眠就能确定性地驱动整台状态机（RadioProbeStabilityTests）。
public protocol RadioProbeScheduler: AnyObject {
    /// 单调时钟（秒），只用来量一次探测花了多久
    var now: TimeInterval { get }
    /// 在 queue 上、delay 秒后调用 fire（一次性）。再次调用会替换尚未触发的那一次。
    func schedule(after delay: TimeInterval, leeway: TimeInterval, on queue: DispatchQueue,
                  fire: @escaping () -> Void)
    /// 取消尚未触发的节拍
    func cancel()
}

final class RadioProbeGCDScheduler: RadioProbeScheduler {
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?

    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func schedule(after delay: TimeInterval, leeway: TimeInterval, on queue: DispatchQueue,
                  fire: @escaping () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + max(0, delay), repeating: .never,
                       leeway: .milliseconds(Int((max(0, leeway) * 1000).rounded())))
        timer.setEventHandler(handler: fire)
        timer.resume()
        self.timer = timer
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        timer?.cancel()
        timer = nil
    }
}

public final class RadioProbe {
    public struct Configuration {
        /// 两次探测起点的间隔（秒）。沿用 2.0s：它只决定断线后多久开始第一次静默探测，
        /// 不是闪动的来源。
        public var interval: TimeInterval
        /// 单次探测的截止时间（秒）。2026-12-28 起默认 2.5s。
        ///
        /// 依据（2026-12-25 roboRIO 2.0 + OM5P 有线直连抓包，382 组探测）：macOS 对同网段主机的
        /// RST 有一次 ECN SYN-RST 回退——首个 RST 被忽略、1s 后重发不带 ECN 的 SYN，所以
        /// OM5P:80 的正常探测固定耗时 1.001s。再丢一个包，要到第 3 个 SYN 的 RST 才拿到
        /// ECONNREFUSED，16 次样本落在 2.0003–2.0030s。旧的 2.0s 截止正好卡在这里，每次单包
        /// 丢失都变成「看调度快慢」的赛跑。2.5s 给出约 0.5s 余量，仍低于连丢两包的 3.0s。
        public var timeout: TimeInterval
        public var port: UInt16
        /// 连续多少次静默超时才判离线。2：一轮没等到应答只说明这一次丢了包，
        /// 连续两轮都没等到才当链路真的静默。
        public var offlineTimeoutStrikes: Int
        /// 常规节拍允许系统合并的余量（秒），沿用原来的 1s；超时后的补测节拍不给余量。
        public var leeway: TimeInterval

        public init(interval: TimeInterval = 2.0, timeout: TimeInterval = 2.5, port: UInt16 = 80,
                    offlineTimeoutStrikes: Int = 2, leeway: TimeInterval = 1.0) {
            self.interval = interval
            self.timeout = timeout
            self.port = port
            self.offlineTimeoutStrikes = offlineTimeoutStrikes
            self.leeway = leeway
        }
    }

    /// 单次探测的原始终局。connected / refused 证明主机可达；timedOut 是静默，由状态机去抖；
    /// unreachable 与 error 是系统给出的明确失败。
    public enum Outcome: Equatable, Sendable {
        case connected
        case refused
        case timedOut
        case unreachable
        case error(errno: Int32)
    }

    /// 状态机对一次探测（或一次目标变化）的判定。`isReachable` 只在 reachable 与
    /// unreachable / probeFailed / noTarget / targetChanged / offline / stopped 之间翻转；
    /// timeoutUnconfirmed 不改判。
    public enum Verdict: Equatable, Sendable {
        case reachable(Outcome)
        case unreachable
        case probeFailed(errno: Int32)
        case noTarget
        case targetChanged
        case timeoutUnconfirmed(strikes: Int)
        case offline
        case stopped
    }

    public typealias Target = (host: String, port: UInt16)
    /// 一次探测：目标 + 截止时间 → 结局。默认走 `DSClient.boundedTCPConnect`；测试注入脚本化结果。
    public typealias Prober = (_ host: String, _ port: UInt16, _ timeout: TimeInterval) -> Outcome

    /// 自动模式 radio 探测目标（纯函数，可测）：
    /// - AUTO_SIM：本机模拟器 host + 非特权端口（默认 127.0.0.1:8080），与队号无关；
    /// - 普通自动：队号派生 10.T.E.1:80（radio 网关）。roboRIO 的手动地址不参与
    ///   radio 选址（2026-10-31：填手动 roboRIO IP 曾让 radio 灯误亮）；
    /// - manualIP：第三方 radio 的独立 IPv4 地址，优先于队号派生地址；空白等于未设置，
    ///   非法值返回 nil，避免回退到另一个地址造成假在线；
    /// - 队号与 manualIP 均未设置：nil（本轮不探测）。
    public static func autoTarget(autoSim: Bool,
                                  teamNumber: Int,
                                  manualIP: String? = nil,
                                  teamPort: UInt16 = 80,
                                  simHost: String = "127.0.0.1",
                                  simPort: UInt16 = 8080) -> (host: String, port: UInt16)? {
        if autoSim { return (simHost, simPort) }
        if let manualIP {
            let host = manualIP.trimmingCharacters(in: .whitespacesAndNewlines)
            if !host.isEmpty {
                guard isValidIPv4(host) else { return nil }
                return (host, teamPort)
            }
        }
        guard teamNumber > 0 else { return nil }
        return (String(format: "10.%d.%d.1", teamNumber / 100, teamNumber % 100), teamPort)
    }

    private static func isValidIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3 &&
                part.allSatisfy { $0 >= "0" && $0 <= "9" } &&
                UInt8(part) != nil
        }
    }

    /// Radio 探测专用：关闭这个套接字的 TCP ECN 发起（Darwin 的 `TCP_ENABLE_ECN` 写 0）。
    ///
    /// XNU 的 ECN SYN-RST 回退（见 `timeout` 的注释）只在 SYN 带过 ECN 时触发；内核里 socket
    /// 选项优先于系统开关（`tcp_set_ecn`），写入后 SYN 不带 ECE/CWR，RST 会被直接接受。
    /// 这是 SDK 头文件里的公开选项，xnu-10002（macOS 14）起编号不变；只动这一个探测套接字，
    /// 不碰 `net.inet.tcp.ecn` 这类全局配置。其他平台默认不发起 ECN，不需要也不编译这段。
    /// 返回内核是否接受；不接受时探测照常进行，只是回到带 ECN 的路径。
    @discardableResult
    public static func disableECNInitiation(_ fd: Int32) -> Bool {
        #if os(macOS)
        var zero: Int32 = 0
        return setsockopt(fd, IPPROTO_TCP, TCP_ENABLE_ECN, &zero,
                          socklen_t(MemoryLayout<Int32>.size)) == 0
        #else
        return false
        #endif
    }

    /// 默认探测器：真实 TCP 连接。
    public static let tcpProber: Prober = { host, port, timeout in
        switch DSClient.boundedTCPConnect(
            to: host, port: port, timeout: timeout, strictInterfaceBinding: true,
            socketPreparation: { _ = RadioProbe.disableECNInitiation($0) }) {
        case .connected(let fd):
            SocketCompat.closeSocket(fd)
            return .connected
        case .refused: return .refused
        case .timedOut: return .timedOut
        case .unreachable: return .unreachable
        case .error(let errno): return .error(errno: errno)
        }
    }

    /// 返回 nil = 本轮不探测（队伍号未设置等）
    public var hostProvider: () -> Target? = { nil }
    /// 在 probe queue 上回调，只在可达性翻转时调用
    public var onResult: ((Bool) -> Void)?
    /// 每一次判定都回调（含不改判的 timeoutUnconfirmed），供诊断；同样在 probe queue 上
    public var onVerdict: ((Verdict) -> Void)?
    /// 探测器，须在 start() 之前换好
    public var prober: Prober = RadioProbe.tcpProber

    public let configuration: Configuration

    private let scheduler: any RadioProbeScheduler
    private let queue = DispatchQueue(label: "matchsticks.driverstaion.radio-probe", qos: .utility)
    private let lock = NSLock()
    private var reachableValue = false
    private var attemptsValue = 0
    private var running = false
    /// 每次 start / stop 加一；旧节拍与在途探测拿着旧值回来时一律作废
    private var epoch: UInt64 = 0
    private var inFlight = false
    private var hasTarget = false
    private var currentTarget: Target?
    private var consecutiveTimeouts = 0
    private var verdictValue: Verdict = .noTarget

    public init(configuration: Configuration = Configuration(),
                scheduler: (any RadioProbeScheduler)? = nil) {
        self.configuration = configuration
        self.scheduler = scheduler ?? RadioProbeGCDScheduler()
    }

    deinit {
        scheduler.cancel()
    }

    public var isReachable: Bool {
        lock.lock(); defer { lock.unlock() }
        return reachableValue
    }

    /// 最近一次判定（测试与诊断用）
    public var lastVerdict: Verdict {
        lock.lock(); defer { lock.unlock() }
        return verdictValue
    }

    /// 探测次数（测试用；stop() 后读取）
    public var probeAttempts: Int {
        lock.lock(); defer { lock.unlock() }
        return attemptsValue
    }

    /// 开始（或重新开始）探测：旧目标的状态与连续超时计数一律作废，立即探第一次。
    public func start() {
        lock.lock()
        running = true
        epoch &+= 1
        let expected = epoch
        lock.unlock()
        queue.async { [weak self] in self?.restart(expectedEpoch: expected) }
    }

    /// 停止探测：在途探测的结果不再生效，可达性回落为 false。
    public func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        epoch &+= 1
        let notify = reachableValue
        reachableValue = false
        consecutiveTimeouts = 0
        hasTarget = false
        currentTarget = nil
        verdictValue = .stopped
        lock.unlock()
        guard wasRunning || notify else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.scheduler.cancel()
            self.onVerdict?(.stopped)
            if notify { self.onResult?(false) }
        }
    }

    /// 测试用：等 probe queue 上已排队的收尾（start / stop 的清理与回调）执行完。
    /// 不能在 probe queue 自己上面调用。
    public func waitUntilQueuedWorkCompletes() {
        queue.sync {}
    }

    private func restart(expectedEpoch: UInt64) {
        lock.lock()
        guard running, epoch == expectedEpoch else {
            lock.unlock()
            return
        }
        scheduler.cancel()
        let notify = reachableValue
        reachableValue = false
        consecutiveTimeouts = 0
        hasTarget = false
        currentTarget = nil
        scheduleLocked(after: 0, leeway: 0)
        lock.unlock()
        if notify { onResult?(false) }
    }

    private func scheduleLocked(after delay: TimeInterval, leeway: TimeInterval) {
        let expected = epoch
        scheduler.schedule(after: delay, leeway: leeway, on: queue) { [weak self] in
            self?.fire(expectedEpoch: expected)
        }
    }

    /// 一拍：先对目标（换了就清旧状态），再探测、判定并排下一拍。生产环境在 probe queue 上执行。
    private func fire(expectedEpoch: UInt64) {
        let observed = hostProvider()
        lock.lock()
        guard running, epoch == expectedEpoch, !inFlight else {
            lock.unlock()
            return
        }
        var pending: [(result: Bool?, verdict: Verdict?)] = []
        if hasTarget, !Self.sameTarget(observed, currentTarget) {
            invalidateTargetLocked(observed, pending: &pending)
        }
        hasTarget = true
        currentTarget = observed

        guard let target = observed else {
            scheduleLocked(after: configuration.interval, leeway: configuration.leeway)
            lock.unlock()
            emit(pending)
            return
        }
        inFlight = true
        attemptsValue += 1
        lock.unlock()

        let startedAt = scheduler.now
        let outcome = prober(target.host, target.port, configuration.timeout)
        let elapsed = max(0, scheduler.now - startedAt)

        // 探测期间目标可能被换掉：结果只属于发起时的那个目标
        let observedAfter = hostProvider()
        lock.lock()
        inFlight = false
        guard running, epoch == expectedEpoch else {
            // 停止或重启过：迟到结果作废，也不再排下一拍
            lock.unlock()
            emit(pending)
            return
        }
        if !Self.sameTarget(observedAfter, target) {
            invalidateTargetLocked(observedAfter, pending: &pending)
            currentTarget = observedAfter
            scheduleLocked(after: 0, leeway: 0) // 新目标立刻探，不等一个 interval
            lock.unlock()
            emit(pending)
            return
        }

        let notify: Bool? // 翻转后的新值；没翻转为 nil
        let verdict: Verdict
        let delay: TimeInterval
        let leeway: TimeInterval
        switch outcome {
        case .connected, .refused:
            consecutiveTimeouts = 0
            notify = setReachableLocked(true) ? true : nil
            verdict = .reachable(outcome)
            delay = max(0, configuration.interval - elapsed)
            leeway = configuration.leeway
        case .unreachable:
            consecutiveTimeouts = 0
            notify = setReachableLocked(false) ? false : nil
            verdict = .unreachable
            delay = max(0, configuration.interval - elapsed)
            leeway = configuration.leeway
        case .error(let code):
            consecutiveTimeouts = 0
            notify = setReachableLocked(false) ? false : nil
            verdict = .probeFailed(errno: code)
            delay = max(0, configuration.interval - elapsed)
            leeway = configuration.leeway
        case .timedOut:
            consecutiveTimeouts += 1
            if consecutiveTimeouts >= configuration.offlineTimeoutStrikes {
                notify = setReachableLocked(false) ? false : nil
                verdict = .offline
            } else {
                notify = nil // 未确认超时不改判，也不回调
                verdict = .timeoutUnconfirmed(strikes: consecutiveTimeouts)
            }
            // 超时的探测已经等满 timeout，下一拍立刻补测：恢复快，确认离线也只花 strikes × timeout
            delay = 0
            leeway = 0
        }
        verdictValue = verdict
        pending.append((notify, verdict))
        scheduleLocked(after: delay, leeway: leeway)
        lock.unlock()
        emit(pending)
    }

    /// 目标变了：旧目标的可达性与连续超时计数都不再适用。调用方持锁，并负责更新 currentTarget。
    private func invalidateTargetLocked(_ newTarget: Target?,
                                        pending: inout [(result: Bool?, verdict: Verdict?)]) {
        consecutiveTimeouts = 0
        if reachableValue {
            reachableValue = false
            pending.append((false, nil))
        }
        let verdict: Verdict = newTarget == nil ? .noTarget : .targetChanged
        verdictValue = verdict
        pending.append((nil, verdict))
    }

    /// 返回值：是否真的翻转了（需要回调）
    @discardableResult
    private func setReachableLocked(_ value: Bool) -> Bool {
        guard reachableValue != value else { return false }
        reachableValue = value
        return true
    }

    private func emit(_ pending: [(result: Bool?, verdict: Verdict?)]) {
        for item in pending {
            if let verdict = item.verdict { onVerdict?(verdict) }
            if let result = item.result { onResult?(result) }
        }
    }

    private static func sameTarget(_ a: Target?, _ b: Target?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (x?, y?): return x.host == y.host && x.port == y.port
        default: return false
        }
    }
}
