// DSCoreRoomBench — 编排器：规划端口、拉起模拟器与 DS 实例、标定时钟，收尾后读证据出结论。
//
// 场景步骤在 Scenarios.swift。所有子进程都是本进程拉起的；收尾只结束它们，并在结束时复核每个规划端口都已释放。
import Foundation
import DSCore
import DSCoreFFI
import DSCoreRoomBenchEvidence

func benchRunMain(_ arguments: [String]) -> Never {
    // 实例被 kill -9 之后，编排器往它已经没人读的标准输入写命令会触发 SIGPIPE。默认处置是直接结束进程，
    // 编排器会不留一句话地退出。忽略它：write 回 EPIPE，命令通道那头读到 EOF，按「实例已关闭」处理。
    signal(SIGPIPE, SIG_IGN)
    var options = BenchRun.Options()
    var iterator = arguments.makeIterator()
    while let flag = iterator.next() {
        switch flag {
        case "--out": options.out = iterator.next() ?? ""
        case "--sim": options.sim = iterator.next() ?? ""
        case "--sha": options.sha = iterator.next() ?? ""
        case "--port-base": options.portBase = UInt16(iterator.next() ?? "") ?? options.portBase
        case "--clean-rounds": options.cleanRounds = max(1, Int(iterator.next() ?? "") ?? options.cleanRounds)
        case "--negative-control": options.negativeControl = iterator.next() ?? ""
        default: break
        }
    }
    guard !options.out.isEmpty, !options.sim.isEmpty else {
        FileHandle.standardError.write(Data("run: 需要 --out <证据目录> 与 --sim <MatchSticksDriverStaionSim 路径>（可选 --sha、--port-base、--clean-rounds、--negative-control）\n".utf8))
        exit(2)
    }
    guard FileManager.default.isExecutableFile(atPath: options.sim) else {
        FileHandle.standardError.write(Data("run: 模拟器不可执行：\(options.sim)\n".utf8))
        exit(2)
    }
    if !options.negativeControl.isEmpty, BenchRun.negativeControls[options.negativeControl] == nil {
        FileHandle.standardError.write(Data("run: 不认识的负对照「\(options.negativeControl)」，可用：\(BenchRun.negativeControls.keys.sorted().joined(separator: "、"))\n".utf8))
        exit(2)
    }
    options.selfPath = CommandLine.arguments[0]
    // 入口脚本会先往证据目录写环境文件；这里的判据是本驱动自己的检查记录——有就不覆盖旧证据。
    if FileManager.default.fileExists(atPath: options.out + "/checks.jsonl") {
        FileHandle.standardError.write(Data("run: 证据目录里已有 checks.jsonl：不覆盖旧证据，换一个目录\n".utf8))
        exit(2)
    }
    // 三份证据记录（checks / scenario / rounds）在 BenchRun.init 里就打开着写：目录要先建出来；
    // 建不出记录就立刻失败，不带着残缺的证据把整轮跑完（#336）
    do {
        try FileManager.default.createDirectory(atPath: options.out, withIntermediateDirectories: true)
    } catch {
        FileHandle.standardError.write(Data("run: 建不了证据目录 \(options.out)：\(error)\n".utf8))
        exit(2)
    }
    let run = BenchRun(options: options)
    guard run.checks != nil, run.scenario != nil, run.roundLog != nil else {
        FileHandle.standardError.write(Data("run: 在证据目录里建不出 checks.jsonl / scenario.jsonl / rounds.jsonl（不可写？）：\(options.out)\n".utf8))
        exit(2)
    }
    run.run()
}

/// 对一份已有的证据目录离线重算：不起任何进程，把 run 收尾后的那段事后分析再跑一遍，结果写进另一个目录。
/// 证据目录只读。局的结束时刻与是否自然跑完取自那份证据自己写的 sync-deviation.json（rounds.jsonl 里没有这两项）；
/// 关键时刻取自 latencies.json（只计时、没记合格上限的事件不判上限，事件之后不该再有使能包照样判）。
/// 这份文件里自相矛盾的记失败（#408）：发出时刻晚于处理完成的时刻、after 与两个时刻对不上、记下的读数（首个失能包、数起的时刻、毫秒数）
/// 与按控制包记录重算的对不上。没记合格上限的命令类事件，使能包照样判、上限点名记未验证。
/// 更早的驱动没记发出时刻与合格上限的不算问题（#413）：口径定不下来的从首个失能包之后判，那一段没有使能包也只算未验证。
/// 倒数段的零使能断言按 rounds.jsonl 派生（每局每个参赛实例一段）；没记武装时刻或统一开赛时刻的记未验证。
/// zero-enable-windows.json 当作一份登记清单核对（#407）：条数对 summary.json 记的总数与分类计数，倒数段对局次记录，
/// 场景登记的断言对联测计划；少了、多了、重复、错配都记失败，不因为「剩下的都通过了」就报告通过。
///
/// 证据文件是外部输入（#374）：缺字段、类型不对、彼此对不上，都记成「证据完整性」的检查——缺损的明确判失败，
/// 定不下来的记未验证；任何情况都不越界、不强解包、不溢出。退出码：0 = 全部通过、没有未验证；1 = 有不通过的检查；
/// 2 = 没法分析（参数不对、缺 rounds.jsonl、结果目录写不了、局次清单读不出来）；3 = 没有不通过的检查，但有未验证的。
func benchReanalyzeMain(_ arguments: [String]) -> Never {
    var evidence = ""
    var out = ""
    var iterator = arguments.makeIterator()
    while let flag = iterator.next() {
        switch flag {
        case "--evidence": evidence = iterator.next() ?? ""
        case "--out": out = iterator.next() ?? ""
        default: break
        }
    }
    guard !evidence.isEmpty, !out.isEmpty else {
        FileHandle.standardError.write(Data("reanalyze: 需要 --evidence <已有证据目录> 与 --out <结果目录>（两者不能是同一个目录，结果目录也不能在证据目录里面）\n".utf8))
        exit(2)
    }
    let source = URL(fileURLWithPath: evidence).standardizedFileURL.path
    let target = URL(fileURLWithPath: out).standardizedFileURL.path
    guard FileManager.default.fileExists(atPath: source + "/rounds.jsonl") else {
        FileHandle.standardError.write(Data("reanalyze: 证据目录里没有 rounds.jsonl：\(source)\n".utf8))
        exit(2)
    }
    guard target != source, !target.hasPrefix(source + "/") else {
        FileHandle.standardError.write(Data("reanalyze: 结果目录不能是证据目录本身或在它里面（证据目录只读）：\(target)\n".utf8))
        exit(2)
    }
    if let names = try? FileManager.default.contentsOfDirectory(atPath: target), !names.isEmpty {
        FileHandle.standardError.write(Data("reanalyze: 结果目录不是空的，不覆盖：\(target)\n".utf8))
        exit(2)
    }
    do {
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        var options = BenchRun.Options()
        options.out = target
        options.reanalysisOf = source
        if let text = try? String(contentsOfFile: source + "/summary.json", encoding: .utf8) { options.sha = EvidenceFiles.baselineSHA(text: text) ?? "" }
        let run = BenchRun(options: options)
        // 三份记录建不出来就立刻结束（#336 对 run 的同一条要求）：否则结果只打在屏幕上，checks.jsonl 并不存在
        guard run.checks != nil, run.scenario != nil, run.roundLog != nil else {
            FileHandle.standardError.write(Data("reanalyze: 在结果目录里建不出 checks.jsonl / scenario.jsonl / rounds.jsonl（不可写？）：\(target)\n".utf8))
            exit(2)
        }
        // 局次清单读不出来就不往下分析：每一段窗口的起止都从它来
        if run.loadEvidence(from: source) { run.analyze() }
        run.writeSummary()
        exit(run.failures > 0 ? 1 : (run.unverifiedCount > 0 ? 3 : 0))
    } catch {
        FileHandle.standardError.write(Data("reanalyze: \(error)\n".utf8))
        exit(2)
    }
}

/// 一个 DS 实例（编排器这一侧的句柄）：往它的标准输入写命令，从它的标准输出收回复。
final class InstanceHandle: @unchecked Sendable {
    let identifier: String
    let name: String
    /// 这一次进程的证据目录。同一个实例重启后换目录（H → H-2），上一次进程留下的记录不被覆盖。
    private(set) var directory: String
    let controlPort: UInt16
    let responsePort: UInt16
    let tcpPort: UInt16
    let gate: String
    let roomSeed: UInt64?
    private(set) var process: Process?
    /// 这个实例历次启动的进程（按启动先后）。收尾时逐个记退出状态，被场景 kill -9 的那一次也留在里面。
    private(set) var launched: [Process] = []
    private(set) var startedAt: UInt64 = 0
    private var stdin: FileHandle?
    private let condition = NSCondition()
    private var replies: [Int: [String: Any]] = [:]
    private var nextID = 0
    private let callLock = NSLock()
    private var closed = false
    private var outLog: JSONLWriter?

    init(identifier: String, name: String, directory: String, ports: (control: UInt16, response: UInt16, tcp: UInt16),
         gate: String, roomSeed: UInt64?) {
        self.identifier = identifier
        self.name = name
        self.directory = directory
        controlPort = ports.control
        responsePort = ports.response
        tcpPort = ports.tcp
        self.gate = gate
        self.roomSeed = roomSeed
    }

    var pid: Int32 { process?.processIdentifier ?? 0 }
    var isRunning: Bool { process?.isRunning ?? false }

    /// 重启前换证据目录（之后的配置、回复记录和实例自己写的文件都落在新目录里）。
    func relocate(to directory: String) {
        self.directory = directory
    }

    func attach(process: Process, launch: Int, stdin: FileHandle, stdout: FileHandle) {
        self.process = process
        launched.append(process)
        self.stdin = stdin
        startedAt = benchNowNS()
        condition.lock()
        closed = false
        replies.removeAll()
        condition.unlock()
        outLog = JSONLWriter(path: directory + "/replies-" + String(launch) + ".jsonl")
        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            self.readerLoop(stdout)
        }
    }

    // 直接读管道描述符：本机 Foundation 的 readData(ofLength:) 在管道上会一直等满指定字节数才返回（实测），
    // 一行几十字节的回复要等到别的回复凑满 64 KiB 才交得出来。
    private func readerLoop(_ handle: FileHandle) {
        var buffer = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            #if os(Windows)
            let data = handle.availableData
            if data.isEmpty { break }
            buffer.append(contentsOf: data)
            #else
            let count = read(handle.fileDescriptor, &chunk, chunk.count)
            if count <= 0 {
                if count < 0 && errno == EINTR { continue }
                break
            }
            buffer.append(contentsOf: chunk[0..<count])
            #endif
            while let index = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[0..<index])
                buffer.removeFirst(index + 1)
                guard let text = String(data: line, encoding: .utf8), let json = benchParse(text),
                      let identifier = (json["id"] as? NSNumber)?.intValue else { continue }
                condition.lock()
                replies[identifier] = json
                condition.broadcast()
                condition.unlock()
            }
        }
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()
    }

    /// 发一条命令并等它的回复。同一条实例上的命令串行；超时或实例已关闭返回 nil。
    func call(_ command: [String: Any], timeout: TimeInterval = 10) -> [String: Any]? {
        callLock.lock(); defer { callLock.unlock() }
        condition.lock()
        nextID += 1
        let identifier = nextID
        condition.unlock()
        var request = command
        request["id"] = identifier
        guard let stdin, isRunning else { return nil }
        let issued = benchNowNS()
        // 直接写描述符：实例被 kill -9 之后管道没人读，FileHandle.write 会抛 NSFileHandleOperationException
        // 把编排器带走；write(2) 只回 -1 / EPIPE，命令通道那头读到 EOF，按「实例已关闭」处理。
        let bytes = Array((benchJSON(request) + "\n").utf8)
        #if os(Windows)
        stdin.write(Data(bytes))
        #else
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { buffer in
                Darwin.write(stdin.fileDescriptor, buffer.baseAddress!.advanced(by: offset), bytes.count - offset)
            }
            if written <= 0 {
                if written < 0 && errno == EINTR { continue }
                break
            }
            offset += written
        }
        #endif
        condition.lock()
        let deadline = benchNowNS() &+ UInt64(timeout * 1_000_000_000)
        while replies[identifier] == nil, !closed, benchNowNS() < deadline {
            condition.wait(until: Date(timeIntervalSinceNow: 0.02))
        }
        var reply = replies.removeValue(forKey: identifier)
        let gone = closed
        condition.unlock()
        reply?["tIssued"] = NSNumber(value: issued)
        if let reply, (command["cmd"] as? String) != "status", (command["cmd"] as? String) != "ping" { outLog?.write(reply) }
        if reply == nil, gone { FileHandle.standardError.write(Data("实例 \(self.identifier) 的命令通道已关闭\n".utf8)) }
        return reply
    }

    /// 房间命令，连同实例处理完的时刻一起返回（noteLatency 要用）：外层回复带 tIssued / tDone，内层 result 是桥接层的回复。
    func roomWithTiming(_ operation: String, _ arguments: [String: Any] = [:]) -> (reply: [String: Any]?, result: [String: Any]) {
        var command: [String: Any] = ["cmd": "room", "op": operation]
        if !arguments.isEmpty { command["args"] = arguments }
        let reply = call(command)
        let result = (reply?["result"] as? [String: Any]) ?? ["ok": false, "code": "noReply", "detail": "实例没有回答 \(operation)"]
        return (reply, result)
    }

    /// 房间命令：返回桥接层的回复 JSON（ok、code、room、roomCode、roomPort…）。
    func room(_ operation: String, _ arguments: [String: Any] = [:]) -> [String: Any] {
        var command: [String: Any] = ["cmd": "room", "op": operation]
        if !arguments.isEmpty { command["args"] = arguments }
        guard let reply = call(command), let result = reply["result"] as? [String: Any] else {
            return ["ok": false, "code": "noReply", "detail": "实例没有回答 \(operation)"]
        }
        return result
    }

    /// 50 Hz 状态（与壳层 ds_core_poll_json 拿到的是同一份）。
    func status() -> [String: Any] {
        guard let reply = call(["cmd": "status"], timeout: 5), let result = reply["result"] as? [String: Any] else { return [:] }
        return result
    }

    /// 等状态满足条件。
    func wait(timeout: TimeInterval, _ condition: ([String: Any]) -> Bool) -> Bool {
        benchWait(timeout: timeout) { condition(self.status()) }
    }

    /// 往实例的证据里打一个带时间戳的标记。
    func mark(_ label: String) {
        _ = call(["cmd": "mark", "label": label])
    }
}

