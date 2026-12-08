import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(WinSDK)
import WinSDK
#endif

// MARK: - 无头宿主与 CLI 的进程边界（AI CLI Phase 2，ADR-0023）
//
// 这里是 Phase 2 唯一碰进程的地方：停机信号怎么记下来、守护进程怎么脱离终端、仿真器怎么拉起来怎么收、
// 端口怎么挑。Windows 没有会话与 SIGTERM：守护进程随启动它的控制台一起走，被强行结束时就按「会话结束」
// 那条路失能（对端一关，宿主的会话线程立刻看到）。

/// 停机请求的标记。信号处理函数里只做一次赋值（异步信号安全），主循环自己去读。
public enum AIStopFlag {
    static let pointer: UnsafeMutablePointer<Int32> = {
        let storage = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        storage.initialize(to: 0)
        return storage
    }()

    /// 有没有收到过停机请求。测试可以直接置位，不必真的发信号。
    public static var isRaised: Bool { pointer.pointee != 0 }

    public static func raise() { pointer.pointee = 1 }

    public static func reset() { pointer.pointee = 0 }
}

/// 启动自己的那个进程还在不在（POSIX）。第一次调用记下父进程号，之后父进程号变了就是它没了。
/// Windows 上没有等价的轻量做法，恒为 false：那里只靠会话结束那一条路失能。
public enum AICallerLiveness {
    private static let firstParent: UnsafeMutablePointer<Int32> = {
        let storage = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        storage.initialize(to: 0)
        return storage
    }()

    public static func callerHasExited() -> Bool {
        #if os(Windows)
        return false
        #else
        let parent = Int32(getppid())
        if firstParent.pointee == 0 {
            firstParent.pointee = parent
            return false
        }
        return parent != firstParent.pointee
        #endif
    }
}

public enum AIProcessSignals {
    /// 把 SIGINT / SIGTERM 记到 AIStopFlag 上。Windows 不装：那两个信号在控制台里另有默认行为。
    public static func installStopHandlers() {
        #if !os(Windows)
        _ = AIStopFlag.pointer // 先把存储分配好，信号处理函数里不再做任何分配
        signal(SIGINT) { _ in AIStopFlag.raise() }
        signal(SIGTERM) { _ in AIStopFlag.raise() }
        #endif
    }

    /// 守护进程脱离启动它的终端（POSIX：新会话）。已经是会话首进程时系统会拒绝，那就是不用脱离。
    public static func detachFromTerminal() {
        #if !os(Windows)
        _ = setsid()
        #endif
    }
}

/// 拉起子进程与挑端口。全部经 Foundation 的 Process 与 SocketCompat，三个平台同一套写法。
public enum AIHeadlessProcess {
    /// 一次子进程：守护进程拉起来的外部仿真器。标准输入接一条管道当生命线——
    /// 守护进程一死，管道的写端随之关闭，仿真器读到 EOF 自己退出，不会留下没人管的进程。
    public final class Child: @unchecked Sendable {
        public let process = Process()
        public let lifeline = Pipe()
        public private(set) var launched = false

        /// - Returns: 没有拉起来时的原因；nil 表示起来了。
        public func launch(executable: String, arguments: [String], environment: [String: String]) -> String? {
            #if os(Windows)
            AIHeadlessProcess.makeStandardHandlesNonInheritable()
            #endif
            guard FileManager.default.isExecutableFile(atPath: executable) else { return "executable_not_found" }
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = environment
            process.standardInput = lifeline
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                launched = true
                return nil
            } catch {
                return "spawn_failed"
            }
        }

        public var isRunning: Bool { launched && process.isRunning }