/// 一个模拟器进程（本实例专属，隔离端口）。
final class SimHandle: @unchecked Sendable {
    let identifier: String
    let directory: String
    let controlPort: UInt16
    let tcpPort: UInt16
    private(set) var process: Process?
    private(set) var launches = 0

    init(identifier: String, directory: String, controlPort: UInt16, tcpPort: UInt16) {
        self.identifier = identifier
        self.directory = directory
        self.controlPort = controlPort
        self.tcpPort = tcpPort
    }

    var pid: Int32 { process?.processIdentifier ?? 0 }
    var isRunning: Bool { process?.isRunning ?? false }

    /// 拉起模拟器：关掉摄像头与 Radio 通道（它们各自的固定端口不隔离），记录每秒收包数。
    func start(simPath: String) throws {
        let stats = directory + "/sim-" + String(launches + 1) + ".stats"
        let log = directory + "/sim-" + String(launches + 1) + ".log"
        let process = try benchSpawn(executable: simPath,
                                     arguments: ["--udp-port", String(controlPort), "--tcp-port", String(tcpPort),
                                                 "--camera-port", "0", "--radio-port", "0",
                                                 "--stdout-interval", "0", "--quiet", "--stats-file", stats],
                                     environment: [:], stdoutPath: log, stderrPath: log)
        launches += 1
        self.process = process
        // 模拟器起来就绑端口，绑不上它自己 exit(1)。等到 TCP 端口能连上才算就绪。
        var connected = false
        _ = benchWait(timeout: 10) {
            connected = SimHandle.canConnect(port: self.tcpPort)
            return connected || !process.isRunning
        }
        guard connected, process.isRunning else {
            let tail = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
            benchTerminate(process)
            throw BenchProcessError.failed("模拟器 \(identifier) 没有在 UDP \(controlPort) / TCP \(tcpPort) 上就绪：\(tail.suffix(300))")
        }
    }

    func stop() {
        benchTerminate(process)
    }

    private static func canConnect(port: UInt16) -> Bool {
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else { return false }
        var address = SocketCompat.loopbackAddress(port: port)
        let connected = SocketCompat.connectSocket(fd, &address) == 0
        SocketCompat.closeSocket(fd)
        return connected
    }
}

final class BenchRun: @unchecked Sendable {
    struct Options {
        var out = ""
        var sim = ""
        var sha = ""
        var selfPath = ""
        var portBase: UInt16 = 21_400
        var cleanRounds = 3
        /// reanalyze：被重算的证据目录。正常联测是空的。
        var reanalysisOf = ""
        /// 负对照：往指定实例的证据记录里做手脚的故障名（见 BenchRun.negativeControls）。正常联测是空的。
        var negativeControl = ""
    }

    /// 一局的记录：谁参赛、什么时候开的赛、时间表、预期怎么收场。
    struct Round {
        var label: String
        var item: String
        var participants: [String]
        var schedule: (auto: Int, transition: Int, teleop: Int)?
        var startedAt: UInt64
        /// 统一开赛时刻（房主权威时间线，同一个单调钟的读数）。
        var startAt: UInt64 = 0
        /// 编排器观察到各个参赛实例已武装的时刻（实例名 → 状态回复里的 tDone）。不早于它真正被武装的那一刻；
        /// 「之后到下一次武装之前不该有使能包」的窗口以它为终点（#373）。没观察到的实例没有这一项。
        var armedAt: [String: UInt64] = [:]
        var endedAt: UInt64 = 0
        /// 全员按时间表跑完、权威结束原因是 completed 的局；同步偏差只统计这些局。
        var completesNaturally = false
        /// 结束时刻读不读得出来。联测时恒为 true；离线重算时这一局在 sync-deviation.json 里没有结束记录（或那个文件读不出来）就是 false，
        /// 以「这一局结束之后」为终点的窗口随之定不下来。
        var endingKnown = true
    }

    struct Tally {
        var passed = 0
        var failed = 0
        var unverified = 0
        var failedNames: [String] = []
    }

    let options: Options
    let startedAt = benchNowNS()
    var tallies: [String: Tally] = [:]
    var failures = 0
    var checkCount = 0
    var unverifiedCount = 0
    var instances: [String: InstanceHandle] = [:]
    var launches: [String: Int] = [:]
    /// 每个实例历次进程的证据目录，按先后。读证据时全部按时间窗口过滤着读。
    var launchDirectories: [String: [String]] = [:]
    /// 每个实例历次进程的结束时刻，与 launchDirectories 一一对应：编排器发出退出命令或 kill 的那一刻，之后那个进程不再发包。
    /// 还没结束（或旧证据里没记）的为 nil。证据窗口的终点不能越过它，否则一段已经没人写的记录会被当成「记录断了」。
    var launchEnds: [String: [UInt64?]] = [:]
    /// 进程结束时刻记录不全的实例（离线重算时从 cleanup.json 里看出来，#374）。它们的窗口只有止于下一次武装的还判得了：
    /// 那种窗口的终点不看进程结束，而且比它短的窗口里使能包只会更少——长了的那段判通过，短的自然也通过。
    var unreliableLaunches: Set<String> = []
    /// 上面那些实例是哪里对不上，写进未验证的原因里。
    var launchNotes: [String] = []
    /// 各局的结束时刻与是否自然跑完读不读得出来（离线重算取自 sync-deviation.json）。读不出来时干净局的同步统计不判，记未验证。
    var endingsUsable = true
    var order: [String] = []
    var sims: [String: SimHandle] = [:]
    var relay: LinkRelay?
    var relayLog: JSONLWriter?
    var portPlan: [String: Any] = [:]
    var roomCode = ""
    var rounds: [Round] = []
    /// 要量「事件 → 首个失能控制包」的时刻：实例内处理完成的时刻、编排器发出命令的时刻，以及合格上限（nil = 只记录不判定）。
    struct LatencyMoment {
        var name: String
        var instance: String
        var at: UInt64
        /// 编排器发出命令的时刻。离线重算时更早的 latencies.json 没记，是 nil。
        var issued: UInt64?
        var limitMilliseconds: Double?
        /// 事件之后不该有的使能包从哪里数起（LatencyStart）。外部计时的事件默认从首个失能包数起；命令类的由登记处写明 .handled。
        /// 离线重算时口径定不下来的，是 nil。
        var after: LatencyStart.After?
        /// 离线重算时 latencies.json 记下的读数；联测时是空的。
        var claim = EvidenceFiles.LatencyClaim()

        init(name: String, instance: String, at: UInt64, issued: UInt64?, limitMilliseconds: Double?, after: LatencyStart.After? = .firstDisabled,
             claim: EvidenceFiles.LatencyClaim = EvidenceFiles.LatencyClaim()) {
            self.name = name
            self.instance = instance
            self.at = at
            self.issued = issued
            self.limitMilliseconds = limitMilliseconds
            self.after = after
            self.claim = claim
        }
    }

    var latencyMoments: [LatencyMoment] = []
    /// 场景里登记的「这段时间里不该有使能包」断言（expectNeverEnabled）。收尾之后在 analyze() 里逐条判，那时记录不再变动。
    struct ZeroEnableWindow {
        var label: String
        var item: String
        var what: String
        var instance: String
        var after: After
    }

    var zeroEnableWindows: [ZeroEnableWindow] = []
    /// 读过的整份控制包记录，按实例记着；文件大小没变就不重读。
    var recordCache: [String: (sizes: [Int64], read: ControlRecordRead)] = [:]
    /// 这一轮做过的负对照（故障名@局/实例）；正常联测是空的。
    var negativeControlsApplied: [String] = []
    var pings: [String: [[String: UInt64]]] = [:]
    var udpProbe: [(sent: UInt64, received: UInt64, echoed: UInt64)] = []
    var calibration: [String: Any] = [:]
    var deviations: [String: Any] = [:]
    var cleanup: [String: Any] = [:]
    var latencies: [String: Any] = [:]
    let checks: JSONLWriter?
    let scenario: JSONLWriter?
    let roundLog: JSONLWriter?
    private var productionSnapshot: [String: Double] = [:]

    init(options: Options) {
        self.options = options
        checks = JSONLWriter(path: options.out + "/checks.jsonl")
        scenario = JSONLWriter(path: options.out + "/scenario.jsonl")
        roundLog = JSONLWriter(path: options.out + "/rounds.jsonl")
    }

    // MARK: 记录

    func check(_ item: String, _ name: String, _ condition: Bool, _ detail: @autoclosure () -> String) {
        checkCount += 1
        let failure = condition ? "" : detail()
        checks?.write(["t": NSNumber(value: benchNowNS()), "item": item, "name": name, "pass": condition, "detail": failure])
        let shown = failure.count > 900 ? String(failure.prefix(900)) + "…（完整明细见 checks.jsonl）" : failure
        print((condition ? "PASS " : "FAIL ") + "[\(item)] \(name)" + (condition ? "" : "  —— " + shown))
        fflush(stdout)
        var tally = tallies[item] ?? Tally()
        if condition { tally.passed += 1 } else {
            tally.failed += 1
            tally.failedNames.append(name)
            failures += 1
        }
        tallies[item] = tally
    }

    func unverified(_ item: String, _ name: String, _ reason: String) {
        unverifiedCount += 1
        checks?.write(["t": NSNumber(value: benchNowNS()), "item": item, "name": name, "pass": NSNull(), "detail": reason])
        print("UNVERIFIED [\(item)] \(name)  —— \(reason)")
        fflush(stdout)
        var tally = tallies[item] ?? Tally()
        tally.unverified += 1
        tallies[item] = tally
    }

    func note(_ text: String) {
        scenario?.write(["t": NSNumber(value: benchNowNS()), "note": text])
        print("-- " + text)
        fflush(stdout)
    }

    func begin(_ item: String, _ name: String) {
        scenario?.write(["t": NSNumber(value: benchNowNS()), "item": item, "begin": name])
        print("\n== [\(item)] \(name)")
        fflush(stdout)
    }

    // MARK: 流程

    func run() -> Never {
        do {
            try FileManager.default.createDirectory(atPath: options.out, withIntermediateDirectories: true)
            try planPorts()
            productionSnapshot = BenchRun.snapshotProductionDirectory()
            try startSimulators()
            try startInstances()
            try verifyIsolation()
            try calibrateClock()
            try scenarios()
        } catch {
            check("运行", "联测中途失败", false, "\(error)")
        }
        teardown()
        analyze()
        writeSummary()
        exit(failures == 0 ? 0 : 1)
    }

    func writeJSON(_ object: [String: Any], to path: String) {
        FileManager.default.createFile(atPath: path, contents: Data((benchJSON(object) + "\n").utf8))
    }

    /// 端口表：房主一个房间端口（TCP 与 UDP 同号），每个实例三个机器人链路端口，中继一个。全部取自一段专用范围，
    /// 避开系统的临时端口段（macOS 49152 起）与其他用例的固定端口。任何一个不空闲就停，不换着试。
    private func planPorts() throws {
        var next = options.portBase
        func take() throws -> UInt16 {
            guard let port = benchPickPort(first: next) else { throw BenchProcessError.failed("端口段 \(next)… 里找不到空闲端口") }
            next = port == UInt16.max ? UInt16.max : port + 1
            return port
        }
        let room = try take()
        let relayPort = try take()
        var perInstance: [String: [String: UInt16]] = [:]
        for identifier in ["H", "A", "B", "C"] {
            perInstance[identifier] = ["control": try take(), "response": try take(), "tcp": try take()]
        }
        var all: [UInt16] = [room, relayPort]
        for (_, ports) in perInstance { all += [ports["control"]!, ports["response"]!, ports["tcp"]!] }
        portPlan = ["room": NSNumber(value: room), "relay": NSNumber(value: relayPort),
                    "instances": perInstance.mapValues { value in value.mapValues { NSNumber(value: $0) } },
                    "note": "房间端口 TCP 与 UDP 同号；机器人控制口 = 模拟器监听、应答口 = 本实例 DSClient 监听、TCP = 模拟器慢速通道；DS 只往 127.0.0.1 发"]
        let unique = Set(all)
        let free = all.allSatisfy { benchPortIsFree($0) && benchPortIsFree($0) }
        check("2P-1.1", "端口表：\(all.count) 个端口互不重复且启动前全部空闲", unique.count == all.count && free, "重复或被占用：\(all.sorted())")
        writeJSON(portPlan, to: options.out + "/ports.json")
        note("端口表：房间 \(room)，中继 \(relayPort)；" + orderDescription(perInstance))
    }

    private func orderDescription(_ perInstance: [String: [String: UInt16]]) -> String {
        perInstance.keys.sorted().map { identifier in
            let ports = perInstance[identifier]!
            return "\(identifier)=控制 \(ports["control"]!)/应答 \(ports["response"]!)/TCP \(ports["tcp"]!)"
        }.joined(separator: "；")
    }

    var roomPort: UInt16 { UInt16((portPlan["room"] as? NSNumber)?.uintValue ?? 0) }
    var relayPort: UInt16 { UInt16((portPlan["relay"] as? NSNumber)?.uintValue ?? 0) }

    func ports(for identifier: String) -> (control: UInt16, response: UInt16, tcp: UInt16) {
        let entry = ((portPlan["instances"] as? [String: Any])?[identifier] as? [String: Any]) ?? [:]
        return (UInt16((entry["control"] as? NSNumber)?.uintValue ?? 0), UInt16((entry["response"] as? NSNumber)?.uintValue ?? 0),
                UInt16((entry["tcp"] as? NSNumber)?.uintValue ?? 0))
    }

    /// 某个实例历次进程的证据目录（按启动先后）。
    func evidenceDirectories(for identifier: String) -> [String] {
        launchDirectories[identifier] ?? (instances[identifier].map { [$0.directory] } ?? [])
    }

    func instance(_ identifier: String) -> InstanceHandle {
        guard let handle = instances[identifier] else { fatalError("没有实例 \(identifier)") }
        return handle
    }

    // MARK: 负对照

    /// 负对照在目标局的哪个时刻下手。同一种「停录」做在不同时刻，弄坏的东西不一样：Teleop 再使能之前停，
    /// Teleop 使能与结束失能两个切点都找不到（#326）；再使能之后停，四个切点都在、结束失能被挪到下一局开局之后（#354）。
    enum Moment: String {
        /// Teleop 边界前约 1 秒（过渡段里）
        case beforeTeleop
        /// Teleop 边界后约 0.7 秒
        case duringTeleop
        /// 房主处理完中止本局之后
        case abort
        /// 房主处理完移出成员、被移出的实例确实失能之后
        case kick
        /// 被回车停下的实例失能之后
        case localStop
        /// 下一局的开赛命令发出之前（上一段零使能窗口的终点附近）
        case beforeStartCommand
        /// 编排器刚观察到这个实例已武装（紧挨着武装之后，在倒数段里）
        case justArmed
        /// 倒数正中：观察到武装的时刻与统一开赛时刻的中点
        case midCountdown
    }

    /// 负对照能往证据记录里做手脚的几种故障，以及各在哪一局、哪个实例、哪个时刻做。只在 run 带 --negative-control 时生效。
    /// 它证明的是断言本身：读的确实是这份记录，而且能被弄失败。一轮只做一种，做过的记进汇总。
    /// 零使能断言的三条路径各有「加料」（追加一个使能包）与「抽走证据」（坏行、缺时间戳、判读不了、记录中断）两类手脚；
    /// 另外四种针对同步统计（干净局缺切点、干净局的记录中途断开）与停机时延（中止、移出之后的窗口），
    /// 再有三种把使能包塞在上一段窗口的终点上（原先提前 50 ms 收尾、查不到的那一段， #373；以及 30 秒兜底到下一次武装之间）。
    /// 最后两种把使能包塞在倒数段里（#394）：刚观察到武装之后，和倒数正中。
    static let negativeControls: [String: (label: String, instance: String, moment: Moment, what: String)] = [
        "forged-enable": (label: "race-teleop", instance: "A", moment: .beforeTeleop, what: "追加一个带使能位的控制包记录"),
        "corrupt-line": (label: "race-teleop", instance: "A", moment: .beforeTeleop, what: "追加一行被截断的记录"),
        "missing-timestamp": (label: "race-teleop", instance: "A", moment: .beforeTeleop, what: "之后的控制包记录不写时间戳"),
        "undecodable": (label: "race-teleop", instance: "A", moment: .beforeTeleop, what: "之后的控制包记录不带使能位与模式"),
        "stop-recording": (label: "race-teleop", instance: "A", moment: .beforeTeleop, what: "之后不再写控制包记录"),
        "forged-enable-spectator": (label: "clean-1", instance: "C", moment: .duringTeleop, what: "给没参赛的实例追加一个带使能位的控制包记录"),
        "undecodable-spectator": (label: "clean-1", instance: "C", moment: .duringTeleop, what: "没参赛的实例之后的控制包记录不带使能位与模式"),
        "stop-recording-after-stop": (label: "local-stop", instance: "A", moment: .localStop, what: "被回车停下的实例之后不再写控制包记录"),
        "stop-recording-before-teleop": (label: "clean-1", instance: "B", moment: .beforeTeleop,
                                         what: "干净局里参赛的 B 从 Teleop 再使能之前起不再写控制包记录（Teleop 使能与结束失能两个切点就找不到了）"),
        "stop-recording-clean-round": (label: "clean-1", instance: "B", moment: .duringTeleop,
                                       what: "干净局里参赛的 B 从 Teleop 再使能之后起不再写控制包记录，到下一局开局才恢复（整局的记录中途断开）"),
        "forged-enable-after-abort": (label: "abort", instance: "H", moment: .abort, what: "给房主的记录追加一个带使能位的控制包（中止本局之后）"),
        "forged-enable-after-kick": (label: "kick", instance: "B", moment: .kick, what: "给被移出的 B 的记录追加一个带使能位的控制包"),
        "forged-enable-before-arming": (label: "gate-loss-auto", instance: "A", moment: .beforeStartCommand,
                                        what: "紧挨着下一局开赛命令之前给 A 的记录追加一个带使能位的控制包（落在 race-teleop 那段窗口原先漏检的终点上）"),
        "forged-enable-before-arming-after-abort": (label: "local-stop", instance: "H", moment: .beforeStartCommand,
                                                    what: "房主中止本局之后、紧挨着下一局开赛命令之前给房主的记录追加一个带使能位的控制包"),
        "forged-enable-after-fallback": (label: "host-quit", instance: "B", moment: .beforeStartCommand,
                                         what: "房主异常退出 30 秒之后、紧挨着下一局开赛命令之前给 B 的记录追加一个带使能位的控制包（落在 30 秒兜底到它下一次武装之间原先漏检的那一段上）"),
        "forged-enable-right-after-arming": (label: "local-stop", instance: "H", moment: .justArmed,
                                             what: "刚观察到房主已武装，就给它的记录追加一个带使能位的控制包（武装之后一两毫秒，落在倒数段里）"),
        "forged-enable-mid-countdown": (label: "clean-2", instance: "B", moment: .midCountdown,
                                        what: "倒数正中给 B 的记录追加一个带使能位的控制包（干净局里 B 没有别的窗口盖着这一段）"),
    ]

    /// 是不是持续型的故障（之后每个控制包记录都受影响，要到下一局开局才撤）。
    static func negativeControlPersists(_ fault: String) -> Bool {
        ["missing-timestamp", "undecodable", "stop-recording"].contains { fault.hasPrefix($0) }
    }

    /// 到了目标局的目标实例、指定的时刻，就往它的证据记录里做手脚。别的局、别的实例、别的时刻上一声不响地什么也不做。
    /// `waitUntil`：落点要等到的时刻（倒数正中）——到了再下手，追加的包上的时刻就是实例写进记录那一刻。
    func negativeControl(_ label: String, _ identifier: String, at moment: Moment, waitUntil: UInt64? = nil) {
        let fault = options.negativeControl
        guard !fault.isEmpty, let target = BenchRun.negativeControls[fault], target.label == label, target.instance == identifier,
              target.moment == moment else { return }
        if let waitUntil {
            while Int64(waitUntil) - Int64(benchNowNS()) > 0 { Thread.sleep(forTimeInterval: 0.002) }
        }
        let reply = instance(identifier).call(["cmd": "evidenceFault", "fault": fault])
        negativeControlsApplied.append("\(fault)@\(label)/\(identifier)/\(moment.rawValue)")
        note("负对照：往 \(identifier) 的控制包记录里做了手脚（\(fault)：\(target.what)）。预期针对它的断言失败；"
             + "这一轮的结论不能当联测结果用")
        check("负对照", "实例 \(identifier) 接受了证据故障注入命令", (reply?["ok"] as? Bool) == true, "\(reply?["result"] ?? "没有回复")")
    }

    /// 撤掉持续型的负对照故障。每局开局前调一次：故障只作用在目标局里，后面的局照常。
    func clearNegativeControls() {
        guard !options.negativeControl.isEmpty, BenchRun.negativeControlPersists(options.negativeControl) else { return }
        for identifier in order { _ = instance(identifier).call(["cmd": "evidenceFault", "fault": "clear"]) }
    }

    /// 读一份 run 留下的证据目录，把事后分析要用的现场还原出来：局次清单、各实例历次进程的证据目录与结束时刻、
    /// 登记过的零使能断言、关键时刻。不启动任何进程（实例句柄都没有进程，读数里它们一律算已退出）。
    ///
    /// 证据文件是外部输入：缺字段、类型不对、彼此对不上，都记成「证据完整性」的检查——缺损的明确判失败，定不下来的记未验证；
    /// 读不出来的那一条断言不会悄悄跳过，任何情况都不越界、不强解包（#374）。
    /// 返回 false 表示局次清单本身不可靠（rounds.jsonl 有读不出来的行）：每一段窗口的起止都从它来，不做后续分析。
    func loadEvidence(from evidence: String) -> Bool {
        // 文件在却读不出来（不是 UTF-8 文本、没有权限）也是缺损，与「不在」分开记
        var damaged: [EvidenceProblem] = []
        var unknown: [EvidenceProblem] = []
        func file(_ name: String) -> (present: Bool, text: String?) {
            let path = evidence + "/" + name
            guard FileManager.default.fileExists(atPath: path) else { return (false, nil) }
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
                damaged.append(.damaged(name, "读得出来", "文件在，但读不出来（不是 UTF-8 文本或没有读取权限）"))
                return (true, nil)
            }
            return (true, text)
        }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