        /// 先礼后兵：终止信号，等一会儿，还在就强杀。幂等。
        public func terminate() {
            guard launched, process.isRunning else {
                _ = try? lifeline.fileHandleForWriting.close()
                return
            }
            process.terminate()
            var waitedMs = 0
            while process.isRunning, waitedMs < 1_000 {
                Thread.sleep(forTimeInterval: 0.02)
                waitedMs += 20
            }
            if process.isRunning {
                #if !os(Windows)
                _ = kill(process.processIdentifier, SIGKILL)
                #endif
                var killWaitMs = 0
                while process.isRunning, killWaitMs < 1_000 {
                    Thread.sleep(forTimeInterval: 0.02)
                    killWaitMs += 20
                }
            }
            _ = try? lifeline.fileHandleForWriting.close()
        }
    }

    #if os(Windows)
    /// 拉起子进程之前调一次：把本进程三个标准句柄上的「可继承」标记去掉。
    ///
    /// Foundation 的 Process 在 Windows 上创建子进程时继承全部可继承句柄，子进程会把本进程的标准输出、
    /// 标准错误一并拿走。调用方若用管道接住本进程的输出（`sim start | jq`、测试夹具），管道的写端就被子进程占着，
    /// 要等它退出才读得到文件结束。只影响之后创建的子进程，本进程自己照常使用这些句柄。
    public static func makeStandardHandlesNonInheritable() {
        for kind in [STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE] {
            guard let handle = GetStdHandle(kind), !SocketCompat.LocalPipe.isInvalid(handle) else { continue }
            _ = SetHandleInformation(handle, DWORD(HANDLE_FLAG_INHERIT), 0)
        }
    }

    /// Windows 上拉起脱离终端的守护进程。
    ///
    /// 不经 Foundation.Process：swift-corelibs-foundation 在 Windows 上总是以 bInheritHandles=TRUE 调 CreateProcessW，
    /// 会把调用方用来监控本进程退出的内部 taskSocketPair 句柄一并交给守护进程；结果本进程退出（甚至被 TerminateProcess）后，
    /// 调用方的 Process.isRunning 仍一直为真直到守护进程退出。直接调 CreateProcessW 且 bInheritHandles=false，
    /// 守护进程不继承任何句柄，只沿用当前环境变量块。
    public static func spawnDetachedDaemon(executable: String) -> (pid: Int32, error: UInt32) {
        var startup = STARTUPINFOW()
        startup.cb = DWORD(MemoryLayout<STARTUPINFOW>.size)
        var info = PROCESS_INFORMATION()
        // DETACHED_PROCESS (0x00000008) | CREATE_NEW_PROCESS_GROUP (0x00000200)，值按 WinBase.h
        let creationFlags: DWORD = 0x0000_0008 | 0x0000_0200
        var commandLine: [WCHAR] = Array("\"\(executable)\" daemon".utf16) + [0]
        let created = executable.withCString(encodedAs: UTF16.self) { app in
            commandLine.withUnsafeMutableBufferPointer { cmd in
                CreateProcessW(app, cmd.baseAddress, nil, nil, false, creationFlags, nil, nil, &startup, &info)
            }
        }
        guard created else { return (0, GetLastError()) }
        if let thread = info.hThread { _ = CloseHandle(thread) }
        if let process = info.hProcess { _ = CloseHandle(process) }
        return (Int32(bitPattern: info.dwProcessId), 0)
    }
    #endif

    /// 与当前可执行文件同目录的外部仿真器（MatchSticksDriverStaionSim）。没有就返回 nil。
    public static func siblingSimulatorPath() -> String? {
        guard let executable = Bundle.main.executablePath, !executable.isEmpty else { return nil }
        let directory = URL(fileURLWithPath: executable).deletingLastPathComponent()
        #if os(Windows)
        let name = "MatchSticksDriverStaionSim.exe"
        #else
        let name = "MatchSticksDriverStaionSim"
        #endif
        let candidate = directory.appendingPathComponent(name).path
        return FileManager.default.isExecutableFile(atPath: candidate) ? candidate : nil
    }

    /// 在回环上各占一个系统分配的端口，读出来再放开：拿到的三个端口此刻都是空的。
    /// 给外部仿真器用（它自己绑端口）；放开到它绑上之间有一个很短的空档，本机工具可以接受。
    public static func freeLoopbackPorts() -> (control: UInt16, tcp: UInt16, nt4: UInt16)? {
        var held: [Int32] = []
        defer { for fd in held { SocketCompat.closeSocket(fd) } }
        func hold(udp: Bool) -> UInt16? {
            let fd = udp ? SocketCompat.udpSocket() : SocketCompat.tcpSocket()
            guard fd >= 0 else { return nil }
            var address = SocketCompat.loopbackAddress(port: 0)
            guard SocketCompat.bindSocket(fd, &address) == 0, let local = SocketCompat.localAddress(fd) else {
                SocketCompat.closeSocket(fd)
                return nil
            }
            held.append(fd)
            return SocketCompat.port(of: local)
        }
        guard let control = hold(udp: true), let tcp = hold(udp: false), let nt4 = hold(udp: false) else { return nil }
        return (control, tcp, nt4)
    }
}