        // 局次清单：必需字段读不出来的行不产出局次；只要有一行读不出来，后面的分析就不做
        let roundsFile = file("rounds.jsonl")
        let roundLines = EvidenceFiles.rounds(lines: (roundsFile.text ?? "").split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
        damaged += roundLines.problems
        rounds = roundLines.rounds.map {
            Round(label: $0.label, item: $0.item, participants: $0.participants, schedule: ($0.auto, $0.transition, $0.teleop),
                  startedAt: $0.startCommand, startAt: $0.startAt ?? 0, armedAt: $0.armed)
        }
        if roundLines.rounds.isEmpty {
            damaged.append(.damaged("rounds.jsonl", "至少有一局", roundsFile.present ? "文件里没有可用的局次记录" : "证据目录里没有这个文件"))
        }
        let usable = !rounds.isEmpty && roundLines.rejectedLines == 0

        // 待验提交号：每次联测收尾都会写 summary.json，离线重算的汇总要靠它写明验的是哪个提交
        let summary = file("summary.json")
        if EvidenceFiles.baselineSHA(text: summary.text) == nil {
            damaged.append(.damaged("summary.json", "是带待验提交号（字符串 baselineSHA）的 JSON 对象",
                                    summary.present ? "读不出待验提交号" : "证据目录里没有这个文件"))
        }

        // 各局的结束时刻与是否自然跑完
        let endings = EvidenceFiles.endings(text: file("sync-deviation.json").text)
        endingsUsable = endings.usable
        damaged += endings.problems
        for index in rounds.indices {
            guard let ending = endings.endings[rounds[index].label] else {
                rounds[index].endingKnown = false
                continue
            }
            rounds[index].endedAt = ending.endedAt
            rounds[index].completesNaturally = ending.completesNaturally
            if ending.endedAt < rounds[index].startedAt {
                damaged.append(.damaged("sync-deviation.json", "结束时刻不早于这一局的开赛命令",
                                        "\(rounds[index].label)：tEnd \(ending.endedAt) 早于 tStartCommand \(rounds[index].startedAt)"))
            }
        }
        if endings.usable, usable {
            let absent = rounds.map(\.label).filter { endings.endings[$0] == nil }
            if !absent.isEmpty { damaged.append(.damaged("sync-deviation.json", "里有每一局的结束记录", "缺：\(absent.joined(separator: "、"))")) }
            let extra = endings.endings.keys.filter { label in !rounds.contains { $0.label == label } }.sorted()
            if !extra.isEmpty { damaged.append(.damaged("sync-deviation.json", "里的标签都对得上一局", "多出：\(extra.joined(separator: "、"))")) }
        }

        // 各实例历次进程的证据目录与结束时刻。目录只取 cleanup.json 里记的名字、相对这份证据的根来找（那是当时的绝对路径，
        // 证据目录会被搬走）；更早的证据没有这一项时按命名规则（A、A-2、A-3…）找。结束时刻：有 launchEnds 就照读，
        // 更早的证据里收尾时还活着的进程以收尾开始那一刻为界，场景里就退出的当时没记下时刻、留空。
        let cleanupFile = file("cleanup.json")
        let (read, launchProblems) = EvidenceFiles.launches(cleanupText: cleanupFile.text)
        var launches = read
        damaged += launchProblems.filter { $0.severity == .damaged }
        unknown += launchProblems.filter { $0.severity == .unknown }
        if !cleanupFile.present {
            unknown.append(.unknown("cleanup.json", "各实例历次进程的结束时刻", "证据里没有 cleanup.json（更早的驱动不写这个文件）"))
        }
        var directories: [String: [String]] = [:]
        for identifier in EvidenceFiles.instances {
            var names = launches.directories[identifier] ?? []
            if names.isEmpty {
                for launch in 1...99 {
                    let name = identifier + (launch == 1 ? "" : "-" + String(launch))
                    guard exists(evidence + "/" + name + "/control.jsonl") else { break }
                    names.append(name)
                }
            }
            if !names.isEmpty { directories[identifier] = names }
        }
        let missingRecords = launches.directories.flatMap { identifier, names in names.map { (identifier, $0) } }
            .filter { !exists(evidence + "/" + $0.1 + "/control.jsonl") }
            .map { "\($0.1)/control.jsonl（\($0.0) 的）" }
        if !missingRecords.isEmpty {
            damaged.append(.damaged("cleanup.json", "launchDirectories 记下的每个证据目录里都有 control.jsonl", "缺：\(missingRecords.joined(separator: "、"))"))
        }
        unknown += EvidenceFiles.reconcileLaunches(&launches, directories: directories)
        for identifier in EvidenceFiles.instances {
            launchDirectories[identifier] = directories[identifier]?.map { evidence + "/" + $0 }
            instances[identifier] = InstanceHandle(identifier: identifier, name: identifier, directory: launchDirectories[identifier]?.first ?? evidence + "/" + identifier,
                                                   ports: (0, 0, 0), gate: "", roomSeed: nil)
            order.append(identifier)
            guard let count = directories[identifier]?.count, count > 0 else { continue }
            if launches.recordsEnds {
                // 长度对不上时缺的几项按「没记下」处理，并已经记了未验证；这里不再按下标硬取
                let recorded = launches.ends[identifier] ?? []
                launchEnds[identifier] = (0..<count).map { $0 < recorded.count ? recorded[$0] : nil }
            } else {
                launchEnds[identifier] = (0..<count).map { index in launches.exitedInScenario.contains("\(identifier)#\(index + 1)") ? nil : launches.beganAt }
            }
        }
        unreliableLaunches = launches.unreadableEnds
        if launches.unreadable || !cleanupFile.present || (!launches.recordsEnds && launches.beganAt == nil) {
            unreliableLaunches.formUnion(directories.keys)
        }
        if launches.recordsEnds {
            // launchEnds 与 launchDirectories 是同一次改动写进来的，不会只有一个；目录靠命名规则找回来了也要点名
            if launches.directories.isEmpty {
                damaged.append(.damaged("cleanup.json", "有 launchEnds 就有 launchDirectories", "launchEnds 在，launchDirectories 不在"))
            } else {
                let absent = directories.keys.filter { launches.directories[$0] == nil }.sorted()
                if !absent.isEmpty { damaged.append(.damaged("cleanup.json", "launchDirectories 里有每个有记录的实例", "缺：\(absent.joined(separator: "、"))")) }
            }
            // 进程结束了就不可能再参赛：最后一个结束时刻不能早于它参加的最后一局的开赛命令
            // 结束时刻本来就对不上的实例跳过：缺的那一项正是后来那次进程的，剩下的那项早于后面的局不算矛盾（已经记了未验证）
            for identifier in EvidenceFiles.instances where !unreliableLaunches.contains(identifier) {
                guard let last = launchEnds[identifier]?.compactMap({ $0 }).max(),
                      let round = rounds.last(where: { $0.participants.contains(identifier) }), round.startedAt > last else { continue }
                damaged.append(.damaged("cleanup.json", "结束时刻不早于这个实例参加的最后一局",
                                        "\(identifier) 的最后一个结束时刻 \(last) 早于 \(round.label) 的开赛命令 \(round.startedAt)"))
                unreliableLaunches.insert(identifier)
            }
        }
        launchNotes = unknown.filter { $0.file == "cleanup.json" }.map(\.detail)
        // 到收尾结束所有进程都已退出，之后不可能再有控制包。整份记录的最后一个控制包晚于收尾结束时刻，只可能是时刻写坏了或被改过
        // （比如把一个使能包的时刻挪到遥远的将来，好让它落在所有窗口之外）。没有记收尾结束时刻的更早证据不查
        if let ended = launches.endedAt {
            for identifier in EvidenceFiles.instances {
                guard let last = ControlRecord.lastPacket(at: controlRecordFiles(identifier)), last > ended else { continue }
                damaged.append(.damaged("\(identifier)/control.jsonl", "控制包时刻不晚于收尾结束时刻",
                                        "\(identifier) 的最后一个控制包在 \(last)，晚于 cleanup.json 的 endedAt \(ended)"))
            }
        }

        // 登记过的零使能断言（有 zero-enable-windows.json 的证据才有）。文件不在、或者一条都没有：这些断言在这里没法重判，记未验证
        let registry = file("zero-enable-windows.json")
        let (windows, entries, windowProblems) = EvidenceFiles.zeroEnableWindows(text: registry.text)
        damaged += windowProblems
        zeroEnableWindows = windows.map { ZeroEnableWindow(label: $0.label, item: $0.item, what: $0.what, instance: $0.instance, after: After(rawValue: $0.after) ?? .start) }
        // 登记清单是一份清单：整条删掉的断言，剩下的逐条判都会通过。所以先拿它对照摘要记的登记数、按局次记录该有的倒数段、联测计划（#407）。
        // 有哪一样对不上就是清单不全，记失败；这时不再把「一条都没有」记成未验证
        var registryDamaged = !windowProblems.isEmpty
        if registry.present {
            let recorded = EvidenceFiles.summaryRegistry(text: summary.text)
            if let problem = recorded.problem {
                damaged.append(problem)
                registryDamaged = true
            } else if !recorded.countPresent {
                damaged.append(.damaged("summary.json", "有 zeroEnableWindows（登记过的零使能断言数）", "zero-enable-windows.json 在，summary.json 里没有这一项"))
                registryDamaged = true
            }
            let audit = EvidenceFiles.auditZeroEnableRegistry(windows, entries: entries, expectations: registryExpectations(summaryCount: recorded.count, summaryKinds: recorded.kinds))
            registryDamaged = registryDamaged || !audit.isEmpty
            damaged += audit
        }
        // 关键时刻（有 latencies.json 的证据才有）
        let momentsFile = file("latencies.json")
        let (moments, momentProblems) = EvidenceFiles.latencies(text: momentsFile.text)
        damaged += momentProblems
        latencyMoments = moments.map {
            LatencyMoment(name: $0.name, instance: $0.instance, at: $0.at, issued: $0.issued, limitMilliseconds: $0.limitMilliseconds,
                          after: $0.after, claim: $0.claim)
        }

        if registry.present, cleanupFile.present, !launches.recordsEnds {
            damaged.append(.damaged("cleanup.json", "有 zero-enable-windows.json 的证据就记了 launchEnds", "zero-enable-windows.json 在，cleanup.json 里没有 launchEnds"))
        }
        // 报出来：缺损的明确判失败，定不下来的记未验证。同一份文件同一条要求的几处并成一条
        for (isDamaged, problems) in [(true, damaged), (false, unknown)] {
            var groups: [(file: String, rule: String, details: [String])] = []
            for problem in problems {
                if let index = groups.firstIndex(where: { $0.file == problem.file && $0.rule == problem.rule }) {
                    groups[index].details.append(problem.detail)
                } else {
                    groups.append((problem.file, problem.rule, [problem.detail]))
                }
            }
            for group in groups {
                let detail = group.details.joined(separator: "；")
                if isDamaged { check("证据完整性", "\(group.file)：\(group.rule)", false, detail) }
                else { unverified("证据完整性", "\(group.file)：\(group.rule)", detail) }
            }
        }
        // 文件在却读不出来 / 空的两种原因分开写。清单对不上摘要、局次记录或联测计划的，上面已经判了失败，这里不再记未验证
        if registry.present, windows.isEmpty, !registryDamaged {
            let read = registry.text != nil && windowProblems.isEmpty
            unverified("证据完整性", "登记过的零使能断言逐条重判",
                       read ? "zero-enable-windows.json 里一条断言都没有" : "zero-enable-windows.json 读不出来（见上），登记过的断言有多少条都不知道")
        } else if !registry.present {
            unverified("证据完整性", "登记过的零使能断言逐条重判", "证据里没有 zero-enable-windows.json（更早的驱动把这些断言写在场景里当场判，这里不重算）")
        }
        if momentsFile.present, moments.isEmpty {
            let read = momentsFile.text != nil && momentProblems.isEmpty
            unverified("证据完整性", "停机时延逐段重判", read ? "latencies.json 里一个关键时刻都没有" : "latencies.json 读不出来（见上），有几段时延都不知道")
        } else if !momentsFile.present {
            unverified("证据完整性", "停机时延逐段重判", "证据里没有 latencies.json")
        }
        return usable
    }

    /// 取一个让房间码带前导零的种子：照桥接层建房的抽取顺序预览（先房间标识，再房间码）。
    static func leadingZeroSeed(startingFrom first: UInt64 = 1) -> (seed: UInt64, code: String)? {
        var seed = first
        while seed < first + 200_000 {
            let source = MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: seed))
            _ = source.roomID()
            let code = source.roomCode().rawValue
            if code.hasPrefix("0") { return (seed, code) }
            seed += 1
        }
        return nil
    }

    private func startSimulators() throws {
        begin("2P-1.1", "拉起模拟器")
        for identifier in ["H", "A", "B", "C"] {
            let ports = ports(for: identifier)
            let directory = options.out + "/" + identifier
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let sim = SimHandle(identifier: identifier, directory: directory, controlPort: ports.control, tcpPort: ports.tcp)
            sims[identifier] = sim
            try sim.start(simPath: options.sim)
            note("模拟器 \(identifier)：pid \(sim.pid)，UDP \(ports.control) / TCP \(ports.tcp)")
        }
        recordPIDs()
    }

    func startSimulator(_ identifier: String) throws {
        guard let sim = sims[identifier] else { throw BenchProcessError.failed("没有模拟器 \(identifier)") }
        try sim.start(simPath: options.sim)
        recordPIDs()
    }

    func stopSimulator(_ identifier: String) {
        sims[identifier]?.stop()
    }

    private func startInstances() throws {
        begin("2P-1.1", "拉起 DS 实例")
        guard let picked = BenchRun.leadingZeroSeed() else { throw BenchProcessError.failed("找不到带前导零房间码的种子") }
        try startInstance("H", name: "Red 1", gate: "listener", seed: picked.seed)
        try startInstance("A", name: "Blue 1", gate: "listener")
        try startInstance("B", name: "Blue 2", gate: "listener")
        try startInstance("C", name: "Blue 3", gate: "probe")
        let connected = benchWait(timeout: 15) {
            self.order.allSatisfy { benchText(self.instance($0).status(), "commState") == "connected" }
        }
        for identifier in order {
            let status = instance(identifier).status()
            check("2P-1.2", "\(identifier) 只连本机自己的模拟器：\(benchText(status, "commState") ?? "?") @ \(benchText(status, "host") ?? "?")",
                  connected && benchText(status, "commState") == "connected" && benchText(status, "host") == "127.0.0.1",
                  "commState=\(benchText(status, "commState") ?? "nil") host=\(benchText(status, "host") ?? "nil")")
        }
    }

    /// 启动或重启一个 DS 实例。设置域与数据目录各给一份互不相干的覆盖值，虽然桥接层这两样都不碰。
    /// 实例只经 Swift 模块的公开入口拿到隔离端口；之后的所有操作都走壳层同一个入口。
    func startInstance(_ identifier: String, name: String, gate: String, seed: UInt64? = nil) throws {
        let ports = ports(for: identifier)
        let launch = (launches[identifier] ?? 0) + 1
        launches[identifier] = launch
        // 重启的实例另起一个证据目录（H → H-2）：上一个进程的记录是证据，不能被新进程覆盖。
        let directory = options.out + "/" + identifier + (launch > 1 ? "-" + String(launch) : "")
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let handle = instances[identifier]
            ?? InstanceHandle(identifier: identifier, name: name, directory: directory, ports: ports, gate: gate, roomSeed: seed)
        if instances[identifier] == nil {
            instances[identifier] = handle
            if !order.contains(identifier) { order.append(identifier) }
        }
        handle.relocate(to: directory)
        launchDirectories[identifier, default: []].append(directory)
        launchEnds[identifier, default: []].append(nil)
        var config: [String: Any] = ["id": identifier, "name": name, "dir": directory, "gate": gate,
                                     "robot": ["control": NSNumber(value: ports.control), "response": NSNumber(value: ports.response),
                                               "tcp": NSNumber(value: ports.tcp)]]
        if let seed { config["roomSeed"] = NSNumber(value: seed) }
        let configPath = directory + "/instance-config-" + String(launch) + ".json"
        writeJSON(config, to: configPath)

        let input = Pipe()
        let output = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: options.selfPath)
        process.arguments = ["instance", "--config", configPath]
        var environment = ProcessInfo.processInfo.environment
        environment["MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE"] = "roombench.\(startedAt).\(identifier.lowercased())"
        environment["MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT"] = directory + "/app-support"
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        let errorPath = directory + "/stderr-" + String(launch) + ".txt"
        guard FileManager.default.createFile(atPath: errorPath, contents: nil),
              let errorHandle = FileHandle(forWritingAtPath: errorPath) else {
            throw BenchProcessError.failed("无法创建 \(errorPath)")
        }
        _ = try? errorHandle.seekToEnd()
        process.standardError = errorHandle
        try process.run()
        handle.attach(process: process, launch: launch, stdin: input.fileHandleForWriting, stdout: output.fileHandleForReading)
        recordPIDs()
        note("实例 \(identifier)（\(name)，\(gate == "probe" ? "显式回环探针会话" : "生产全局停机门禁")）：pid \(process.processIdentifier)")
    }

    private func recordPIDs() {
        var pids: [String: Any] = [:]
        for (identifier, handle) in instances { pids["instance-" + identifier] = NSNumber(value: handle.pid) }
        for (identifier, sim) in sims { pids["sim-" + identifier] = NSNumber(value: sim.pid) }
        pids["orchestrator"] = NSNumber(value: ProcessInfo.processInfo.processIdentifier)
        writeJSON(pids, to: options.out + "/pids.json")
    }

    /// 启动后的隔离核验：门禁模式如实上报、全部处于失能、各进程实际绑定的套接字、以及「停掉一台模拟器只有它对应的 DS 掉线」。
    func verifyIsolation() throws {
        begin("2P-1.2", "隔离核验")
        for identifier in order {
            let status = instance(identifier).status()
            let probe = instance(identifier).gate == "probe"
            check("2P-1.2", "\(identifier) 的门禁模式：\(probe ? "回环探针豁免生效中，全局停机监听未就绪" : "全局停机监听就绪、不走豁免")",
                  benchFlag(status, probe ? "stopGateExempt" : "globalStopReady") && benchFlag(status, "probeSession") == probe
                      && benchFlag(status, "canEnable") && benchText(status, "commState") == "connected",
                  "stopGateExempt=\(benchFlag(status, "stopGateExempt")) globalStopReady=\(benchFlag(status, "globalStopReady")) probeSession=\(benchFlag(status, "probeSession")) canEnable=\(benchFlag(status, "canEnable"))")
            check("2P-1.2", "\(identifier) 启动后处于失能", !benchFlag(status, "enabled") && !benchFlag(status, "estopLatched"), "")
        }
        verifyPlannedPortsBound(order.flatMap { identifier -> [UInt16] in
            let ports = ports(for: identifier)
            return [ports.control, ports.response, ports.tcp]
        }, what: "实例与模拟器的 12 个机器人链路端口", evidence: "sockets.txt", alsoCheckProductionPorts: true)
        // 反证：停住 A 的模拟器（SIGSTOP），只有 A 掉线，其余三台照常连着且还在收包。
        // 收包计数每秒才更新一次，采样窗口留到 2.2 秒以上，保证至少跨过两个统计周期。
        let sim = sims["A"]!
        kill(sim.pid, SIGSTOP)
        let before = order.filter { $0 != "A" }.map { ($0, benchNumber(instance($0).status(), "rxCount") ?? 0) }
        let dropped = instance("A").wait(timeout: 4) { benchText($0, "commState") != "connected" }
        Thread.sleep(forTimeInterval: 2.2)
        let others = order.filter { $0 != "A" }.map { identifier -> (String, Bool, Int) in
            let status = instance(identifier).status()
            let previous = before.first { $0.0 == identifier }?.1 ?? 0
            return (identifier, benchText(status, "commState") == "connected", (benchNumber(status, "rxCount") ?? 0) - previous)
        }
        kill(sim.pid, SIGCONT)
        let othersFine = others.allSatisfy { $0.1 && $0.2 > 20 }
        check("2P-1.1", "停住 A 的模拟器后只有 A 掉线，H / B / C 仍连着且继续收包（\(others.map { "\($0.0)：\($0.2) 包" }.joined(separator: "，"))）",
              dropped && othersFine, "A 掉线=\(dropped)；其余=\(others.map { "\($0.0) 连接=\($0.1) 收包=\($0.2)" })")
        let back = instance("A").wait(timeout: 6) { benchText($0, "commState") == "connected" }
        check("2P-1.1", "恢复 A 的模拟器后 A 重新连上自己的模拟器", back && benchText(instance("A").status(), "host") == "127.0.0.1", "")
    }

    /// 用 lsof 读回本驱动各进程此刻实际绑定的套接字，核对给定的一组规划端口：都已绑上，且每个只属于一个进程。
    /// `alsoCheckProductionPorts` 时顺带确认正式端口 1110 / 1150 / 1740 / 19795 一个都没被占。只读；没有 lsof 就记未验证。
    func verifyPlannedPortsBound(_ planned: [UInt16], what: String, evidence: String, alsoCheckProductionPorts: Bool = false) {
        var text = ""
        #if !os(Windows)
        let pids = order.flatMap { [String(instance($0).pid), String(sims[$0]?.pid ?? 0)] }.filter { $0 != "0" }
            // 链路中继跑在编排器进程里：编排器自己一并列入
            + [String(ProcessInfo.processInfo.processIdentifier)]
        if let output = BenchRun.capture(executable: "/usr/sbin/lsof", arguments: ["-nP", "-a", "-i", "-p", pids.joined(separator: ",")]) {
            text = output
        }
        #endif
        if text.isEmpty {
            unverified("2P-1.1", "用 lsof 读回各进程实际绑定的套接字（\(what)）", "本机没有 lsof 或它没有输出")
            return
        }
        FileManager.default.createFile(atPath: options.out + "/" + evidence, contents: Data(text.utf8))
        // 每个规划端口恰好出现在一个进程名下
        var owners: [UInt16: Set<String>] = [:]
        var sawProductionPort = false
        for line in text.split(separator: "\n") {
            let columns = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard columns.count >= 9, let local = columns[8].split(separator: "->").first, let portText = local.split(separator: ":").last,
                  let port = UInt16(portText) else { continue }
            if [UInt16(1110), 1150, 1740, 19795].contains(port) { sawProductionPort = true }
            owners[port, default: []].insert(columns[1])
        }
        let missing = planned.filter { owners[$0] == nil }
        let shared = planned.filter { (owners[$0]?.count ?? 0) > 1 }
        check("2P-1.1", "lsof：\(what)（共 \(planned.count) 个端口）都已绑上，且每个只属于一个进程", missing.isEmpty && shared.isEmpty,
              "没绑上：\(missing)；被多个进程绑定：\(shared.map { "\($0)×\(owners[$0]!.count)" })")
        if alsoCheckProductionPorts {
            check("2P-1.1", "lsof：没有进程占用正式端口 1110 / 1150 / 1740 / 19795", !sawProductionPort, "")
        }
    }

    func allPorts() -> [UInt16] {
        var all = [roomPort, relayPort]
        for identifier in order {
            let ports = ports(for: identifier)
            all += [ports.control, ports.response, ports.tcp]
        }
        return all
    }

    /// 跑一个只读命令并取它的标准输出；命令不存在返回 nil。
    static func capture(executable: String, arguments: [String]) -> String? {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }

    // MARK: 收尾

    /// 结束本驱动拉起的全部子进程并复核：实例走正常退出，模拟器 terminate；之后每个规划端口都必须能重新绑上。
    func teardown() {
        print("\n== 收尾")
        fflush(stdout)
        relay?.stop()
        let began = benchNowNS()
        var exits: [String: Any] = [:]
        // 成员先退、房主后退。
        for identifier in order.reversed() {
            // 场景里已经退出的（被 kill -9 的房主、正常退出的房主）同样记下退出状态
            for (index, process) in (instances[identifier]?.launched ?? []).enumerated() where !process.isRunning {
                exits[identifier + "#" + String(index + 1)] = ["pid": NSNumber(value: process.processIdentifier), "forcedKill": false,
                                                              "status": NSNumber(value: process.terminationStatus),
                                                              "reason": NSNumber(value: process.terminationReason.rawValue),
                                                              "exitedDuringScenario": true]
            }
            guard let process = instances[identifier]?.process, process.isRunning else { continue }
            let key = identifier + "#" + String(launches[identifier] ?? 1)
            noteLaunchEnd(identifier, at: benchNowNS())
            _ = instances[identifier]?.call(["cmd": "quit"], timeout: 5)
            let deadline = benchNowNS() &+ 5_000_000_000
            while process.isRunning, benchNowNS() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            let forced = process.isRunning
            benchTerminate(process)
            exits[key] = ["pid": NSNumber(value: process.processIdentifier), "forcedKill": forced,
                          "status": NSNumber(value: process.terminationStatus), "reason": NSNumber(value: process.terminationReason.rawValue)]
        }
        for (_, sim) in sims { sim.stop() }
        Thread.sleep(forTimeInterval: 0.3)
        // 端口复核两路证据：逐个重绑（TCP 一路容得下没有主的 TIME_WAIT 连接），以及 lsof 里没有任何带进程名的套接字。
        let all = allPorts()
        let busy = all.filter { !benchPortIsFree($0, tolerateTimeWait: true) }
        var held: [UInt16] = []
        var listingText = ""
        for port in all {
            // lsof 的表头以 COMMAND 开头、没有主的 TIME_WAIT 连接行首是空格：带进程名的行才算有人占着
            guard let listing = BenchRun.capture(executable: "/usr/sbin/lsof", arguments: ["-nP", "-iTCP:\(port)", "-iUDP:\(port)"]),
                  !listing.isEmpty else { continue }
            listingText += "--- 端口 \(port)\n" + listing + "\n"
            let owned = listing.split(separator: "\n").contains { line in
                let text = String(line)
                return !text.isEmpty && text.first != " " && !text.hasPrefix("COMMAND")
            }
            if owned { held.append(port) }
        }
        FileManager.default.createFile(atPath: options.out + "/cleanup-sockets.txt", contents: Data(listingText.utf8))
        check("收尾", "全部规划端口已释放（\(all.count) 个逐个重绑；lsof 里没有任何一个还带进程名）", busy.isEmpty && held.isEmpty,
              "重绑失败：\(busy)；lsof 仍列出进程：\(held)")
        let forced = exits.filter { (($0.value as? [String: Any])?["forcedKill"] as? Bool) == true }.keys.sorted()
        check("收尾", "全部实例经正常退出路径结束（没有被强杀的）", forced.isEmpty, "被强杀：\(forced)")
        var leftover: [String] = []
        for (identifier, handle) in instances where handle.isRunning { leftover.append("instance-\(identifier):\(handle.pid)") }
        for (identifier, sim) in sims where sim.isRunning { leftover.append("sim-\(identifier):\(sim.pid)") }
        check("收尾", "本驱动拉起的进程全部退出", leftover.isEmpty, "仍在运行：\(leftover)")
        var touched: [String] = []
        for identifier in order {
            for directory in evidenceDirectories(for: identifier) {
                let path = directory + "/app-support"
                if let names = try? FileManager.default.contentsOfDirectory(atPath: path), !names.isEmpty { touched.append(identifier) }
            }
        }
        check("2P-1.1", "数据目录隔离：没有实例往自己的数据目录覆盖值里写东西", touched.isEmpty, "写入了：\(touched)")
        let after = BenchRun.snapshotProductionDirectory()
        let changed = after.filter { productionSnapshot[$0.key] != $0.value }.keys.sorted()
        let removed = productionSnapshot.keys.filter { after[$0] == nil }.sorted()
        if productionSnapshot.isEmpty {
            unverified("2P-1.1", "正式数据目录在联测期间没有新增或改动的文件", "联测在取快照之前就失败了")
        } else {
            check("2P-1.1", "正式数据目录在联测期间没有新增或改动的文件（\(productionSnapshot.count) 项）", changed.isEmpty && removed.isEmpty,
                  "变化 \(changed.count) 项：\(changed.prefix(8))；消失 \(removed.count) 项：\(removed.prefix(8))")
        }
        var suites: [String] = []
        for identifier in order {
            let suite = "roombench.\(startedAt).\(identifier.lowercased())"
            if let domains = BenchRun.capture(executable: "/usr/bin/defaults", arguments: ["domains"]), domains.contains(suite) { suites.append(suite) }
        }
        if suites.isEmpty, !order.isEmpty, BenchRun.capture(executable: "/usr/bin/defaults", arguments: ["domains"]) != nil {
            check("2P-1.1", "设置域隔离：逐实例的隔离设置域一个都没有被写出来", true, "")
        } else if suites.isEmpty {
            unverified("2P-1.1", "设置域隔离：逐实例的隔离设置域一个都没有被写出来", "本机没有 defaults 命令")
        } else {
            check("2P-1.1", "设置域隔离：逐实例的隔离设置域一个都没有被写出来", false, "出现了：\(suites)")
        }
        cleanup = ["beganAt": NSNumber(value: began), "endedAt": NSNumber(value: benchNowNS()), "exits": exits,
                   "busyPorts": busy.map { NSNumber(value: $0) }, "portsStillListedWithAProcess": held.map { NSNumber(value: $0) },
                   "relayPairsLeft": NSNumber(value: relay?.pairCount ?? 0),
                   "launchDirectories": launchDirectories, "leftoverProcesses": leftover,
                   // 各次进程的结束时刻（与 launchDirectories 一一对应，没记下的是 null）：离线重算时窗口以此为界
                   "launchEnds": launchEnds.mapValues { $0.map { $0.map { NSNumber(value: $0) } ?? NSNull() } },
                   "productionDirectoryChanged": changed, "productionDirectoryRemoved": removed]
        writeJSON(cleanup, to: options.out + "/cleanup.json")
    }

    /// 正式数据目录里每个文件的修改时间：用来证明联测没有碰它。
    static func snapshotProductionDirectory() -> [String: Double] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let root = home + "/Library/Application Support/MatchSticksDriverStaion"
        guard let enumerator = FileManager.default.enumerator(atPath: root) else { return [:] }
        var snapshot: [String: Double] = [:]
        while let name = enumerator.nextObject() as? String {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: root + "/" + name) else { continue }
            snapshot[name] = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        }
        return snapshot
    }

    // MARK: 时钟标定

    /// 两项标定：① 逐实例 ping——实例回的时钟读数必须落在编排器「发出之后、收到之前」，两个进程读的才是同一个钟；
    /// ② 回环 UDP 单程时延——控制环的采样点在发送系统调用之后，机器人那边晚多久收到，用同一类套接字量出来。
    func calibrateClock() throws {
        begin("2P-1.9", "时钟标定")
        var report: [String: Any] = [:]
        for identifier in order {
            var samples: [[String: UInt64]] = []
            for _ in 0..<300 {
                let issued = benchNowNS()
                guard let reply = instance(identifier).call(["cmd": "ping"], timeout: 5),
                      let result = reply["result"] as? [String: Any],
                      let theirs = (result["t"] as? NSNumber)?.uint64Value else { continue }
                samples.append(["issued": issued, "theirs": theirs, "answered": benchNowNS()])
            }
            pings[identifier] = samples
            let outside = samples.filter { $0["theirs"]! < $0["issued"]! || $0["theirs"]! > $0["answered"]! }
            let roundTrips = samples.map { Double($0["answered"]! &- $0["issued"]!) / 1000 }.sorted()
            report[identifier] = ["samples": NSNumber(value: samples.count), "outside": NSNumber(value: outside.count),
                                  "roundTripMicroseconds": BenchRun.stats(roundTrips)]
            check("2P-1.9", "时钟标定 \(identifier)：\(samples.count) 次 ping，实例读数全部落在编排器的发出与收到之间（往返中位 \(Int(roundTrips.isEmpty ? 0 : roundTrips[roundTrips.count / 2])) µs）",
                  !samples.isEmpty && outside.isEmpty, "有 \(outside.count) 次落在区间之外：两个进程读的不是同一个钟")
        }
        // 回环 UDP 单程时延：独立进程里起一个接收端，收到带时间戳的数据报就把自己的读数回传。
        guard let port = benchPickPort(first: options.portBase + 900), port != 0 else {
            calibration = report
            unverified("2P-1.9", "回环 UDP 单程时延", "找不到探测端口")
            return
        }
        let receiver = try? benchSpawn(executable: options.selfPath, arguments: ["clockrecv", "--port", String(port)],
                                       environment: [:], stdoutPath: nil, stderrPath: options.out + "/clockrecv-stderr.txt")
        defer { benchTerminate(receiver) }
        let socket = SocketCompat.udpSocket()
        guard socket >= 0, SocketCompat.setReceiveTimeout(socket, seconds: 1) else {
            calibration = report
            unverified("2P-1.9", "回环 UDP 单程时延", "建探测套接字失败")
            return
        }
        var peer = SocketCompat.loopbackAddress(port: port)
        Thread.sleep(forTimeInterval: 0.2)
        func exchange() -> (sent: UInt64, received: UInt64, echoed: UInt64)? {
            let sent = benchNowNS()
            let datagram = Data(benchEncode64(sent))
            guard SocketCompat.sendDatagram(socket, datagram, &peer) >= 0 else { return nil }
            var source = SocketCompat.emptyAddress()
            var buffer = [UInt8](repeating: 0, count: 64)
            let count = SocketCompat.receiveFrom(socket, &buffer, buffer.count, &source)
            guard count == 16 else { return nil }
            let echoed = benchNowNS()
            return (sent, benchDecode64(Array(buffer[0..<8])), echoed)
        }
        guard exchange() != nil else {
            SocketCompat.closeSocket(socket)
            calibration = report
            unverified("2P-1.9", "回环 UDP 单程时延", "探测接收端没有应答")
            return
        }
        udpProbe = []
        for _ in 0..<2000 { if let sample = exchange() { udpProbe.append(sample) } }
        for _ in 0..<250 {
            Thread.sleep(forTimeInterval: 0.02)
            if let sample = exchange() { udpProbe.append(sample) }
        }
        let stop = Data()
        _ = SocketCompat.sendDatagram(socket, stop, &peer)
        SocketCompat.closeSocket(socket)
        let oneWay = BenchRun.stats(udpProbe.map { Double($0.received &- $0.sent) / 1000 }.sorted())
        let backToBack = BenchRun.stats(udpProbe.prefix(2000).map { Double($0.received &- $0.sent) / 1000 }.sorted())
        let paced = BenchRun.stats(udpProbe.dropFirst(2000).map { Double($0.received &- $0.sent) / 1000 }.sorted())
        report["loopbackUDP"] = ["samples": NSNumber(value: udpProbe.count), "oneWayMicroseconds": oneWay,
                                 "backToBack": backToBack, "paced20ms": paced]
        note(String(format: "回环 UDP 单程时延（发送后立刻取钟 → 对方 recvfrom 返回后立刻取钟）：%d 个样本，中位 %.0f µs，p99 %.0f µs，最大 %.0f µs",
                    udpProbe.count, oneWay["median"]?.doubleValue ?? 0, oneWay["p99"]?.doubleValue ?? 0, oneWay["max"]?.doubleValue ?? 0))
        calibration = report
        writeJSON(report, to: options.out + "/clock-calibration.json")
    }

    static func stats(_ sorted: [Double]) -> [String: NSNumber] {
        guard !sorted.isEmpty else { return [:] }
        func percentile(_ fraction: Double) -> NSNumber { NSNumber(value: sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * fraction))]) }
        return ["count": NSNumber(value: sorted.count), "min": percentile(0), "median": percentile(0.5),
                "p99": percentile(0.99), "max": percentile(1)]
    }

    // MARK: 事后分析（读各实例落盘的控制包）

    /// 某个实例历次进程的控制包记录文件，按启动先后。
    func controlRecordFiles(_ identifier: String) -> [String] {
        evidenceDirectories(for: identifier).map { $0 + "/control.jsonl" }
    }

    /// 一个实例整份控制包记录的读数（不限窗口，历次进程一起读）。文件大小没变就用上一次读的：
    /// 事后分析对同一个实例要按十几个窗口各取一次，没必要每次都把几万行重新解析一遍。
    func fullControlRecord(_ identifier: String) -> ControlRecordRead {
        let files = controlRecordFiles(identifier)
        let sizes = files.map { path in
            Int64((try? URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1)
        }
        if let cached = recordCache[identifier], cached.sizes == sizes { return cached.read }
        let read = ControlRecord.read(files: files, from: 0, to: UInt64.max)
        recordCache[identifier] = (sizes, read)
        return read
    }

    /// 一个实例的控制包记录在一段时间窗口 [from, to] 里的读数。
    func controlRecord(_ identifier: String, from: UInt64, to: UInt64) -> ControlRecordRead {
        fullControlRecord(identifier).narrowed(from: from, to: to)
    }

    /// 记下某个实例当前这个进程的结束时刻（见 launchEnds）。只往早了改。
    func noteLaunchEnd(_ identifier: String, at moment: UInt64) {
        guard var ends = launchEnds[identifier], let current = ends.last else { return }
        ends[ends.count - 1] = current.map { min($0, moment) } ?? moment
        launchEnds[identifier] = ends
    }

    /// 某个实例在某个时刻之后下一次被武装的时刻，以及这个时刻的依据。没有就是 nil。
    /// 按编排器自己的局次记录算，不读实例的房间事件。后面第一个把它列为参赛者的局：记了它的武装时刻就用它（依据 observed）；
    /// 更早的证据没记，退而用那一局的开赛命令时刻（依据 startCommand，命令到实际武装之间的几毫秒不在窗口里）。
    func nextArmedRound(_ identifier: String, after moment: UInt64) -> (at: UInt64, basis: EvidenceWindowEnd.Basis)? {
        EvidenceWindowEnd.nextArming(rounds: rounds.map { (startedAt: $0.startedAt, participants: $0.participants, armed: $0.armedAt) },
                                     instance: identifier, after: moment)
    }

    /// 一段证据窗口在某个实例上的终点（规则见 EvidenceWindowEnd.resolve）。兜底时刻通常是「现在」或这一局结束之后。
    func evidenceWindowEnd(_ identifier: String, after moment: UInt64, fallback: UInt64) -> (at: UInt64, bound: EvidenceWindowEnd.Bound) {
        EvidenceWindowEnd.resolve(after: moment, fallback: fallback, nextArming: nextArmedRound(identifier, after: moment),
                                  launchEnds: launchEnds[identifier] ?? [])
    }

    /// 这个实例的证据窗口终点定不定得下来。它的进程结束时刻记录不全（cleanup.json 对不上，#374）时，
    /// 只有止于下一次武装的窗口还判得了：那种窗口的终点不看进程结束，而且终点只会比真实的晚、不会早——
    /// 长了的那段里使能包是 0 个，短的自然也是 0 个。别的窗口记未验证并返回 true。
    func windowEndUnverifiable(_ identifier: String, bound: EvidenceWindowEnd.Bound, item: String, name: String) -> Bool {
        guard unreliableLaunches.contains(identifier) else { return false }
        if case .nextArming = bound { return false }
        unverified(item, name, "实例 \(identifier) 的进程结束时刻记录不全，窗口终点定不下来：\(launchNotes.joined(separator: "；"))")
        return true
    }

    /// 登记清单该对照的几样东西（#407）：摘要记的登记数（离线重算才有）、按局次记录每局每个参赛实例该有的倒数段断言、联测计划里场景登记的断言。
    func registryExpectations(summaryCount: UInt64? = nil, summaryKinds: [String: UInt64]? = nil) -> EvidenceFiles.RegistryExpectations {
        var expectations = EvidenceFiles.RegistryExpectations()
        expectations.summaryCount = summaryCount
        expectations.summaryKinds = summaryKinds
        expectations.countdown = rounds.flatMap { round in round.participants.map { .init(label: round.label, instance: $0) } }
        expectations.roundLabels = Set(rounds.map(\.label))
        expectations.planned = BenchRun.plannedZeroEnableWindows.map { .init(label: $0.label, instance: $0.instance, after: $0.after.rawValue) }
        return expectations
    }

    /// 逐条判「这段时间里不该有使能包」。每条窗口的起止、终点的依据、读数与判定写进 zero-enable-windows.json。
    /// after = firstDisable 的窗口以这个实例这一局的第一个失能包为锚点，找不到锚点就直接判不通过。
    /// 倒数段（after = armed）不按登记逐条判，按局次记录每局每个参赛实例派生（见 countdownWindow）。
    func evaluateZeroEnableWindows() {
        var entries: [[String: Any]] = []
        var commandBasis = 0
        var judged: Set<String> = []
        for window in zeroEnableWindows where window.after != .armed {
            // 同一条断言登记了两次的只判一次（重复登记本身由登记清单的核对报失败，见 loadEvidence）
            guard judged.insert("\(window.label)／\(window.instance)／\(window.after.rawValue)").inserted else { continue }
            guard let round = rounds.last(where: { $0.label == window.label }) else {
                check(window.item, "\(window.label)：登记的零使能断言对得上一局", false,
                      "zero-enable-windows.json 里有它的断言，rounds.jsonl 里没有这一局")
                continue
            }
            let end = evidenceWindowEnd(window.instance, after: round.startedAt, fallback: benchNowNS())
            let name = "\(window.label)：\(window.what)零使能包"
            if case .nextArming(_, .startCommand) = end.bound { commandBasis += 1 }
            if windowEndUnverifiable(window.instance, bound: end.bound, item: window.item, name: name) {
                entries.append(["label": window.label, "item": window.item, "instance": window.instance, "what": window.what,
                                "after": window.after.rawValue, "tRoundStart": NSNumber(value: round.startedAt),
                                "tTo": NSNumber(value: end.at), "endBound": end.bound.name, "endBoundBasis": end.bound.basisName ?? NSNull(),
                                "passed": NSNull(),
                                "problems": ["未验证：实例 \(window.instance) 的进程结束时刻记录不全，窗口终点定不下来"]])
                continue
            }
            let record = controlRecord(window.instance, from: round.startedAt, to: end.at)
            var from = round.startedAt
            var verdict: NoEnableCheck.Verdict
            switch window.after {
            case .start:
                verdict = NoEnableCheck.verdict(record, from: from, to: end.at)
            case .firstDisable:
                if let anchor = ControlEdges.compute(record.packets).transitionDisable {
                    from = anchor
                    verdict = NoEnableCheck.verdict(record.narrowed(from: anchor, to: end.at), from: anchor, to: end.at)
                } else {
                    verdict = NoEnableCheck.rejected(["这一局里没找到它的第一个失能包（首个 Auto 使能包之后）"])
                }
            case .armed:
                // 倒数段按局次记录派生（见 countdownWindow），不按登记逐条判
                continue
            }
            check(window.item, "\(name)（窗口里 \(verdict.packets) 个控制包）", verdict.passed,
                  verdict.problems.joined(separator: "；"))
            entries.append(["label": window.label, "item": window.item, "instance": window.instance, "what": window.what,
                            "after": window.after.rawValue, "tRoundStart": NSNumber(value: round.startedAt),
                            "tFrom": NSNumber(value: from), "tTo": NSNumber(value: end.at), "endBound": end.bound.name,
                            "endBoundBasis": end.bound.basisName ?? NSNull(),
                            "packets": NSNumber(value: verdict.packets), "enabledPackets": NSNumber(value: verdict.enabledPackets),
                            "firstEnabledPacket": verdict.firstEnabledPacket.map { NSNumber(value: $0) } ?? NSNull(),
                            "passed": verdict.passed, "problems": verdict.problems])
        }
        // 倒数段（#394）：每局每个参赛实例一段，按局次记录派生。登记文件里有没有这一条不决定判不判——
        // 更早的驱动没登记，只要记了武装时刻与统一开赛时刻，这一段照样判得了
        entries += rounds.flatMap { round in round.participants.map { countdownWindow(round, $0) } }
        // 更早的证据没记武装时刻：明说哪几段窗口的终点只到开赛命令，命令到实际武装之间的几毫秒判不了
        if commandBasis > 0 {
            note("有 \(commandBasis) 段零使能窗口的终点只能取到下一局开赛命令的时刻（这份证据没记武装时刻）：开赛命令到实际武装之间的几毫秒不在窗口里")
        }
        writeJSON(["note": "「这段时间里不该有使能包」的逐条判定。场景登记的窗口从这个实例这一局的第一个失能包（after = firstDisable）或开赛命令（after = start）起，"
                           + "到它下一次被武装的时刻（两端都算在内；endBound = nextArming）或它的进程结束（endBound = launchEnd）为止，两道截止都没有就到兜底时刻（fallback）。"
                           + "武装时刻的依据（endBoundBasis）：observed = 编排器观察到这个实例已武装的时刻，武装之前的控制包全在窗口里，之后到开赛之间是倒数、不会使能；"
                           + "startCommand = 这份证据没记武装时刻，取下一局开赛命令的时刻，命令到实际武装之间的几毫秒不在窗口里。"
                           + "倒数段（after = armed，#394）按局次记录每局每个参赛实例派生一段：从开赛命令到统一开赛时刻（endBound = startAt，两端都算在内），tArmed 是编排器观察到它已武装的时刻；"
                           + "这份证据没记武装时刻或统一开赛时刻的那些记 passed = null，原因在 problems 里。"
                           + "先看记录站不站得住、全不全，再数使能包；problems 为空才是通过",
                   "allowedGapNanoseconds": NSNumber(value: NoEnableCheck.allowedGap),
                   "windows": entries], to: options.out + "/zero-enable-windows.json")
    }

    /// 一局里一个参赛实例的倒数段（#394）：武装之后到统一开赛之前不该有使能包，窗口从开赛命令到统一开赛时刻（含，见 CountdownWindow）。
    /// 记了武装时刻才判得了：编排器观察到它已武装的时刻（rounds.jsonl 的 tArmed）说明这一局它确实武装了；没记的记未验证，不悄悄少一条。
    /// 终点由这一局的权威时间线定，不看进程结束时刻，所以进程结束时刻记录不全的实例（#374）这一段照样判得了。
    func countdownWindow(_ round: Round, _ identifier: String) -> [String: Any] {
        let name = "\(round.label)：\(identifier) 武装之后到统一开赛之前的倒数段零使能包"
        var entry: [String: Any] = ["label": round.label, "item": "2P-1.9", "instance": identifier, "what": "武装之后到统一开赛之前的倒数段",
                                    "after": After.armed.rawValue, "tRoundStart": NSNumber(value: round.startedAt),
                                    "tArmed": round.armedAt[identifier].map { NSNumber(value: $0) } ?? NSNull()]
        guard let bounds = CountdownWindow.bounds(command: round.startedAt, armed: round.armedAt[identifier], startAt: round.startAt > 0 ? round.startAt : nil) else {
            let reason = round.armedAt[identifier] == nil
                ? "这份证据没记 \(identifier) 在这一局的武装时刻（rounds.jsonl 的 tArmed），说不清它武装了没有，倒数段定不下范围"
                : "这一局没记统一开赛时刻（rounds.jsonl 的 tStartAt），倒数段的终点定不下来"
            unverified("2P-1.9", name, reason)
            entry["passed"] = NSNull()
            entry["problems"] = ["未验证：" + reason]
            return entry
        }
        let verdict = NoEnableCheck.verdict(controlRecord(identifier, from: bounds.from, to: bounds.to), from: bounds.from, to: bounds.to)
        check("2P-1.9", "\(name)（窗口里 \(verdict.packets) 个控制包）", verdict.passed, verdict.problems.joined(separator: "；"))
        entry["tFrom"] = NSNumber(value: bounds.from)
        entry["tTo"] = NSNumber(value: bounds.to)
        entry["endBound"] = "startAt"
        entry["packets"] = NSNumber(value: verdict.packets)
        entry["enabledPackets"] = NSNumber(value: verdict.enabledPackets)
        entry["firstEnabledPacket"] = verdict.firstEnabledPacket.map { NSNumber(value: $0) } ?? NSNull()
        entry["passed"] = verdict.passed
        entry["problems"] = verdict.problems
        return entry
    }

    func analyze() {
        begin("2P-1.9", "同步偏差、零使能断言与停机时延（读控制包记录）")
        // 登记清单与联测计划、局次记录对不对得上（#407）。联测时在这里查一遍：场景里登记的与计划表两边不一致，当场就红。
        // 离线重算还要对摘要，在 loadEvidence 里连同摘要一起查过了，这里不重复
        if options.reanalysisOf.isEmpty {
            let problems = EvidenceFiles.auditZeroEnableRegistry(
                zeroEnableWindows.map { .init(label: $0.label, item: $0.item, what: $0.what, instance: $0.instance, after: $0.after.rawValue) },
                entries: zeroEnableWindows.count, expectations: registryExpectations())
            check("证据完整性", "登记的 \(zeroEnableWindows.count) 条零使能断言与联测计划、局次记录对得上", problems.isEmpty,
                  problems.map { "\($0.rule)：\($0.detail)" }.joined(separator: "；"))
        }
        // 场景里登记的零使能断言在这里判：收尾之后，各实例的记录不再变动
        evaluateZeroEnableWindows()
        var perRound: [[String: Any]] = []
        var cleanSpreads: [String: [Double]] = [:]
        var pairSpreads: [String: [Double]] = [:]
        var lateness: [String: [Double]] = [:]
        for round in rounds {
            let to = round.endedAt &+ 1_000_000_000
            var edges: [String: ControlEdges] = [:]
            var entry: [String: Any] = ["label": round.label, "item": round.item, "participants": round.participants,
                                        "tStartCommand": NSNumber(value: round.startedAt), "tStartAt": NSNumber(value: round.startAt),
                                        "tArmed": round.armedAt.mapValues { NSNumber(value: $0) },
                                        "tEnd": NSNumber(value: round.endedAt), "completesNaturally": round.completesNaturally,
                                        "clean": round.label.hasPrefix("clean-")]
            if let schedule = round.schedule {
                entry["autoSeconds"] = NSNumber(value: schedule.auto)
                entry["transitionSeconds"] = NSNumber(value: schedule.transition)
                entry["teleopSeconds"] = NSNumber(value: schedule.teleop)
            }
            var reads: [String: ControlRecordRead] = [:]
            for identifier in order {
                reads[identifier] = controlRecord(identifier, from: round.startedAt, to: to)
                edges[identifier] = ControlEdges.compute(reads[identifier]!.packets)
                entry[identifier + ".enabledPackets"] = NSNumber(value: edges[identifier]!.enabledPackets)
                var times: [String: NSNumber] = [:]
                for edge in ScheduleEdge.allCases { times[edge.edgeKey] = NSNumber(value: edges[identifier]!.timestamp(for: edge) ?? 0) }
                entry[identifier + ".edges"] = times
            }
            // 未参赛的成员：整局零使能包。和别的零使能断言同一个判据——记录站得住、盖得住，数出来的 0 个才算数
            for identifier in order where !round.participants.contains(identifier) {
                let end = evidenceWindowEnd(identifier, after: round.startedAt, fallback: to)
                let name = "\(round.label)：未 Ready 的 \(identifier) 整局零使能包"
                if !round.endingKnown {
                    unverified("2P-1.7", name, "这一局的结束时刻读不出来（sync-deviation.json 里没有它的记录，或这个文件读不出来），整局的窗口定不下终点")
                    continue
                }
                if windowEndUnverifiable(identifier, bound: end.bound, item: "2P-1.7", name: name) { continue }
                let verdict = NoEnableCheck.verdict(controlRecord(identifier, from: round.startedAt, to: end.at), from: round.startedAt, to: end.at)
                check("2P-1.7", "\(name)（收到 \(verdict.packets) 个控制包）",
                      verdict.passed, verdict.problems.joined(separator: "；"))
            }
            var spreads: [String: Any] = [:]
            var roundLateness: [String: NSNumber] = [:]
            // 「干净局」只认标签以 clean- 开头、全员跑完的那几局。带故障的局即便权威结束原因是 completed，
            // 切点也被本机停机改写过了（例如 Auto 段被回车停下的实例，它的首个失能包不是过渡段），不能混进同步统计。
            let clean = round.label.hasPrefix("clean-") && round.completesNaturally
            // 干净局里每个参赛实例四个切点都得有。少一个就不能悄悄把它从统计里剔掉：全员跑完的一局里缺切点，
            // 正是记录出了问题的样子（#326）
            if clean, endingsUsable {
                for identifier in round.participants {
                    let found = edges[identifier] ?? ControlEdges()
                    let missing = ScheduleEdge.allCases.filter { found.timestamp(for: $0) == nil }
                    check("2P-1.9", "干净局 \(round.label)：\(identifier) 的四个切点在控制包记录里都找到了", missing.isEmpty,
                          "这一局它读到 \(found.packets) 个控制包，但找不到 \(missing.map { $0.rawValue }.joined(separator: "、")) 的首个对应控制包")
                    // 记录还得盖住整局（开赛命令到收场后 1 秒）。中途断过再接上的话，四个切点都在、只是落到恢复之后的那一包，
                    // 极差和迟到量会被悄悄带偏。容差与零使能窗口同一个：1 秒（#354）
                    let gaps = NoEnableCheck.coverage(reads[identifier] ?? ControlRecordRead(), from: round.startedAt, to: to)
                    check("2P-1.9", "干净局 \(round.label)：\(identifier) 的控制包记录盖住了整局（开头、相邻两包之间、结尾都没有超过 1 秒的空档）",
                          gaps.isEmpty, gaps.joined(separator: "；"))
                }
            }
            for edge in ScheduleEdge.allCases {
                let valid = round.participants.filter { edges[$0]?.timestamp(for: edge) != nil }
                guard valid.count >= 2 else { continue }
                let values = valid.compactMap { edges[$0]?.timestamp(for: edge) }
                let spread = SyncStatistics.spreadMilliseconds(values)
                spreads[edge.rawValue] = NSNumber(value: spread)
                guard clean, valid.count == round.participants.count else { continue }
                cleanSpreads[edge.rawValue, default: []].append(spread)
                for i in 0..<valid.count {
                    for j in (i + 1)..<valid.count {
                        let pair = [valid[i], valid[j]].sorted().joined(separator: "↔")
                        pairSpreads["\(pair)|\(edge.rawValue)", default: []].append(SyncStatistics.differenceMilliseconds(values[i], values[j]))
                    }
                }
                // 相对房主权威时间表的迟到量：该切点的首个控制包 −（开赛时刻 + 切点的标称偏移）。
                // 时间表按秒给，换成纳秒只在 SyncStatistics 里做一次，相减全程是纳秒。
                if let schedule = round.schedule, round.startAt > 0 {
                    for identifier in valid {
                        guard let packetAt = edges[identifier]?.timestamp(for: edge) else { continue }
                        let late = SyncStatistics.latenessMilliseconds(packetAt: packetAt, startAt: round.startAt,
                                                                       edge: edge, auto: schedule.auto, transition: schedule.transition, teleop: schedule.teleop)
                        lateness["\(identifier)|\(edge.rawValue)", default: []].append(late)
                        roundLateness["\(identifier)|\(edge.rawValue)"] = NSNumber(value: late)
                    }
                }
            }
            entry["spreadMilliseconds"] = spreads
            if !roundLateness.isEmpty { entry["latenessMilliseconds"] = roundLateness }
            perRound.append(entry)
        }
        // 有同步统计的干净局必须等于跑过的干净局：哪一局、哪台少了切点上面已经逐局报过，这里再对一次总数（#326）
        // 「跑过的干净局」按标签数：以 clean- 开头的局一局都不能少，少一局（哪怕因为 sync-deviation.json 里没有它的结束记录）这里都对不上
        let cleanRounds = rounds.filter { $0.label.hasPrefix("clean-") }.count
        if endingsUsable {
            check("2P-1.9", "跑过的 \(cleanRounds) 局干净局都进了同步统计（四个切点各 \(cleanRounds) 局）",
                  cleanRounds > 0 && ScheduleEdge.allCases.allSatisfy { cleanSpreads[$0.rawValue]?.count == cleanRounds },
                  ScheduleEdge.allCases.map { "\($0.rawValue)=\(cleanSpreads[$0.rawValue]?.count ?? 0) 局" }.joined(separator: "，"))
        } else {
            unverified("2P-1.9", "跑过的干净局都进了同步统计", "各局是否自然跑完读不出来（见证据完整性）：干净局的四个切点、记录覆盖与同步偏差都没有判")
        }
        // 两类数字分开报：cleanRoundsSpreadMilliseconds / pairSpreadMilliseconds 是实例之间的同步偏差，
        // latenessAgainstAuthoritativeTimelineMilliseconds 是各实例相对房主权威时间表的迟到量。两个量不能互相代替。
        deviations = ["perRound": perRound,
                      "cleanRoundsSpreadMilliseconds": cleanSpreads.mapValues { BenchRun.stats($0.sorted()) },
                      "spreadNote": "实例之间的同步偏差：干净局里同一切点上各实例首个对应控制包的最大值 − 最小值，单位毫秒。只在各实例之间相减，与时间表无关",
                      "pairSpreadMilliseconds": pairSpreads.mapValues { BenchRun.stats($0.sorted()) },
                      "pairSpreadNote": "同样是实例之间的同步偏差。键是「实例对|切点」，值是干净局里两台各自的首个对应控制包相差多少毫秒（取绝对值）",
                      "latenessAgainstAuthoritativeTimelineMilliseconds": lateness.mapValues { BenchRun.stats($0.sorted()) },
                      "latenessNote": "相对时间表的迟到量，与上面两项同步偏差不是一回事。键是「实例|切点」，值是干净局里该实例的首个对应控制包比「开赛时刻 + 切点标称偏移」晚多少毫秒（负数是早）；标称偏移按秒给、折成毫秒后再相减。各实例一起晚时迟到量增大而同步偏差不变",
                      "measurement": "每个切点取该实例控制环发出的首个对应控制包（Auto 使能、Transition 失能、Teleop 使能、结束失能）；时间戳在 sendto 返回后立刻取自系统单调时钟；同一台机器各进程读同一个钟（见 clock-calibration.json）；本机没有 BPF 权限，取不到单点 pcap"]
        for (event, values) in cleanSpreads.sorted(by: { $0.key < $1.key }) {
            let stats = BenchRun.stats(values.sorted())
            note(String(format: "干净局 %@ 切点的全员极差（最大值 − 最小值）：%d 局，最大 %.1f ms，中位 %.1f ms",
                        event, values.count, stats["max"]?.doubleValue ?? 0, stats["median"]?.doubleValue ?? 0))
        }
        // 0.35 秒是 ADR-0024 给出的待核定目标：按实测极差报告每一项是否落在目标内，不替用户下采纳结论。
        for (event, values) in cleanSpreads.sorted(by: { $0.key < $1.key }) where !values.isEmpty {
            let worst = values.max() ?? 0
            let inside = values.filter { $0 <= 350 }.count
            note(String(format: "%@ 切点：%d / %d 个干净局的极差不超过 350 ms，最差 %.1f ms", event, inside, values.count, worst))
        }
        // 迟到量对着房主的权威时间表，和上面的实例间极差是两个量：全体一起晚，极差不变而迟到量增大
        note("以下迟到量相对房主权威时间表（开赛时刻 + 切点标称偏移），与上面的实例间极差是两个量，不能互相代替")
        for (key, values) in lateness.sorted(by: { $0.key < $1.key }) {
            let stats = BenchRun.stats(values.sorted())
            note(String(format: "干净局 %@ 相对权威时间表的迟到量：%d 局，中位 %.1f ms，最大 %.1f ms",
                        key, values.count, stats["median"]?.doubleValue ?? 0, stats["max"]?.doubleValue ?? 0))
        }
        // 停机时延：事件之后该实例控制环发出的首个失能包
        var latencies: [[String: Any]] = []
        var commandBasis = 0
        var readingProblems: [String] = []
        var anyReading = false
        for moment in latencyMoments {
            // 窗口止于这个实例下一次被武装的时刻（两端都算在内；之后的使能属于下一局）或它的进程结束；都没有就往后看 30 秒。
            // 30 秒的兜底只在没有下一次武装时才用：房主异常退出后成员要等 30 秒才退出房间，下一局在那之后才武装，
            // 兜底抢在前面的话窗口会提前零点一秒收尾，中间那一段没人看
            // 下一局按编排器自己的局次记录找，不读实例的房间事件：房主的事件环里不记 matchArmed，
            // 按事件找的话房主的窗口会一直伸到 30 秒、跨过它的下一次武装，把下一局的正常使能也算成违规（#327）
            let bound = EvidenceWindowEnd.latencyEnd(after: moment.at, horizon: 30_000_000_000, nextArming: nextArmedRound(moment.instance, after: moment.at),
                                                     launchEnds: launchEnds[moment.instance] ?? [])
            let until = bound.at
            if case .nextArming(_, .startCommand) = bound.bound { commandBasis += 1 }
            let who = "\(moment.name)：\(moment.instance)"
            let wholeName = "\(who) 的停机时延，以及之后到下一次武装前的零使能包"
            let windowSeconds = Double(until &- moment.at) / 1_000_000_000
            var entry: [String: Any] = ["name": moment.name, "instance": moment.instance, "tEvent": NSNumber(value: moment.at),
                                        "tIssued": moment.issued.map { NSNumber(value: $0) } ?? NSNull(), "windowEnd": NSNumber(value: until),
                                        "windowEndBound": bound.bound.name, "endBoundBasis": bound.bound.basisName ?? NSNull(),
                                        "after": moment.after?.rawValue ?? NSNull(), "limitMilliseconds": moment.limitMilliseconds.map { NSNumber(value: $0) } ?? NSNull()]
            if windowEndUnverifiable(moment.instance, bound: bound.bound, item: "2P-1.12", name: wholeName) {
                entry["firstDisabledPacket"] = NSNull()
                entry["unverified"] = "实例 \(moment.instance) 的进程结束时刻记录不全，窗口终点定不下来"
                latencies.append(entry)
                continue
            }
            let record = controlRecord(moment.instance, from: moment.at, to: until)
            let first = AfterMoment.compute(moment.at, in: record.packets).firstDisabled
            // 使能包从哪里数起（LatencyStart）：命令类的从处理完那一刻数起——实例处理命令时同步发出的失能包比 tDone 早一点，
            // 要是从「事件之后的首个失能包」数起，处理完到下一个控制包之间这最长 20 ms 就没人看；外部计时的事件实例要到失能才知道，从首个失能包数起；
            // 更早的 latencies.json 两者都没记的，从首个失能包数起（EvidenceFiles.latencyCountFrom），判不了的记未验证（#413）
            // 处理完之后、到窗口结束之前不该再有使能包。数使能包之前先看这段记录站不站得住、全不全：
            // 只数读得出来的使能包，记录是空的或者中途断了也会得到 0 个（#311）
            let counting = EvidenceFiles.latencyCountFrom(after: moment.after, at: moment.at, firstDisabled: first)
            let evidence = counting.map { NoEnableCheck.verdict(record, from: moment.at, to: until, countFrom: $0) }
            // 命令先发出、实例才有反应：发出时刻晚于处理完成的时刻或首个失能包，只可能是证据坏了。离线重算时读取那头已经拒了
            // 发出晚于处理完成的，这里兜住其余的；联测时两条都在这里查。记下来，相减时不拿它去减出一个天文数字
            if let issued = moment.issued, issued > moment.at, moment.after == .handled {
                check("证据完整性", "发出时刻不晚于处理完成的时刻（命令先发出、实例才处理完）", false, "\(who) 的 tIssued \(issued) 晚于 tEvent \(moment.at)")
            }
            if let issued = moment.issued, let first, issued > first {
                check("证据完整性", "latencies.json：发出时刻不晚于这个实例的首个失能控制包", false,
                      "\(who) 的 tIssued \(issued) 晚于首个失能控制包 \(first)")
            }
            let sinceDone = first.map { Double($0 &- moment.at) / 1_000_000 }
            let sinceIssued: Double? = first.flatMap { first in
                moment.issued.map { issued in Double(first &- (issued <= first ? issued : moment.at)) / 1_000_000 }
            }
            if let first {
                entry["firstDisabledPacket"] = NSNumber(value: first)
                entry["countFrom"] = counting.map { NSNumber(value: $0) } ?? NSNull()
                entry["millisecondsAfterHandled"] = NSNumber(value: sinceDone ?? 0)
                if let sinceIssued { entry["millisecondsAfterIssued"] = NSNumber(value: sinceIssued) }
                entry["enabledPacketsAfterFirstDisable"] = NSNumber(value: evidence?.enabledPackets ?? 0)
                entry["packetsInWindow"] = NSNumber(value: evidence?.packets ?? record.packets.count)
                entry["evidenceProblems"] = evidence?.problems ?? []
            } else {
                entry["firstDisabledPacket"] = NSNull()
            }
            let read = EvidenceFiles.LatencyRecord(name: moment.name, instance: moment.instance, at: moment.at, issued: moment.issued, limitMilliseconds: moment.limitMilliseconds,
                                                   after: moment.after, claim: moment.claim)
            // 离线重算：文件里记下的读数要与按控制包记录重算的对得上，对不上说明这份 latencies.json 不是这份记录算出来的（#408）
            if !moment.claim.isEmpty {
                anyReading = true
                readingProblems += EvidenceFiles.latencyReadingProblems(moment.claim, moment: read, firstDisabled: first, windowEnd: until).map { "\(who)：\($0)" }
            }
            // 判得了多少判多少：没记合格上限的，事件之后的使能包照样判、上限记未验证；口径定不出来的，从首个失能包之后判（#408、#413）
            switch EvidenceFiles.latencyJudgment(read, firstDisabled: first, evidence: evidence, windowSeconds: windowSeconds) {
            case .unverified(let name, let reason):
                unverified("2P-1.12", name, reason)
                entry["unverified"] = reason
            case .checked(let name, let passed, let problems, let unverifiedName, let unverifiedReason):
                // 失败明细只写真正没满足的那几条：慢了、之后又使能了、证据站不住或盖不住
                check("2P-1.12", name, passed, problems.joined(separator: "；"))
                if let unverifiedName, let unverifiedReason {
                    unverified("2P-1.12", unverifiedName, unverifiedReason)
                    entry["unverified"] = unverifiedReason
                }
            }
            latencies.append(entry)
        }
        if anyReading {
            check("证据完整性", "latencies.json：记下的读数与按控制包记录重算的对得上", readingProblems.isEmpty, readingProblems.joined(separator: "；"))
        }
        writeJSON(deviations, to: options.out + "/sync-deviation.json")
        if commandBasis > 0 {
            note("有 \(commandBasis) 段停机时延窗口的终点只能取到下一局开赛命令的时刻（这份证据没记武装时刻）：开赛命令到实际武装之间的几毫秒不在窗口里")
        }
        self.latencies = ["note": "事件之后该实例控制环发出的首个失能控制包，以及之后到它下一次被武装的时刻（含；windowEndBound = nextArming）或进程结束（launchEnd）之间的使能包数。"
                                   + "两道截止都没有才往后看 30 秒（fallback）：兜底不抢在下一次武装前面。"
                                   + "武装时刻的依据（endBoundBasis）：observed = 编排器观察到这个实例已武装的时刻；startCommand = 这份证据没记武装时刻，取下一局开赛命令的时刻，"
                                   + "命令到实际武装之间的几毫秒不在窗口里。 millisecondsAfterIssued 只在发出时刻不晚于首个失能包时才有意义"
                                   + " after 是使能包从哪里数起：handled = 事件时刻是实例处理完命令的那一刻，从它数起；firstDisabled = 外部计时的事件，从事件之后的首个失能包数起。countFrom 是实际数起的时刻",
                          "moments": latencies]
        writeJSON(self.latencies, to: options.out + "/latencies.json")
    }

    // MARK: 结论

    func writeSummary() {
        var items: [String: Any] = [:]
        for (item, tally) in tallies {
            items[item] = ["status": tally.failed > 0 ? "失败" : (tally.passed > 0 ? "通过" : "未验证"),
                           "passed": NSNumber(value: tally.passed), "failed": NSNumber(value: tally.failed),
                           "unverified": NSNumber(value: tally.unverified), "failedNames": tally.failedNames]
        }
        var windowKinds: [String: UInt64] = [:]
        for window in zeroEnableWindows { windowKinds[window.after.rawValue, default: 0] += 1 }
        let summary: [String: Any] = [
            "baselineSHA": options.sha,
            "reanalysisOf": options.reanalysisOf,
            "negativeControl": options.negativeControl,
            "negativeControlsApplied": negativeControlsApplied,
            "zeroEnableWindows": NSNumber(value: zeroEnableWindows.count),
            // 按起算点分类的登记数：离线重算拿它与登记清单对（#407）
            "zeroEnableWindowKinds": windowKinds.mapValues { NSNumber(value: $0) },
            "startedAt": NSNumber(value: startedAt),
            "startedWallClock": ISO8601DateFormatter().string(from: Date()),
            "endedAt": NSNumber(value: benchNowNS()),
            "durationSeconds": NSNumber(value: benchSeconds(benchNowNS() &- startedAt)),
            "portPlan": portPlan,
            "roomCode": roomCode,
            "checks": NSNumber(value: checkCount), "failures": NSNumber(value: failures), "unverified": NSNumber(value: unverifiedCount),
            "items": items,
            "calibration": calibration,
            "cleanup": cleanup,
        ]
        writeJSON(summary, to: options.out + "/summary.json")
        print("\n== 汇总：\(checkCount) 项检查，\(failures) 项失败，\(unverifiedCount) 项未验证；证据目录 \(options.out)")
        if !options.negativeControl.isEmpty {
            print("!! 这是负对照（\(options.negativeControl)），证据记录被故意做过手脚，预期失败；不能当联测结果用")
            fflush(stdout)
        }
        for item in items.keys.sorted() {
            let entry = items[item] as! [String: Any]
            print("   \(item)：\(entry["status"]!)（通过 \(entry["passed"]!)，失败 \(entry["failed"]!)，未验证 \(entry["unverified"]!)）")
        }
        fflush(stdout)
    }
}

func benchEncode64(_ value: UInt64) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) } }
func benchDecode64(_ bytes: [UInt8]) -> UInt64 {
    bytes.enumerated().reduce(UInt64(0)) { $0 | (UInt64($1.element) << (8 * UInt64($1.offset))) }
}

// MARK: 时钟标定的回环 UDP 接收端（独立进程）

/// 收到带时间戳的数据报就把自己的读数放在最前面原路回给对方；收到空数据报即退出。
func benchClockReceiverMain(_ arguments: [String]) -> Never {
    var port: UInt16 = 0
    var iterator = arguments.makeIterator()
    while let flag = iterator.next() {
        if flag == "--port" { port = UInt16(iterator.next() ?? "") ?? 0 }
    }
    let fd = SocketCompat.udpSocket()
    guard fd >= 0, port > 0 else { exit(2) }
    _ = SocketCompat.setReuseAddress(fd)
    var address = SocketCompat.loopbackAddress(port: port)
    guard SocketCompat.bindSocket(fd, &address) == 0 else { exit(3) }
    while true {
        var source = SocketCompat.emptyAddress()
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = SocketCompat.receiveFrom(fd, &buffer, buffer.count, &source)
        guard count > 0 else { break }
        var reply = Data(benchEncode64(benchNowNS()))
        reply.append(contentsOf: buffer[0..<count])
        _ = SocketCompat.sendDatagram(fd, reply, &source)
    }
    exit(0)
}
