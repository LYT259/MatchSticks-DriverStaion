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

// MARK: - 跨平台套接字薄层（Darwin / Linux / Windows 共用一套调用面）
//
// DSCore 的 UDP/TCP 服务器与 DSCoreTests 原先直接写 BSD 调用；三平台差异全部收口到这里：
// - 句柄统一 Int32：Windows 的 SOCKET 句柄按 Winsock 惯例可在 32 位内无损往返，
//   INVALID_SOCKET 映射为 -1，与 POSIX 的 `fd < 0` 约定一致；
// - 错误码：POSIX 读 errno，Windows 读 WSAGetLastError（WSAE* 码值不同，常量经本层取用）；
// - 非阻塞：POSIX fcntl(O_NONBLOCK)，Windows ioctlsocket(FIONBIO)；
// - connect 等待：Darwin 用 select 写/异常集合（poll 在 macOS 上对 RST 不可靠，见 DSClient 注释），
//   Linux 用 poll，Windows 用 WSAPoll（Winsock 的 select 在 windows-2025-vs2026 上对 connect 完成从不置位）；
// - SIGPIPE：Linux 的 send 带 MSG_NOSIGNAL；Darwin 没有这个标志，创建套接字时设 SO_NOSIGPIPE
//   （否则写到对端已关闭的套接字会以 SIGPIPE 杀死整个进程）；Windows 没有这个信号；
// - 数字地址解析/格式化用纯 Swift，IPv4 文法与 inet_pton 一致（允许前导零、拒绝 >255）；
//   主机名解析（DSClient 的 mDNS）经 resolveIPv4Hosts：Darwin / Linux 用 getaddrinfo，
//   Windows 用宽字符版 GetAddrInfoW / FreeAddrInfoW（getaddrinfoA 是宏别名，WinSDK 模块不导入）；
// - 接口绑定（IP_BOUND_IF）只在 Darwin 实现，Linux 用 SO_BINDTOIFINDEX；Windows 不实现
//   （该特性用于排除 macOS 的 Clash TUN 虚拟网卡，Windows 按系统路由）——三平台各有编译分支，
//   Windows 分支不落入 Darwin 分支。钉一下马上要恢复的（发现查询的定向广播）走 setEgressInterfaceIndex：
//   Linux 用 IP_UNICAST_IF，非特权进程也解得开，SO_BINDTOIFINDEX 解不开；
// - 可变参数的 C 函数（_open 等）Swift 不导入：打开空设备改用定参的 _sopen_s；
// - 「可重绑但不共享」的绑定语义三平台对齐（见 setReuseAddress）：DS 固定绑定 UDP 1150、被占即失败的不变量
//   在 Windows 上不能靠 SO_REUSEADDR（它允许任意无特权进程强绑已占用端口），改用 SO_EXCLUSIVEADDRUSE。
// - 本机 IPC（AI CLI，ADR-0022）：Darwin / Linux 用 Unix Domain Socket，Windows 用命名管道，都在这里
//   （LocalSocket / LocalPipe），不占任何网卡地址与 TCP / UDP 端口。端点文件的系统调用也在这里
//   （lstat / mkdir / chmod / unlink / 带凭据的 accept）；目录与旧路径是否可信的判断在 AILocalTransport；
// - WebSocket 与本机 IPC 共用的有界读写（receiveWithin / sendWithin）与安全随机字节（secureRandomBytes）；
// - 联机练习房间传输层与局域网发现补的薄封装：SO_BROADCAST（发现查询发定向广播）、TCP_NODELAY（成对的小帧不攒包）
//   与 getpeername（对端地址）；它用的发送超时是既有的 setSendTimeout，写不完即断链、不续写；
//
// Windows 常量导入说明：Swift 的 ClangImporter 只保证导入「纯整数字面量/简单表达式」的 C 宏；
// WinSDK 里 FIONBIO（_IOW(...) 含 sizeof）、SO_EXCLUSIVEADDRUSE（(int)(~SO_REUSEADDR)）、SD_BOTH、
// SIO_UDP_CONNRESET 等以函数式或带转换的宏定义，不保证能导入，本层按 SDK 头文件的值写字面量。
//
// 方法名刻意避开 C 全局函数名（bind/send/recv/close…）：同名静态方法会在 enum 内遮蔽 C 函数。

public enum SocketCompat {

    public typealias Handle = Int32
    public static let invalidHandle: Int32 = -1
    /// AF_INET（套接字族常量，供调用方比较 sin_family）
    public static let afINET: Int32 = AF_INET
    /// IPv4 套接字地址。业务文件一律用这个别名，不直接写 C 类型名：
    /// 只 import Foundation 的文件在 macOS / Linux 上写得出来，在 Windows 上编不过。
    public typealias Address = sockaddr_in

    #if os(Windows)
    public typealias SocketLength = Int32
    public typealias Family = ADDRESS_FAMILY
    #else
    public typealias SocketLength = socklen_t
    public typealias Family = sa_family_t
    #endif

    // MARK: 常量

    #if os(Windows)
    public static let ebadf = WSAEBADF
    public static let enotsock = WSAENOTSOCK
    public static let einval = WSAEINVAL
    /// 通用 I/O 错误：Winsock 无 WSAEIO，测试脚本注入的 EIO 码值原样透传
    public static let eio = EIO
    public static let eintr = WSAEINTR
    public static let einprogress = WSAEINPROGRESS
    public static let ewouldblock = WSAEWOULDBLOCK
    public static let econnrefused = WSAECONNREFUSED
    public static let enetunreach = WSAENETUNREACH
    public static let ehostunreach = WSAEHOSTUNREACH
    public static let etimedout = WSAETIMEDOUT
    public static let enoprotoopt = WSAENOPROTOOPT
    public static let eopnotsupp = WSAEOPNOTSUPP
    public static let eaddrinuse = WSAEADDRINUSE
    public static let eacces = WSAEACCES
    public static let eafnosupport = WSAEAFNOSUPPORT
    /// 数据报比接收缓冲区长。Windows 的 recvfrom 这时返回 -1 并报这个码（POSIX 返回截断后的长度）。
    public static let emsgsize = WSAEMSGSIZE
    #else
    public static let ebadf = EBADF
    public static let enotsock = ENOTSOCK
    public static let einval = EINVAL
    public static let eio = EIO
    public static let eintr = EINTR
    public static let einprogress = EINPROGRESS
    public static let ewouldblock = EWOULDBLOCK
    public static let econnrefused = ECONNREFUSED
    public static let enetunreach = ENETUNREACH
    public static let ehostunreach = EHOSTUNREACH
    public static let etimedout = ETIMEDOUT
    public static let enoprotoopt = ENOPROTOOPT
    public static let eopnotsupp = EOPNOTSUPP
    public static let eaddrinuse = EADDRINUSE
    public static let eacces = EACCES
    public static let eexist = EEXIST
    public static let eafnosupport = EAFNOSUPPORT
    public static let eagain = EAGAIN
    public static let emsgsize = EMSGSIZE
    #endif

    /// 非阻塞 connect 已被内核接受（POSIX EINPROGRESS；Windows 返回 WSAEWOULDBLOCK）
    public static func connectPending(_ code: Int32) -> Bool {
        code == einprogress || code == ewouldblock
    }

    /// 非阻塞 recv/send 的「暂无数据/缓冲暂满」。
    /// Windows 上另含带 SO_RCVTIMEO 的阻塞接收到期：Winsock 报 WSAETIMEDOUT，而 POSIX 同一场合是 EAGAIN
    ///（不对齐的话「对端无应答」在 Windows 会被当成连接重置一类的硬错误）。
    public static func wouldBlock(_ code: Int32) -> Bool {
        #if os(Windows)
        return code == ewouldblock || code == etimedout
        #else
        return code == eagain || code == ewouldblock
        #endif
    }

    /// 最近一次套接字调用的错误码（POSIX errno / Windows WSAGetLastError）
    public static var lastError: Int32 {
        #if os(Windows)
        return WSAGetLastError()
        #else
        return errno
        #endif
    }

    // MARK: 生命周期

    public static func udpSocket() -> Int32 {
        #if os(Windows)
        let fd = makeSocket(type: datagramSocketType)
        guard fd >= 0 else { return fd }
        // 关闭 Winsock 默认行为「对端端口不可达（ICMP port unreachable）→ 下一次 recvfrom 报 WSAECONNRESET」，
        // 使 UDP 接收失败分类与 POSIX 一致（暂无数据/超时），DS 控制环与测试桩不会把它当成硬错误。
        var disable: Int32 = 0
        var returned: UInt32 = 0
        _ = WSAIoctl(socketHandle(fd), windowsSIO_UDP_CONNRESET, &disable,
                     UInt32(MemoryLayout<Int32>.size), nil, 0, &returned, nil, nil)
        return fd
        #else
        return makeSocket(type: datagramSocketType)
        #endif
    }
    public static func tcpSocket() -> Int32 { makeSocket(type: streamSocketType) }

    /// Winsock 初始化（Windows：WSAStartup 2.2，进程内幂等、线程安全；其余平台空操作）。
    /// 任何不经本层创建套接字而直接调用 Winsock API（如 getaddrinfo）的代码，必须先调用本方法——
    /// 否则 Windows 上会得到 WSANOTINITIALISED。
    public static func ensureInitialized() {
        #if os(Windows)
        windowsStartup
        #endif
    }

    #if os(Windows)
    private static let windowsStartup: Void = {
        var data = WSADATA()
        _ = WSAStartup(WORD(0x0202), &data)
    }()

    /// WinSDK 里以函数式/带转换宏定义、Swift 不保证能导入的常量（值按 SDK 头文件）：
    /// - FIONBIO = _IOW('f', 126, u_long) = IOC_IN | (sizeof(u_long) << 16) | ('f' << 8) | 126（winsock.h）
    /// - SO_EXCLUSIVEADDRUSE = ((int)(~SO_REUSEADDR))，SO_REUSEADDR = 0x0004（ws2def.h）
    /// - SD_BOTH = 0x02（winsock2.h）
    /// - SIO_UDP_CONNRESET = IOC_IN | IOC_VENDOR | 12 = 0x80000000 | 0x18000000 | 12（mstcpip.h）
    private static let windowsFIONBIO: Int32 = Int32(bitPattern: 0x8004_667E)
    private static let windowsSO_EXCLUSIVEADDRUSE: Int32 = -5
    private static let windowsSD_BOTH: Int32 = 0x02
    private static let windowsSIO_UDP_CONNRESET: UInt32 = 0x9800_000C
    #endif

    #if os(Linux)
    private static let datagramSocketType = Int32(SOCK_DGRAM.rawValue)
    private static let streamSocketType = Int32(SOCK_STREAM.rawValue)
    #else
    private static let datagramSocketType = SOCK_DGRAM
    private static let streamSocketType = SOCK_STREAM
    #endif

    /// - AF_UNIX（本机 IPC）只在 Darwin / Linux 创建：streamSocket() 走这里，address 族由调用方填。
    private static func makeSocket(type: Int32, family: Int32 = AF_INET) -> Int32 {
        #if os(Windows)
        ensureInitialized()
        let created = socket(family, type, 0)
        return created == SOCKET.max ? invalidHandle : handle(created)
        #else
        let fd = socket(family, type, 0)
        #if canImport(Darwin)
        if fd >= 0 {
            var one: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        #endif
        return fd
        #endif
    }

    public static func closeSocket(_ fd: Int32) {
        guard fd >= 0 else { return }
        #if os(Windows)
        _ = closesocket(socketHandle(fd))
        #else
        _ = close(fd)
        #endif
    }

    public static func shutdownReadWrite(_ fd: Int32) {
        guard fd >= 0 else { return }
        #if os(Windows)
        _ = shutdown(socketHandle(fd), windowsSD_BOTH)
        #else
        _ = shutdown(fd, Int32(SHUT_RDWR))
        #endif
    }

    /// 返回是否成功（与旧实现一致：调用方多数忽略失败）
    @discardableResult
    public static func setNonBlocking(_ fd: Int32) -> Bool {
        #if os(Windows)
        var mode: UInt32 = 1
        return ioctlsocket(socketHandle(fd), windowsFIONBIO, &mode) == 0
        #else
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else { return false }
        return fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0
        #endif
    }

    /// setNonBlocking 的反面：accept 得到的套接字在 Linux / Windows 上会继承监听套接字的非阻塞，逐条恢复成阻塞
    @discardableResult
    public static func setBlocking(_ fd: Int32) -> Bool {
        #if os(Windows)
        var mode: UInt32 = 0
        return ioctlsocket(socketHandle(fd), windowsFIONBIO, &mode) == 0
        #else
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else { return false }
        return fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) == 0
        #endif
    }

    /// 关闭这个套接字的 TCP ECN 发起（Darwin 的 `TCP_ENABLE_ECN` 写 0）。只有 Radio 探测用它（#545）：
    /// XNU 在本链路连接上会忽略 SYN-SENT 收到的第一个 RST，SYN 不带 ECE/CWR 就不进这个分支。
    /// 只动调用方给的这一个套接字，不碰 `net.inet.tcp.ecn` 这类全局配置；Windows 与 Linux 默认不发起
    /// ECN，没有也不需要这一项，返回 false。返回内核是否接受；不接受时调用方照常连接。
    @discardableResult
    public static func disableTCPECNInitiation(_ fd: Int32) -> Bool {
        #if os(macOS)
        var zero: Int32 = 0
        return setsockopt(fd, IPPROTO_TCP, TCP_ENABLE_ECN, &zero, socklen_t(MemoryLayout<Int32>.size)) == 0
        #else
        return false
        #endif
    }

    /// 等待套接字可读（监听套接字有连接待取，或已连接套接字有数据）。超时、被信号打断、出错都返回 false。
    /// 监听循环用它做有界等待：不依赖 shutdown 去唤醒阻塞的 accept——macOS 上唤不醒。
    public static func waitReadable(_ fd: Int32, timeoutMs: Int) -> Bool {
        let waitMs = max(1, timeoutMs)
        #if os(Windows)
        // POLLRDNORM = 0x0100（winsock2.h）；用 WSAPoll 而不是 select 的原因见 waitForConnectOnce
        var descriptor = WSAPOLLFD(fd: socketHandle(fd), events: Int16(0x0100), revents: 0)
        return WSAPoll(&descriptor, 1, Int32(waitMs)) > 0
        #elseif os(Linux)
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&descriptor, 1, Int32(waitMs)) > 0
        #else
        var readSet = fd_set()
        bzero(&readSet, MemoryLayout<fd_set>.size)
        __darwin_fd_set(fd, &readSet)
        var wait = timeval(tv_sec: .init(waitMs / 1000), tv_usec: .init((waitMs % 1000) * 1000))
        return select(fd + 1, &readSet, nil, nil, &wait) > 0
        #endif
    }

    /// 「可重绑但不共享」语义（三平台对齐；返回是否设置成功）：
    /// - Windows：SO_EXCLUSIVEADDRUSE。Winsock 的 SO_REUSEADDR 允许任意无特权进程强绑已被占用的端口，
    ///   之后该端口上所有套接字的行为不确定（微软文档《Using SO_REUSEADDR and SO_EXCLUSIVEADDRUSE》），
    ///   会把「DS 固定绑定 UDP 1150、被占即失败」变成静默串包；独占选项让冲突绑定返回 WSAEADDRINUSE/WSAEACCES，
    ///   且本套接字不会被他人用 SO_REUSEADDR 劫持。TIME_WAIT 不影响 Windows 重绑。
    /// - Linux：UDP 不设选项——UDP 没有 TIME_WAIT，而内核允许两个都设 SO_REUSEADDR 的 UDP 套接字重复绑定
    ///   同地址同端口（单播只投给其一），与 DS 的独占要求相反；TCP 监听口设 SO_REUSEADDR 以便跨 TIME_WAIT 重绑
    ///   （LISTEN 状态的套接字之间不会重复绑定）。
    /// - macOS：SO_REUSEADDR（BSD 语义：无 SO_REUSEPORT 不能重复绑定同地址同端口，独占要求天然满足）。
    @discardableResult
    public static func setReuseAddress(_ fd: Int32) -> Bool {
        #if os(Windows)
        var exclusive: Int32 = 1
        return setsockopt(socketHandle(fd), SOL_SOCKET, windowsSO_EXCLUSIVEADDRUSE, &exclusive,
                          Int32(MemoryLayout<Int32>.size)) == 0
        #elseif os(Linux)
        guard !isDatagramSocket(fd) else { return true }
        var reuse: Int32 = 1
        return setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0
        #else
        var reuse: Int32 = 1
        return setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0
        #endif
    }

    #if os(Linux)
    private static func isDatagramSocket(_ fd: Int32) -> Bool {
        var kind: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_TYPE, &kind, &length) == 0 else { return false }
        return kind == datagramSocketType
    }
    #endif

    /// 接收超时：POSIX 用 timeval，Windows 的 SO_RCVTIMEO 以毫秒 DWORD 计
    @discardableResult
    public static func setReceiveTimeout(_ fd: Int32, seconds: Int, microseconds: Int = 0) -> Bool {
        #if os(Windows)
        var milliseconds = windowsTimeoutMilliseconds(seconds: seconds, microseconds: microseconds)
        return setsockopt(socketHandle(fd), SOL_SOCKET, SO_RCVTIMEO, &milliseconds,
                          Int32(MemoryLayout<UInt32>.size)) == 0
        #else
        var tv = timeval(tv_sec: .init(seconds), tv_usec: .init(microseconds))
        return setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)) == 0
        #endif
    }

    /// Windows 的 SO_RCVTIMEO / SO_SNDTIMEO 以毫秒 DWORD 计，这里把 (秒, 微秒) 换算成它。
    /// 纯函数、三个平台都编得过，行为测试直接压它。规则：
    /// - 全 0 照 POSIX 的惯例表示不设超时；
    /// - 总时长为正时不足 1 毫秒按 1 毫秒算——向下取整成 0 等于把超时关掉；
    /// - 负数分量与正数分量先合起来算，合完不为正同样按 0；
    /// - 大到 UInt32 装不下就饱和到上限，换算过程不崩
    public static func windowsTimeoutMilliseconds(seconds: Int, microseconds: Int) -> UInt32 {
        // 先都换成微秒再相加；秒数那一项乘一百万可能溢出，溢出后真实值的正负跟秒数一致
        let (secondsMicros, secondsOverflow) = seconds.multipliedReportingOverflow(by: 1_000_000)
        if secondsOverflow { return seconds > 0 ? .max : 0 }
        let (totalMicros, sumOverflow) = secondsMicros.addingReportingOverflow(microseconds)
        if sumOverflow { return totalMicros < 0 ? .max : 0 }
        if totalMicros <= 0 { return 0 }
        let millis = totalMicros / 1000
        return millis > Int(UInt32.max) ? .max : UInt32(max(millis, 1))
    }

    /// 把 (秒, 微秒) 规范成 timeval 认的样子：非负的微秒里满一秒的部分进到秒上。
    /// 负数与溢出原样交回，让内核去拒绝——不把不合法的输入悄悄改写成别的时长。
    static func normalizedTimeout(seconds: Int, microseconds: Int) -> (seconds: Int, microseconds: Int) {
        guard microseconds >= 0 else { return (seconds, microseconds) }
        let (whole, overflow) = seconds.addingReportingOverflow(microseconds / 1_000_000)
        guard !overflow else { return (seconds, microseconds) }
        return (whole, microseconds % 1_000_000)
    }

    /// 发送超时：与 setReceiveTimeout 同一形态，阻塞 send 在套接字发送缓冲上等满这么久就返回失败
    ///（POSIX 报 EAGAIN/EWOULDBLOCK，可能先返回已写的一截；Windows 报 WSAETIMEDOUT）。
    /// 全 0 照样表示不设超时；非 0 时 Windows 以毫秒 DWORD 计，不足 1 毫秒按 1 毫秒算。
    /// 微秒不小于一秒的部分进位到秒上：timeval 的 tv_usec 必须小于一秒，原样塞进去 POSIX 会拒绝设置，
    /// 发送超时等于没设，阻塞的 send 就一直等下去。
    @discardableResult
    public static func setSendTimeout(_ fd: Int32, seconds: Int, microseconds: Int = 0) -> Bool {
        #if os(Windows)
        var milliseconds = windowsTimeoutMilliseconds(seconds: seconds, microseconds: microseconds)
        return setsockopt(socketHandle(fd), SOL_SOCKET, SO_SNDTIMEO, &milliseconds,
                          Int32(MemoryLayout<UInt32>.size)) == 0
        #else
        let normalized = normalizedTimeout(seconds: seconds, microseconds: microseconds)
        var tv = timeval(tv_sec: .init(normalized.seconds), tv_usec: .init(normalized.microseconds))
        return setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)) == 0
        #endif
    }

    /// 允许发送广播数据报（SO_BROADCAST）。不设它，向广播地址 sendto 会以 EACCES / WSAEACCES 失败。
    @discardableResult
    public static func setBroadcast(_ fd: Int32) -> Bool {
        var one: Int32 = 1
        #if os(Windows)
        return setsockopt(socketHandle(fd), SOL_SOCKET, SO_BROADCAST, &one, Int32(MemoryLayout<Int32>.size)) == 0
        #else
        return setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
        #endif
    }

    /// 关闭 Nagle 算法（TCP_NODELAY）：成对发出的小帧（「确认 + 快照」）不该被攒着等确认而延迟。
    @discardableResult
    public static func setNoDelay(_ fd: Int32) -> Bool {
        var one: Int32 = 1
        #if os(Windows)
        // TCP_NODELAY = 0x0001（mstcpip.h），按 SDK 头文件的值写字面量
        return setsockopt(socketHandle(fd), ipprotoTCP, 0x0001, &one, Int32(MemoryLayout<Int32>.size)) == 0
        #else
        return setsockopt(fd, ipprotoTCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
        #endif
    }

    /// SO_ERROR 读回并清除待处理错误；读取失败返回 nil
    public static func getSocketError(_ fd: Int32) -> Int32? {
        var value: Int32 = 0
        #if os(Windows)
        var length: Int32 = Int32(MemoryLayout<Int32>.size)
        guard getsockopt(socketHandle(fd), SOL_SOCKET, SO_ERROR, &value, &length) == 0 else { return nil }
        #else
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &value, &length) == 0 else { return nil }
        #endif
        return value
    }

    // MARK: 地址（纯 Swift，不经 inet_pton/inet_ntop/inet_addr）

    /// 数字 IPv4 字面量 → 主机字节序；文法同 inet_pton（允许前导零、拒绝 >255、必须 4 段）
    public static func parseIPv4(_ string: String) -> UInt32? {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let octet = UInt32(part), octet <= 255
            else { return nil }
            value = (value << 8) | octet
        }
        return value
    }

    /// 主机字节序 IPv4 → 点分十进制
    public static func ipv4AddressString(_ address: UInt32) -> String {
        "\((address >> 24) & 0xFF).\((address >> 16) & 0xFF).\((address >> 8) & 0xFF).\(address & 0xFF)"
    }

    /// 数字 IPv4 + 端口；非数字字面量返回 nil（不做域名解析）
    public static func address(_ host: String, port: UInt16) -> sockaddr_in? {
        guard let hostOrder = parseIPv4(host) else { return nil }
        var addr = sockaddr_in()
        addr.sin_family = Family(AF_INET)
        addr.sin_port = port.bigEndian
        withUnsafeMutableBytes(of: &addr.sin_addr) { $0.storeBytes(of: hostOrder.bigEndian, as: UInt32.self) }
        return addr
    }

    /// 0.0.0.0（任意本地地址）
    public static func anyAddress(port: UInt16) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_family = Family(AF_INET)
        addr.sin_port = port.bigEndian
        withUnsafeMutableBytes(of: &addr.sin_addr) { $0.storeBytes(of: UInt32(0), as: UInt32.self) }
        return addr
    }

    /// 127.0.0.1（网络序，不经 INADDR_LOOPBACK 常量：那是大端语义，小端机直接赋会变成 1.0.0.127）
    public static func loopbackAddress(port: UInt16) -> sockaddr_in {
        var addr = anyAddress(port: port)
        withUnsafeMutableBytes(of: &addr.sin_addr) { $0.storeBytes(of: UInt32(0x7F00_0001).bigEndian, as: UInt32.self) }
        return addr
    }

    /// 全零的 sockaddr_in（recvfrom 等需要预置出参的调用点使用）
    public static func emptyAddress() -> sockaddr_in { sockaddr_in() }

    public static func port(of addr: sockaddr_in) -> UInt16 {
        UInt16(bigEndian: addr.sin_port)
    }

    /// 本机字节序 IPv4（与 DirectInterface.Candidate.address 同一表示）
    public static func hostOrderAddress(of addr: inout sockaddr_in) -> UInt32 {
        withUnsafeBytes(of: &addr.sin_addr) { $0.load(as: UInt32.self) }.bigEndian
    }

    public static func ipString(of addr: inout sockaddr_in) -> String {
        ipv4AddressString(hostOrderAddress(of: &addr))
    }

    /// 主机名 → IPv4 点分字面量列表（AF_INET / SOCK_DGRAM；真的做名字解析，不限数字字面量）。
    /// 解析失败或没有 IPv4 结果返回空。可能先于任何套接字创建被调用，故先确保 Winsock 已初始化。
    /// Windows 用宽字符版 GetAddrInfoW / FreeAddrInfoW（ADDRINFOW）：ANSI 名字 getaddrinfoA 在 WinSDK 模块里
    /// 是宏别名、不导入（2026-11-24 实测 `cannot find 'getaddrinfoA' in scope`）；写法同 swift-corelibs-foundation 的 Host。
    public static func resolveIPv4Hosts(_ name: String) -> [String] {
        // Windows 的 GetAddrInfoW 把空名字当成「本机」（返回本机地址而不是失败）；mDNS 候选绝不能由空名字产生。
        guard !name.isEmpty else { return [] }
        ensureInitialized()
        var ips: [String] = []
        #if os(Windows)
        var hints = ADDRINFOW()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<ADDRINFOW>?
        let status = name.withCString(encodedAs: UTF16.self) { GetAddrInfoW($0, nil, &hints, &result) }
        guard status == 0, let first = result else { return [] }
        defer { FreeAddrInfoW(first) }
        var cursor: UnsafeMutablePointer<ADDRINFOW>? = first
        while let info = cursor {
            let entry = info.pointee
            if entry.ai_family == AF_INET, let raw = entry.ai_addr {
                ips.append(raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    ipString(of: &sin.pointee)
                })
            }
            cursor = entry.ai_next
        }
        #else
        var hints = addrinfo()
        hints.ai_family = .init(AF_INET)
        hints.ai_socktype = datagramSocketType
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(first) }
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            let entry = info.pointee
            if Int(entry.ai_family) == afINET, let raw = entry.ai_addr {
                ips.append(raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    ipString(of: &sin.pointee)
                })
            }
            cursor = entry.ai_next
        }
        #endif
        return ips
    }

    // MARK: 操作（返回值与 C 一致：结果码 / 字节数，负数表示失败）

    public static func bindSocket(_ fd: Int32, _ addr: inout sockaddr_in) -> Int32 {
        withConstSockAddr(&addr) { sa, len in
            #if os(Windows)
            return bind(socketHandle(fd), sa, len)
            #else
            return bind(fd, sa, len)
            #endif
        }
    }

    public static func listenSocket(_ fd: Int32, backlog: Int32) -> Int32 {
        #if os(Windows)
        return listen(socketHandle(fd), backlog)
        #else
        return listen(fd, backlog)
        #endif
    }

    /// 不关心对端地址的 accept；失败返回 -1
    public static func acceptSocket(_ fd: Int32) -> Int32 {
        #if os(Windows)
        let accepted = accept(socketHandle(fd), nil, nil)
        return accepted == SOCKET.max ? invalidHandle : handle(accepted)
        #else
        return accept(fd, nil, nil)
        #endif
    }

    public static func connectSocket(_ fd: Int32, _ addr: inout sockaddr_in) -> Int32 {
        withConstSockAddr(&addr) { sa, len in
            #if os(Windows)
            return connect(socketHandle(fd), sa, len)
            #else
            return connect(fd, sa, len)
            #endif
        }
    }

    /// getsockname 原始结果（族不过滤，调用方按需判断）；error 为 0 表示成功，否则为套接字错误码
    public static func localName(_ fd: Int32) -> (address: sockaddr_in, error: Int32) {
        var addr = sockaddr_in()
        var length = SocketLength(MemoryLayout<sockaddr_in>.size)
        let rc = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa -> Int32 in
                #if os(Windows)
                return getsockname(socketHandle(fd), sa, &length)
                #else
                return getsockname(fd, sa, &length)
                #endif
            }
        }
        #if os(Windows)
        if rc != 0 {
            let code = lastError
            // Winsock 对「未绑定」套接字的 getsockname 报 WSAEINVAL；POSIX 返回通配地址 0.0.0.0:0。
            // 本层只创建 AF_INET 套接字，这里的 WSAEINVAL 只可能是未绑定：按 POSIX 语义回通配地址，
            // 调用方（DirectInterface.bindAccepted）据此判「无匹配」而不是失败。
            if code == einval { return (anyAddress(port: 0), 0) }
            return (addr, code)
        }
        return (addr, 0)
        #else
        return (addr, rc == 0 ? 0 : lastError)
        #endif
    }

    /// getsockname；非 IPv4 套接字或读取失败返回 nil
    public static func localAddress(_ fd: Int32) -> sockaddr_in? {
        let named = localName(fd)
        guard named.error == 0, Int(named.address.sin_family) == AF_INET else { return nil }
        return named.address
    }

    /// 对端地址（已连接套接字的 getpeername）；未连接、非 IPv4 或读取失败返回 nil。
    /// 联机练习房间传输层与 NT4 客户端（握手后核验实际连上的对端）共用。
    public static func peerAddress(_ fd: Int32) -> sockaddr_in? {
        var addr = sockaddr_in()
        var length = SocketLength(MemoryLayout<sockaddr_in>.size)
        let rc = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa -> Int32 in
                #if os(Windows)
                return getpeername(socketHandle(fd), sa, &length)
                #else
                return getpeername(fd, sa, &length)
                #endif
            }
        }
        guard rc == 0, Int(addr.sin_family) == AF_INET else { return nil }
        return addr
    }

    public static func receive(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
        #if os(Windows)
        return Int(recv(socketHandle(fd), buffer.assumingMemoryBound(to: CChar.self), Int32(count), 0))
        #else
        return recv(fd, buffer, count, 0)
        #endif
    }

    public static func receiveFrom(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int,
                                   _ source: inout sockaddr_in) -> Int {
        var length = SocketLength(MemoryLayout<sockaddr_in>.size)
        return withUnsafeMutablePointer(to: &source) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                #if os(Windows)
                return Int(recvfrom(socketHandle(fd), buffer.assumingMemoryBound(to: CChar.self),
                                   Int32(count), 0, sa, &length))
                #else
                return recvfrom(fd, buffer, count, 0, sa, &length)
                #endif
            }
        }
    }

    /// 单次 send；Linux 带 MSG_NOSIGNAL（对端关闭不得以 SIGPIPE 杀死控制环进程）
    @discardableResult
    public static func sendData(_ fd: Int32, _ data: Data) -> Int {
        guard !data.isEmpty else { return 0 }
        return data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return sendBytes(fd, base, raw.count)
        }
    }

    /// 全部发完才返回 true（半包续写；失败即 false，与旧 WebUIServer.send 一致）
    public static func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        sendAllReportingError(fd, data) == nil
    }

    /// 与 sendAll 同一套写法，另外带回失败的 errno：nil = 全部发完，非 nil = 写失败 / 短写后续写不出 /
    /// 发送超时到期（见 setSendTimeout）。errno 在 send 返回之后立刻取，调用方不必再猜 lastError 是谁留下的
    public static func sendAllReportingError(_ fd: Int32, _ data: Data) -> Int32? {
        guard !data.isEmpty else { return nil }
        return data.withUnsafeBytes { raw -> Int32? in
            guard let base = raw.baseAddress else { return einval }
            var sent = 0
            while sent < raw.count {
                let n = sendBytes(fd, base.advanced(by: sent), raw.count - sent)
                if n > 0 { sent += n; continue }
                return lastError
            }
            return nil
        }
    }

    public static func sendDatagram(_ fd: Int32, _ data: Data, _ destination: inout sockaddr_in) -> Int {
        guard !data.isEmpty else { return 0 }
        return data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return withConstSockAddr(&destination) { sa, len -> Int in
                #if os(Windows)
                return Int(sendto(socketHandle(fd), base.assumingMemoryBound(to: CChar.self),
                                 Int32(raw.count), 0, sa, len))
                #else
                return sendto(fd, base, raw.count, sendFlags, sa, len)
                #endif
            }
        }
    }

    /// 非阻塞 connect 的有界等待（deadline 毫秒）。ready 之后由调用方读 SO_ERROR 分类。
    public enum ConnectWait: Equatable, Sendable {
        case ready
        case timedOut
        case failed(Int32)
    }

    public static func waitForConnect(_ fd: Int32, timeoutMs: Int) -> ConnectWait {
        let deadlineMs = max(1, timeoutMs)
        let start = DispatchTime.now().uptimeNanoseconds
        while true {
            let spentMs = Int(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            let remainingMs = deadlineMs - spentMs
            if remainingMs <= 0 { return .timedOut }
            switch waitForConnectOnce(fd, remainingMs: remainingMs) {
            case .ready: return .ready
            case .interrupted: continue
            case .timeout: return .timedOut
            case .failed(let code): return .failed(code)
            }
        }
    }

    private enum OnceOutcome {
        case ready, interrupted, timeout
        case failed(Int32)
    }

    private static func waitForConnectOnce(_ fd: Int32, remainingMs: Int) -> OnceOutcome {
        #if os(Windows)
        // Winsock 的 select 在 windows-2025-vs2026 镜像上对非阻塞 connect 的完成/失败从不置位
        //（2026-11-24 实测：6×300ms 均返回 0），WSAPoll 则立即报出 POLLERR|POLLHUP|POLLOUT（revents=0x13）。
        // 失败时 POLLOUT 也会置位，必须先看错误位；这种失败也不保证反映在 SO_ERROR（实测恒为 0）。
        // 常量按 winsock2.h 写字面量：POLLOUT = POLLWRNORM = 0x0010，POLLERR = 0x0001，POLLHUP = 0x0002。
        var descriptor = WSAPOLLFD(fd: socketHandle(fd), events: Int16(0x0010), revents: 0)
        let rc = WSAPoll(&descriptor, 1, Int32(remainingMs))
        if rc < 0 {
            let e = lastError
            return e == eintr ? .interrupted : .failed(e)
        }
        guard rc > 0 else { return .timeout }
        if (descriptor.revents & Int16(0x0003)) != 0 {
            if let code = getSocketError(fd), code != 0 { return .failed(code) }
            // 没有错误码的快速失败：连接尝试被对端明确拒绝（回环 / 局域网的 RST 形态）
            return .failed(econnrefused)
        }
        return .ready
        #elseif os(Linux)
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let rc = poll(&descriptor, 1, Int32(remainingMs))
        if rc > 0 { return .ready }
        if rc < 0 {
            let e = lastError
            return e == eintr ? .interrupted : .failed(e)
        }
        return .timeout
        #else
        // macOS 的 OM5P 实网 RST 下 poll(POLLOUT) 可能不醒；select 的写/异常集合能可靠返回。
        var writeSet = fd_set()
        var errorSet = fd_set()
        bzero(&writeSet, MemoryLayout<fd_set>.size)
        bzero(&errorSet, MemoryLayout<fd_set>.size)
        __darwin_fd_set(fd, &writeSet)
        __darwin_fd_set(fd, &errorSet)
        var wait = timeval(tv_sec: .init(remainingMs / 1000), tv_usec: .init((remainingMs % 1000) * 1000))
        let rc = select(fd + 1, nil, &writeSet, &errorSet, &wait)
        if rc > 0 { return .ready }
        if rc < 0 {
            let e = lastError
            return e == eintr ? .interrupted : .failed(e)
        }
        return .timeout
        #endif
    }

    // MARK: 接口

    #if os(Windows)
    /// Windows 无 getifaddrs/if_nametoindex 的可移植等价物（需 iphlpapi 的 GetAdaptersAddresses），
    /// 且直连绑定特性只针对 macOS 的 Clash TUN 场景；此处不实现，DS 按系统路由发送。
    public static let supportsInterfaceBinding = false
    public static let loopbackInterfaceName = "Loopback Pseudo-Interface 1"
    #elseif os(Linux)
    public static let supportsInterfaceBinding = true
    public static let loopbackInterfaceName = "lo"
    #else
    public static let supportsInterfaceBinding = true
    public static let loopbackInterfaceName = "lo0"
    #endif

    /// 接口名 → 内核接口索引；不存在返回 0
    public static func interfaceIndex(named name: String) -> UInt32 {
        #if os(Windows)
        return 0
        #else
        return name.withCString { if_nametoindex($0) }
        #endif
    }

    /// 把出站 IPv4 套接字钉到接口索引（0 = 清除绑定）。返回 0 为成功，否则为套接字错误码。
    /// Darwin 用 IP_BOUND_IF；Linux 用 SO_BINDTOIFINDEX（内核 ≥ 5.12，无需特权）；
    /// Windows 不支持（返回 EOPNOTSUPP，调用方应按系统路由处理）。
    /// Linux 上非特权进程只能钉，不能换也不能解（都报 EPERM）：用过一次，这个套接字就收不到别的网卡上来的包了。
    /// 钉一下马上要恢复的场合用 setEgressInterfaceIndex。
    public static func setBoundInterfaceIndex(_ fd: Int32, _ index: UInt32) -> Int32 {
        #if os(Windows)
        return eopnotsupp
        #elseif os(Linux)
        var value = Int32(bitPattern: index)
        return setsockopt(fd, SOL_SOCKET, linuxSO_BINDTOIFINDEX, &value,
                          socklen_t(MemoryLayout<Int32>.size)) == 0 ? 0 : errno
        #else
        var value = index
        return setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &value,
                          socklen_t(MemoryLayout<UInt32>.size)) == 0 ? 0 : errno
        #endif
    }

    /// 回读套接字当前钉住的接口索引；未绑定或读取失败返回 nil
    public static func boundInterfaceIndex(_ fd: Int32) -> UInt32? {
        guard fd >= 0, supportsInterfaceBinding else { return nil }
        // 三个平台各有一个编译分支：Windows 不能落进 Darwin 分支（IP_BOUND_IF 与 POSIX 句柄类型在那里都不存在）
        #if os(Windows)
        return nil
        #elseif os(Linux)
        var value: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, linuxSO_BINDTOIFINDEX, &value, &length) == 0 else { return nil }
        return value == 0 ? nil : UInt32(bitPattern: value)
        #else
        var value: UInt32 = 0
        var length = socklen_t(MemoryLayout<UInt32>.size)
        guard getsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &value, &length) == 0 else { return nil }
        return value == 0 ? nil : value
        #endif
    }

    /// 给「钉一下、马上恢复」的场合用的出站接口绑定（0 = 解除）。返回 0 为成功，否则为套接字错误码。
    /// 与 setBoundInterfaceIndex 的分别在 Linux：IP_UNICAST_IF 非特权进程也能钉、能换、能解，
    /// 定向广播同样只从这块网卡出去，而且不滤收包（2026-12-07 在 Linux 7.0 内核上实测）。
    /// 已经用 setBoundInterfaceIndex 绑过的套接字上，Linux 只接受解除，设成别的索引报 EINVAL。
    /// Darwin 上就是 IP_BOUND_IF，设与解除都不受限；Windows 不支持（返回 EOPNOTSUPP）。
    public static func setEgressInterfaceIndex(_ fd: Int32, _ index: UInt32) -> Int32 {
        #if os(Windows)
        return eopnotsupp
        #elseif os(Linux)
        // 这个值按网络字节序给，内核收到后再转回主机字节序
        var value = UInt32(index).bigEndian
        return setsockopt(fd, ipprotoIP, linuxIPUnicastIf, &value, socklen_t(MemoryLayout<UInt32>.size)) == 0 ? 0 : errno
        #else
        return setBoundInterfaceIndex(fd, index)
        #endif
    }

    /// 回读 setEgressInterfaceIndex 当前钉住的接口索引；未钉或读取失败返回 nil
    public static func egressInterfaceIndex(_ fd: Int32) -> UInt32? {
        guard fd >= 0, supportsInterfaceBinding else { return nil }
        // 三个平台各有一个编译分支：Windows 不能落进 Darwin 分支（IP_BOUND_IF 与 POSIX 句柄类型在那里都不存在）
        #if os(Windows)
        return nil
        #elseif os(Linux)
        var value: UInt32 = 0
        var length = socklen_t(MemoryLayout<UInt32>.size)
        guard getsockopt(fd, ipprotoIP, linuxIPUnicastIf, &value, &length) == 0 else { return nil }
        let index = UInt32(bigEndian: value)
        return index == 0 ? nil : index
        #else
        return boundInterfaceIndex(fd)
        #endif
    }

    /// 非套接字 fd（用于 getsockname 失败分类测试）
    public static func openNullDevice() -> Int32 {
        #if os(Windows)
        // _open 是可变参数的 C 函数，Swift 不导入；_sopen_s 是它的定参版（swift-tools-support-core 同此用法）。
        // 标志位按 UCRT 头文件的值写字面量：_O_RDONLY = 0x0000（fcntl.h）、_SH_DENYNO = 0x80（share.h）。
        var fd: Int32 = -1
        return _sopen_s(&fd, "NUL", 0x0000, 0x80, 0) == 0 ? fd : invalidHandle
        #else
        return open("/dev/null", O_RDONLY)
        #endif
    }

    public static func closeFileHandle(_ fd: Int32) {
        #if os(Windows)
        _ = _close(fd)
        #else
        _ = close(fd)
        #endif
    }

    // MARK: 非阻塞流式套接字的有界读写（NT4 客户端与本机 IPC 用；套接字须先 setNonBlocking）
    //
    // SO_RCVTIMEO 只约束单次 recv，对端每 0.9 秒滴一个字节就能把一次读取无限拖长。这里的超时是
    // 整次操作的上限：先非阻塞地试，没数据就按剩余时间等，到点即返回。

    /// 等待套接字可写。超时、被信号打断、出错都返回 false。
    public static func waitWritable(_ fd: Int32, timeoutMs: Int) -> Bool {
        let waitMs = max(1, timeoutMs)
        #if os(Windows)
        // POLLOUT = POLLWRNORM = 0x0010（winsock2.h）；用 WSAPoll 的原因见 waitForConnectOnce
        var descriptor = WSAPOLLFD(fd: socketHandle(fd), events: Int16(0x0010), revents: 0)
        return WSAPoll(&descriptor, 1, Int32(waitMs)) > 0
        #else
        // 可写就绪在 macOS 上用 poll 没有问题（connect 的 RST 检测才需要 select），且不受 select 的 FD_SETSIZE 限制
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        return poll(&descriptor, 1, Int32(waitMs)) > 0
        #endif
    }

    /// 一次有界读取：>0 读到的字节数；0 对端有序关闭；-1 到时间仍无数据；-2 硬错误。
    public static func receiveWithin(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, timeoutMs: Int) -> Int {
        let deadlineMs = max(1, timeoutMs)
        let start = DispatchTime.now().uptimeNanoseconds
        while true {
            let got = receive(fd, buffer, count)
            if got > 0 { return got }
            if got == 0 { return 0 }
            let code = lastError
            guard wouldBlock(code) else { return -2 }
            let remainingMs = deadlineMs - Self.elapsedMilliseconds(since: start)
            if remainingMs <= 0 { return -1 }
            _ = waitReadable(fd, timeoutMs: remainingMs)
        }
    }

    /// 有界发送：全部发完才返回 true，到时间或出错返回 false。
    public static func sendWithin(_ fd: Int32, _ data: Data, timeoutMs: Int) -> Bool {
        guard !data.isEmpty else { return true }
        let deadlineMs = max(1, timeoutMs)
        let start = DispatchTime.now().uptimeNanoseconds
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < raw.count {
                let wrote = sendBytes(fd, base.advanced(by: sent), raw.count - sent)
                if wrote > 0 { sent += wrote; continue }
                if wrote == 0 { return false }
                let code = lastError
                guard wouldBlock(code) || code == eintr else { return false }
                let remainingMs = deadlineMs - Self.elapsedMilliseconds(since: start)
                if remainingMs <= 0 { return false }
                _ = waitWritable(fd, timeoutMs: remainingMs)
            }
            return true
        }
    }

    private static func elapsedMilliseconds(since start: UInt64) -> Int {
        Int(Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000)
    }

    // MARK: 随机字节

    /// 密码学安全的随机字节。WebSocket 掩码密钥与 IPC 会话令牌都用它；系统随机源不可用时返回 nil，
    /// 调用方必须当作失败处理，不得退回可预测的伪随机。
    public static func secureRandomBytes(_ count: Int) -> [UInt8]? {
        guard count > 0, count <= 1 << 20 else { return nil }
        var bytes = [UInt8](repeating: 0, count: count)
        #if os(Windows)
        // BCryptGenRandom：系统 CSPRNG（bcrypt.dll）。带 BCRYPT_USE_SYSTEM_PREFERRED_RNG（0x2）时算法句柄必须是空的，
        // 用的是系统首选的随机数生成器；句柄为空却不带这个标志，文档给的句柄要求不满足，拿到的是 STATUS_INVALID_HANDLE。
        let status = bytes.withUnsafeMutableBytes { raw -> Int32 in
            BCryptGenRandom(nil, raw.bindMemory(to: UInt8.self).baseAddress, ULONG(count), ULONG(0x0000_0002))
        }
        return status == 0 ? bytes : nil
        #else
        // /dev/urandom：Darwin 与 Linux 都有。读不满或读不到返回 nil。
        guard let source = FileHandle(forReadingAtPath: "/dev/urandom") else { return nil }
        defer { try? source.close() }
        var filled = 0
        while filled < count {
            guard let piece = try? source.read(upToCount: count - filled), !piece.isEmpty else { return nil }
            bytes.replaceSubrange(filled..<(filled + piece.count), with: piece)
            filled += piece.count
        }
        return bytes
        #endif
    }

    // MARK: Unix Domain Socket（本机 IPC，Darwin / Linux）

    #if !os(Windows)
    /// 本机 IPC 的套接字层。目录权限、清理旧路径这类文件逻辑在 AILocalTransport 里，经 FileManager 完成。
    public enum LocalSocket {
        /// sun_path 的容量（macOS 104、Linux 108），含结尾的 0
        public static var pathCapacity: Int { MemoryLayout.size(ofValue: sockaddr_un().sun_path) }

        public static func streamSocket() -> Int32 {
            makeSocket(type: streamSocketType, family: AF_UNIX)
        }

        /// 路径必须是裸字节长度小于容量的非空 UTF-8，不含 NUL。
        public static func address(path: String) -> sockaddr_un? {
            let bytes = Array(path.utf8)
            guard !bytes.isEmpty, bytes.count < pathCapacity, !bytes.contains(0) else { return nil }
            var addr = sockaddr_un()
            addr.sun_family = Family(AF_UNIX)
            withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
                for (index, byte) in bytes.enumerated() { buffer[index] = byte }
                buffer[bytes.count] = 0
            }
            return addr
        }

        public static func bindSocket(_ fd: Int32, localAddress addr: inout sockaddr_un) -> Int32 {
            withConstSockAddr(&addr) { sa, len in bind(fd, sa, len) }
        }

        public static func connectSocket(_ fd: Int32, localAddress addr: inout sockaddr_un) -> Int32 {
            withConstSockAddr(&addr) { sa, len in connect(fd, sa, len) }
        }

        /// 已连接对端的套接字路径（getpeername）。客户端用它确认自己连上的就是拨号的那个端点。
        public static func peerPath(_ fd: Int32) -> String? {
            var addr = sockaddr_un()
            var length = socklen_t(MemoryLayout<sockaddr_un>.size)
            let rc = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &length) }
            }
            guard rc == 0, Int(addr.sun_family) == AF_UNIX else { return nil }
            return withUnsafeBytes(of: addr.sun_path) { raw -> String? in
                let bytes = [UInt8](raw)
                guard let end = bytes.firstIndex(of: 0) else { return nil }
                return String(decoding: bytes[0..<end], as: UTF8.self)
            }
        }

        public static var currentUserID: UInt32 { geteuid() }

        // 端点文件的系统调用。是否可信的判断在 AILocalTransport，这里只报事实、不改动别的东西。

        public enum FileKind: Sendable, Equatable {
            case regular
            case socket
            case directory
            case symbolicLink
            case other
        }

        public struct FileStatus: Sendable, Equatable {
            public let kind: FileKind
            public let ownerID: UInt32
            /// 低 12 位权限
            public let permissionBits: UInt16
        }

        /// lstat，不跟随符号链接。路径不存在或读不到返回 nil。
        public static func status(of path: String) -> FileStatus? {
            path.withCString { pointer -> FileStatus? in
                var info = stat()
                guard lstat(pointer, &info) == 0 else { return nil }
                // st_mode 的高 4 位是类型：S_IFSOCK 0140000、S_IFDIR 0040000、S_IFLNK 0120000、S_IFREG 0100000
                let mode = UInt32(truncatingIfNeeded: info.st_mode)
                let kind: FileKind
                switch mode & 0o170_000 {
                case 0o140_000: kind = .socket
                case 0o040_000: kind = .directory
                case 0o120_000: kind = .symbolicLink
                case 0o100_000: kind = .regular
                default: kind = .other
                }
                return FileStatus(kind: kind, ownerID: UInt32(info.st_uid),
                                  permissionBits: UInt16(truncatingIfNeeded: mode & 0o7777))
            }
        }

        /// 建目录，权限 0700。已存在时不改动它（EEXIST 由调用方处理）。
        public static func makePrivateDirectory(_ path: String) -> Int32 {
            path.withCString { mkdir($0, 0o700) }
        }

        /// 改权限位。mode_t 在 Darwin 上是 16 位、在 Linux 上是 32 位，这里显式转一次。
        public static func setPermissions(_ path: String, bits: UInt16) -> Bool {
            path.withCString { chmod($0, mode_t(bits)) == 0 }
        }

        /// unlink。目录删不掉；符号链接删的是链接本身。
        public static func remove(_ path: String) -> Bool {
            path.withCString { unlink($0) == 0 }
        }

        /// 接受一条连接。得到的描述符非阻塞，且不会被子进程继承（close-on-exec）。
        /// fd 为 -1 时 retry 表示只是没有连接可取或被打断，可以继续等；否则 error 是错误码。
        public static func acceptClient(_ listener: Int32) -> (fd: Int32, retry: Bool, error: Int32) {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else {
                let code = lastError
                return (-1, code == EINTR || code == ECONNABORTED, code)
            }
            if fcntl(fd, F_SETFD, FD_CLOEXEC) != 0 || !setNonBlocking(fd) {
                let code = lastError
                closeSocket(fd)
                return (-1, false, code)
            }
            return (fd, false, 0)
        }

        /// 已连接对端的用户 ID：Linux 读 SO_PEERCRED，Darwin 读 LOCAL_PEERCRED。系统不给返回 nil。
        /// 按稳定的 ABI 字节布局读，不依赖结构体能否导入；读到的版本号或长度不对也返回 nil。
        public static func peerUserID(_ fd: Int32) -> UInt32? {
            var buffer = [UInt8](repeating: 0, count: 76)
            var length = SocketLength(buffer.count)
            #if os(Linux)
            // struct ucred { pid_t pid; uid_t uid; gid_t gid; }；SOL_SOCKET = 1，SO_PEERCRED = 17
            let rc = buffer.withUnsafeMutableBytes { getsockopt(fd, 1, 17, $0.baseAddress, &length) }
            guard rc == 0, length >= 12 else { return nil }
            #else
            // struct xucred { u_int cr_version; uid_t cr_uid; short cr_ngroups; gid_t cr_groups[16]; }
            // 层级 SOL_LOCAL = 0，LOCAL_PEERCRED = 0x001；cr_version 必须是 XUCRED_VERSION(0)
            let rc = buffer.withUnsafeMutableBytes { getsockopt(fd, 0, 1, $0.baseAddress, &length) }
            guard rc == 0, length >= 8, buffer[0] == 0, buffer[1] == 0, buffer[2] == 0, buffer[3] == 0 else { return nil }
            #endif
            return UInt32(buffer[4]) | UInt32(buffer[5]) << 8 | UInt32(buffer[6]) << 16 | UInt32(buffer[7]) << 24
        }
    }
    #endif

    // MARK: 命名管道与私有文件（本机 IPC，Windows）

    /// 命名管道与私有文件的安全描述符的字节布局。纯 Swift、三平台都编得出，测试可以直接解析生成的字节。
    ///
    /// 生成的是自相对（self-relative）的 SECURITY_DESCRIPTOR_RELATIVE，修订 1。这个头在 32 位与 64 位 Windows 上
    /// 都是定长的 20 字节，四个字段都是 32 位偏移而不是指针（winnt.h）：
    ///   偏移 0   UCHAR Revision = 1；1 Sbz1 = 0；2 USHORT Control = SE_DACL_PRESENT | SE_SELF_RELATIVE (0x8004)
    ///   偏移 4/8/12/16  Owner / Group / Sacl / Dacl 各自的偏移。前三项是 0（所有者取自创建者令牌的默认所有者），Dacl = 20
    ///   偏移 20  ACL 头（8 字节，DWORD 对齐）：AclRevision 2、AclSize、AceCount 1
    ///   偏移 28  一条 ACCESS_ALLOWED_ACE（DWORD 对齐）：AceType 0、AceFlags 0、AceSize、Mask = GENERIC_ALL，偏移 36 起是 SID
    /// 只有给定的 SID（当前登录用户）被授权；SYSTEM、Administrators、其他用户都不在其中。
    ///
    /// 这里写错过一次，值得记下：绝对形式的 SECURITY_DESCRIPTOR 在 64 位上是 40 字节的头（指针字段在 8/16/24/32）。
    /// 带上 SE_SELF_RELATIVE 之后字段是偏移，头只有 20 字节，Dacl 写在偏移 16。照 64 位绝对布局把偏移写到 32，
    /// 偏移 16 上留的就是 0；配上 SE_DACL_PRESENT，这是 NULL DACL——不是「谁都不能访问」，而是「所有人完全访问」，
    /// CreateNamedPipeW 照样接受。所以手工拼的布局要经 Win32 自己的解析器核验（LocalPipe 的 audit 与 auditDacl），
    /// 不能只对手工解析的字节。
    public enum LocalPipeSecurity {
        static let daclOffset = 20

        /// 给一个 SID 生成「只许它访问」的描述符。SID 不合法返回 nil。
        ///
        /// protectFromInheritance 带上 SE_DACL_PROTECTED：用在文件上时，父目录里可继承的条目不会并进来，
        /// 放在哪个目录里都只有这个 SID 读得到。命名管道不继承，不需要。
        public static func descriptor(allowingOnly sid: [UInt8], protectFromInheritance: Bool = false) -> [UInt8]? {
            guard sid.count >= 8, sid.count <= 68, sid[0] == 1,          // Revision 1，子权限数最多 15
                  8 + Int(sid[1]) * 4 == sid.count else { return nil }
            let aceSize = 8 + sid.count
            let aclSize = 8 + aceSize
            var out = [UInt8](repeating: 0, count: daclOffset + aclSize)
            out[0] = 1
            // SE_DACL_PRESENT | SE_SELF_RELATIVE，按 16 位整体写：SE_DACL_PROTECTED 是 0x1000，在高位字节上
            store16(&out, 2, UInt16(0x8000 | 0x0004 | (protectFromInheritance ? 0x1000 : 0)))
            store32(&out, 16, UInt32(daclOffset))
            out[daclOffset] = 2
            store16(&out, daclOffset + 2, UInt16(aclSize))
            store16(&out, daclOffset + 4, 1)
            out[daclOffset + 8] = 0x00
            store16(&out, daclOffset + 10, UInt16(aceSize))
            store32(&out, daclOffset + 12, 0x1000_0000)                  // GENERIC_ALL
            for (index, byte) in sid.enumerated() { out[daclOffset + 16 + index] = byte }
            return out
        }

        private static func store16(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt16) {
            bytes[offset] = UInt8(value & 0xFF)
            bytes[offset + 1] = UInt8(value >> 8)
        }

        private static func store32(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt32) {
            for index in 0..<4 { bytes[offset + index] = UInt8((value >> (8 * UInt32(index))) & 0xFF) }
        }
    }

    /// 客户端打开命名管道失败时，Win32 错误码的数值与分类。纯 Swift、三平台都编得出，测试在任何平台上都能核对。
    ///
    /// 数值取自 winerror.h。这里记错过一次：把 ERROR_PIPE_BUSY 当成 233，而 233 是 ERROR_PIPE_NOT_CONNECTED。
    /// 结果客户端碰上「所有实例都忙」时不重试，直接报系统错误，偶发连不上正在接别的连接的宿主。
    public enum LocalPipeOpenError {
        /// ERROR_FILE_NOT_FOUND：这个名字上没有管道
        public static let fileNotFound: UInt32 = 2
        /// ERROR_ACCESS_DENIED
        public static let accessDenied: UInt32 = 5
        /// ERROR_PIPE_BUSY：所有管道实例都忙
        public static let pipeBusy: UInt32 = 231
        /// ERROR_NO_DATA：管道正在关闭
        public static let noData: UInt32 = 232
        /// ERROR_PIPE_NOT_CONNECTED：另一端已经没有进程
        public static let pipeNotConnected: UInt32 = 233

        /// 等满宽限还是这个错误时的归类。
        public enum Outcome: Equatable, Sendable {
            /// 名字始终没出现：宿主没在跑
            case hostNotRunning
            /// 宿主在，但它的实例始终腾不出来
            case refused
            /// 其余
            case system
        }

        /// 等一小会儿再试就可能成功的错误：实例都忙、管道正在关闭或刚断开、名字还没出现、访问暂时被拒。
        public static func isTransient(_ error: UInt32) -> Bool {
            error == pipeBusy || error == noData || error == pipeNotConnected
                || error == fileNotFound || error == accessDenied
        }

        public static func outcome(afterRetries error: UInt32) -> Outcome {
            if error == fileNotFound { return .hostNotRunning }
            if error == pipeBusy || error == noData || error == pipeNotConnected { return .refused }
            return .system
        }
    }

    #if os(Windows)
    /// 本机 IPC 的命名管道层。常量按 SDK 头文件写字面量，理由同文件开头。
    public enum LocalPipe {
        public typealias PipeHandle = UnsafeMutableRawPointer?

        public enum AcceptOutcome {
            case connected
            case stopped
            /// 客户端在这个实例建好之后连上又断开了：这一轮没有连接可接，实例已复位，下一轮接着等
            case vanished
            case failed(DWORD)
        }

        // CreateNamedPipeW
        private static let pipeAccessDuplex: DWORD = 0x0000_0003
        private static let fileFlagOverlapped: DWORD = 0x4000_0000
        /// 名字已被别的进程占用时创建失败（防抢占同一个管道名）
        private static let fileFlagFirstPipeInstance: DWORD = 0x0008_0000
        /// PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT 都是 0；PIPE_REJECT_REMOTE_CLIENTS = 0x00000008
        private static let pipeRejectRemoteClients: DWORD = 0x0000_0008
        private static let pipeUnlimitedInstances: DWORD = 255
        // CreateFileW
        private static let genericRead: DWORD = 0x8000_0000
        private static let genericWrite: DWORD = 0x4000_0000
        private static let openExisting: DWORD = 3
        /// 客户端的 SQOS：只许服务端识别身份，不许冒充（SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION）
        private static let clientSecurityFlags: DWORD = 0x0011_0000
        // 等待
        private static let waitObject0: DWORD = 0
        private static let waitTimeout: DWORD = 258
        private static let infinite: DWORD = 0xFFFF_FFFF
        // Win32 错误。打开管道时那几个的数值与分类在 LocalPipeOpenError（三平台都编得出，测试能核对）
        private static let errorIOPending: DWORD = 997
        private static let errorPipeConnected: DWORD = 535
        private static let errorBrokenPipe: DWORD = 109
        private static let errorNoData: DWORD = 232
        private static let errorPipeNotConnected: DWORD = 233
        private static let errorAccessDenied: DWORD = LocalPipeOpenError.accessDenied
        // NTSTATUS（落在 OVERLAPPED.Internal 里；这个字段是 ULONG_PTR，SDK 里导入成 UInt64）
        private static let statusEndOfFile: UInt64 = 0xC000_00FF
        private static let statusPipeBroken: UInt64 = 0xC000_014B

        static func isInvalid(_ handle: PipeHandle) -> Bool {
            guard let handle else { return true }
            // INVALID_HANDLE_VALUE 是所有位全 1 的句柄；按位型判断，不依赖那个带转换的宏能否导入
            return UInt(bitPattern: handle) == UInt.max
        }

        /// 当前进程令牌里登录用户的 SID（原始字节）。
        public static func currentUserSID() -> [UInt8]? {
            var raw: PipeHandle = nil
            guard OpenProcessToken(GetCurrentProcess(), DWORD(0x0008) /* TOKEN_QUERY */, &raw),
                  let token = raw else { return nil }
            defer { CloseHandle(token) }
            var length: DWORD = 0
            _ = GetTokenInformation(token, TokenUser, nil, 0, &length)
            guard Int(length) >= MemoryLayout<TOKEN_USER>.size, length <= 4096 else { return nil }
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(length), alignment: MemoryLayout<TOKEN_USER>.alignment)
            defer { buffer.deallocate() }
            var returned: DWORD = 0
            guard GetTokenInformation(token, TokenUser, buffer, length, &returned) else { return nil }
            let sid = buffer.load(as: TOKEN_USER.self).User.Sid
            guard let sid else { return nil }
            // SID 按字节读：对 UnsafeMutablePointer<SID> 调 advanced(by: 1) 前进的是一整个结构体，不是一个字节
            let header = UnsafeRawBufferPointer(start: sid, count: 8)
            let revision = header[0]
            let subAuthorities = header[1]
            let size = 8 + Int(subAuthorities) * 4
            // SID 的数据跟在 TOKEN_USER 结构体后面；按它在这块缓冲里的实际偏移核对边界
            let offset = Int(bitPattern: sid) - Int(bitPattern: buffer)
            guard revision == 1, subAuthorities <= 15, offset >= 0, size <= Int(length) - offset else { return nil }
            return Array(UnsafeRawBufferPointer(start: sid, count: size))
        }

        /// 创建一个服务端管道实例，访问只许当前登录用户。
        /// firstInstance 为真时带 FILE_FLAG_FIRST_PIPE_INSTANCE：这个名字上已经有实例就失败。
        public static func createInstance(name: String, firstInstance: Bool) -> (handle: PipeHandle, error: DWORD) {
            guard let sid = currentUserSID(), let descriptor = LocalPipeSecurity.descriptor(allowingOnly: sid) else {
                return (nil, errorAccessDenied)
            }
            var openMode: DWORD = pipeAccessDuplex | fileFlagOverlapped
            if firstInstance { openMode |= fileFlagFirstPipeInstance }
            return descriptor.withUnsafeBufferPointer { raw -> (PipeHandle, DWORD) in
                // bInheritHandle 保持零值：子进程继承不到这条管道
                var attributes = SECURITY_ATTRIBUTES()
                attributes.nLength = DWORD(MemoryLayout<SECURITY_ATTRIBUTES>.size)
                attributes.lpSecurityDescriptor = UnsafeMutableRawPointer(mutating: raw.baseAddress)
                let created: PipeHandle = name.withCString(encodedAs: UTF16.self) { wide in
                    CreateNamedPipeW(wide, openMode, pipeRejectRemoteClients, pipeUnlimitedInstances,
                                     65_536, 65_536, 1_000, &attributes)
                }
                if isInvalid(created) { return (nil, GetLastError()) }
                return (created, 0)
            }
        }

        /// 等客户端连上这个实例。isStopping 变真时取消等待并返回 .stopped。
        public static func waitForConnection(_ listener: PipeHandle, isStopping: () -> Bool) -> AcceptOutcome {
            guard let event = CreateEventW(nil, true, false, nil) else { return .failed(DWORD(8)) }
            defer { CloseHandle(event) }
            var overlapped = OVERLAPPED()
            overlapped.hEvent = event
            if ConnectNamedPipe(listener, &overlapped) { return .connected }
            let pending = GetLastError()
            // 客户端在 CreateNamedPipe 与 ConnectNamedPipe 之间就连上了
            if pending == errorPipeConnected { return .connected }
            // 连上了又已经断开：不是监听器坏了。不断开复位的话这个实例再也接不了连接
            if pending == errorNoData {
                disconnect(listener)
                return .vanished
            }
            guard pending == errorIOPending else { return .failed(pending) }
            while true {
                let wait = WaitForSingleObject(event, 100)
                if wait == waitObject0 {
                    if isStopping() { return .stopped }
                    let status = overlapped.Internal
                    return status == 0 ? .connected : .failed(DWORD(truncatingIfNeeded: status))
                }
                if wait != waitTimeout { return .failed(GetLastError()) }
                if isStopping() {
                    // 取消这次 ConnectNamedPipe 并等它真正结束，OVERLAPPED 与事件才能安全释放
                    CancelIoEx(listener, &overlapped)
                    _ = WaitForSingleObject(event, infinite)
                    return .stopped
                }
            }
        }

        /// 客户端打开一条命名管道。宿主没在跑（管道不存在）或所有实例忙时在超时内重试。
        public static func openClient(name: String, timeoutMs: Int) -> (handle: PipeHandle, error: DWORD) {
            let deadline = Date().addingTimeInterval(Double(max(0, timeoutMs)) / 1000)
            while true {
                let opened: PipeHandle = name.withCString(encodedAs: UTF16.self) { wide in
                    CreateFileW(wide, genericRead | genericWrite, 0, nil, openExisting, fileFlagOverlapped | clientSecurityFlags, nil)
                }
                if !isInvalid(opened) { return (opened, 0) }
                let failure = GetLastError()
                if !LocalPipeOpenError.isTransient(failure) || Date() >= deadline { return (nil, failure) }
                Sleep(20)
            }
        }

        /// 一次有界读取：>0 读到的字节数；0 对端有序关闭；-1 到时间仍无数据；-2 硬错误。
        public static func read(_ pipe: PipeHandle, into buffer: UnsafeMutableRawPointer, count: Int, timeoutMs: Int) -> Int {
            guard let event = CreateEventW(nil, true, false, nil) else { return -2 }
            defer { CloseHandle(event) }
            var overlapped = OVERLAPPED()
            overlapped.hEvent = event
            var transferred: DWORD = 0
            if ReadFile(pipe, buffer, DWORD(count), &transferred, &overlapped) { return Int(transferred) }
            let pending = GetLastError()
            if pending == errorBrokenPipe || pending == errorNoData || pending == errorPipeNotConnected { return 0 }
            guard pending == errorIOPending else { return -2 }
            if WaitForSingleObject(event, DWORD(max(1, timeoutMs))) != waitObject0 {
                // 超时：先取消这次读并等它结束，之后才能释放 OVERLAPPED 与事件。
                // 到点与取消之间这次读可能已经完成，数据已经进了缓冲：按完成的结果返回，不能当超时丢掉
                CancelIoEx(pipe, &overlapped)
                _ = WaitForSingleObject(event, infinite)
                return completed(status: overlapped.Internal, bytes: overlapped.InternalHigh, fallback: -1)
            }
            return completed(status: overlapped.Internal, bytes: overlapped.InternalHigh, fallback: -2)
        }

        /// 重叠操作结束后的结果：成功是完成的字节数，对端关闭是 0，其余（取消、出错）取 fallback。
        private static func completed(status: UInt64, bytes: UInt64, fallback: Int) -> Int {
            if status == 0 { return Int(bytes) }
            if status == statusEndOfFile || status == statusPipeBroken { return 0 }
            return fallback
        }

        /// 有界写入：全部写完才返回 true。
        public static func write(_ pipe: PipeHandle, _ data: Data, timeoutMs: Int) -> Bool {
            guard !data.isEmpty else { return true }
            guard let event = CreateEventW(nil, true, false, nil) else { return false }
            defer { CloseHandle(event) }
            return data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                var overlapped = OVERLAPPED()
                overlapped.hEvent = event
                var written: DWORD = 0
                if WriteFile(pipe, base, DWORD(raw.count), &written, &overlapped) { return true }
                guard GetLastError() == errorIOPending else { return false }
                if WaitForSingleObject(event, DWORD(max(1, timeoutMs))) != waitObject0 {
                    // 超时：先取消这次写并等它结束，之后才能释放 OVERLAPPED 与事件。
                    // 到点与取消之间这次写可能已经全部完成，那就按写完算；写了一截被取消的算失败，由调用方断开
                    CancelIoEx(pipe, &overlapped)
                    _ = WaitForSingleObject(event, infinite)
                }
                return overlapped.Internal == 0 && Int(overlapped.InternalHigh) == raw.count
            }
        }

        /// 取消这个句柄上所有进行中的重叠 I/O，让别处阻塞的等待立刻返回。
        public static func cancelPendingIO(_ pipe: PipeHandle) {
            CancelIoEx(pipe, nil)
        }

        public static func disconnect(_ pipe: PipeHandle) {
            DisconnectNamedPipe(pipe)
        }

        /// 关闭句柄。调用方保证此后不再使用；重复关闭由 AICloseOnce 挡住。
        public static func release(_ pipe: PipeHandle) {
            if !isInvalid(pipe) { CloseHandle(pipe) }
        }

        // MARK: 安全描述符与 DACL 的真核验
        //
        // 手工拼出来的描述符对不对，由 Win32 自己的解析器说了算。下面几样只读不写，给测试和读令牌文件时核对用。
        // DACL 是 NULL 的含义最容易弄反：空的 DACL 才是「谁都不能访问」，NULL DACL 是「所有人完全访问」。

        /// 一份 DACL 经 Win32 自己的解析器读出来的样子。
        public struct DaclAudit: Equatable, Sendable {
            public struct Ace: Equatable, Sendable {
                /// ACE_HEADER.AceType：0 是允许访问（ACCESS_ALLOWED_ACE_TYPE），1 是拒绝访问
                public let type: UInt8
                public let flags: UInt8
                public let mask: UInt32
                /// 授权对象的 SID，原始字节；读不出来是空的
                public let sid: [UInt8]
            }

            /// IsValidSecurityDescriptor 的结论
            public let valid: Bool
            /// SECURITY_DESCRIPTOR_CONTROL
            public let control: UInt16
            /// 带 DACL（SE_DACL_PRESENT）
            public let present: Bool
            /// DACL 是 NULL：所有人完全访问
            public let isNull: Bool
            public let aces: [Ace]
            /// 没过掉的第一处调用；都过了是 nil。error 是它留下的 GetLastError()
            public let failedCall: String?
            public let error: UInt32

            /// SE_DACL_PROTECTED：没有并进父对象可继承的条目
            public var isProtected: Bool { control & 0x1000 != 0 }

            /// Win32 眼里的「只许这一个 SID」：带 DACL、不是 NULL、恰好一条允许访问的 ACE、授权对象就是它。
            public func grants(only sid: [UInt8]) -> Bool {
                valid && present && !isNull && aces.count == 1 && aces[0].type == 0x00 && aces[0].sid == sid
            }
        }

        /// 核对一份自相对描述符：IsValidSecurityDescriptor → GetSecurityDescriptorControl → GetSecurityDescriptorDacl
        /// → IsValidAcl → GetAclInformation → GetAce。
        public static func audit(descriptor bytes: [UInt8]) -> DaclAudit {
            bytes.withUnsafeBufferPointer { raw in
                // 只读；Win32 的形参是不带 const 的可空指针
                audit(securityDescriptor: UnsafeMutableRawPointer(mutating: raw.baseAddress))
            }
        }

        /// 对象上实际生效的 DACL，经 GetSecurityInfo 读出来。命名管道实例传 pipe: true（SE_KERNEL_OBJECT），
        /// 文件句柄传 false（SE_FILE_OBJECT）。句柄要有 READ_CONTROL。
        public static func auditDacl(of handle: PipeHandle, pipe: Bool) -> DaclAudit {
            var dacl: PACL? = nil
            var descriptor: PSECURITY_DESCRIPTOR? = nil
            let status = GetSecurityInfo(handle, pipe ? SE_KERNEL_OBJECT : SE_FILE_OBJECT,
                                         DWORD(0x0000_0004) /* DACL_SECURITY_INFORMATION */, nil, nil, &dacl, nil, &descriptor)
            guard status == 0, let descriptor else {
                return DaclAudit(valid: false, control: 0, present: false, isNull: false, aces: [],
                                 failedCall: "GetSecurityInfo", error: status)
            }
            defer { _ = LocalFree(descriptor) }
            return audit(securityDescriptor: descriptor)
        }

        /// 以 READ_CONTROL 打开一个文件再查它的 DACL。打不开返回 nil。
        public static func auditDacl(ofFileAt path: String) -> DaclAudit? {
            let opened: PipeHandle = path.withCString(encodedAs: UTF16.self) { wide in
                CreateFileW(wide, readControl, fileShareRead | fileShareWrite | fileShareDelete, nil, openExisting,
                            fileAttributeNormal, nil)
            }
            guard !isInvalid(opened) else { return nil }
            defer { release(opened) }
            return auditDacl(of: opened, pipe: false)
        }

        /// 一份描述符的 DACL，逐条 ACE 读出来。任何一步没过就在那里停，记下是哪一步。
        private static func audit(securityDescriptor descriptor: UnsafeMutableRawPointer?) -> DaclAudit {
            func stopped(_ call: String) -> DaclAudit {
                DaclAudit(valid: false, control: 0, present: false, isNull: false, aces: [], failedCall: call,
                          error: GetLastError())
            }
            guard IsValidSecurityDescriptor(descriptor) else { return stopped("IsValidSecurityDescriptor") }
            var control: SECURITY_DESCRIPTOR_CONTROL = 0
            var revision: DWORD = 0
            guard GetSecurityDescriptorControl(descriptor, &control, &revision) else {
                return stopped("GetSecurityDescriptorControl")
            }
            // LPBOOL 指向的是 WinSDK 的 WindowsBool（4 字节），不是 Swift 的 Bool
            var present = WindowsBool(false)
            var defaulted = WindowsBool(false)
            var dacl: PACL? = nil
            guard GetSecurityDescriptorDacl(descriptor, &present, &dacl, &defaulted) else {
                return stopped("GetSecurityDescriptorDacl")
            }
            guard present.boolValue else {
                return DaclAudit(valid: true, control: control, present: false, isNull: false, aces: [], failedCall: nil, error: 0)
            }
            guard let dacl else {
                return DaclAudit(valid: true, control: control, present: true, isNull: true, aces: [], failedCall: nil, error: 0)
            }
            guard IsValidAcl(dacl) else { return stopped("IsValidAcl") }
            var information = ACL_SIZE_INFORMATION()
            let counted = withUnsafeMutablePointer(to: &information) {
                GetAclInformation(dacl, UnsafeMutableRawPointer($0), DWORD(MemoryLayout<ACL_SIZE_INFORMATION>.size),
                                  AclSizeInformation)
            }
            guard counted else { return stopped("GetAclInformation") }
            var aces: [DaclAudit.Ace] = []
            for index in 0..<Int(information.AceCount) {
                var opaque: LPVOID? = nil
                guard GetAce(dacl, DWORD(index), &opaque), let opaque else { return stopped("GetAce") }
                // ACE 头 4 字节（类型、标志、长度），接着 4 字节访问掩码，偏移 8 起是 SID。按字节读，不依赖结构体能否导入
                let header = UnsafeRawPointer(opaque)
                let size = Int(header.load(fromByteOffset: 2, as: UInt16.self))
                let sidAddress = UnsafeMutableRawPointer(mutating: header.advanced(by: 8))
                var sid: [UInt8] = []
                let length = min(Int(GetLengthSid(sidAddress)), max(0, size - 8), 68)
                if IsValidSid(sidAddress), length >= 8 {
                    sid = Array(UnsafeRawBufferPointer(start: sidAddress, count: length))
                }
                aces.append(DaclAudit.Ace(type: header.load(fromByteOffset: 0, as: UInt8.self),
                                          flags: header.load(fromByteOffset: 1, as: UInt8.self),
                                          mask: header.load(fromByteOffset: 4, as: UInt32.self), sid: sid))
            }
            return DaclAudit(valid: true, control: control, present: true, isNull: false, aces: aces, failedCall: nil, error: 0)
        }

        // MARK: 私有文件

        // CreateFileW 的固定值（fileapi.h / winnt.h / winbase.h），理由同文件开头
        private static let createNew: DWORD = 1
        private static let fileAttributeNormal: DWORD = 0x0000_0080
        /// 打开重解析点本身，不跟到它指向的地方
        private static let fileFlagOpenReparsePoint: DWORD = 0x0020_0000
        /// READ_CONTROL：读安全描述符要的权限
        private static let readControl: DWORD = 0x0002_0000
        private static let fileShareRead: DWORD = 0x0000_0001
        private static let fileShareWrite: DWORD = 0x0000_0002
        private static let fileShareDelete: DWORD = 0x0000_0004
        /// ERROR_WRITE_FAULT
        private static let errorWriteFault: DWORD = 29

        /// 新建一个只有当前登录用户能访问的文件并写入内容（会话令牌用）。
        /// ACL 是显式写上去的，并且不继承目录：放在哪个目录里都只有当前用户读得到。
        /// 已有同名文件、写不进去都返回 Win32 错误码，成功返回 0。失败时把建了一半的文件删掉，不留残片。
        public static func createPrivateFile(atPath path: String, contents: Data) -> DWORD {
            guard let sid = currentUserSID(),
                  var descriptor = LocalPipeSecurity.descriptor(allowingOnly: sid, protectFromInheritance: true) else {
                return errorAccessDenied
            }
            var attributes = SECURITY_ATTRIBUTES()
            attributes.nLength = DWORD(MemoryLayout<SECURITY_ATTRIBUTES>.size)
            let created: PipeHandle = descriptor.withUnsafeMutableBufferPointer { raw in
                // bInheritHandle 保持零值：子进程继承不到这个句柄
                attributes.lpSecurityDescriptor = UnsafeMutableRawPointer(mutating: raw.baseAddress)
                return path.withCString(encodedAs: UTF16.self) { wide in
                    CreateFileW(wide, genericWrite, 0, &attributes, createNew, fileAttributeNormal | fileFlagOpenReparsePoint, nil)
                }
            }
            guard !isInvalid(created) else { return GetLastError() }
            var written: DWORD = 0
            let complete = contents.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                return WriteFile(created, base, DWORD(raw.count), &written, nil)
            }
            release(created)
            guard complete, Int(written) == contents.count else {
                let failure = GetLastError()
                _ = path.withCString(encodedAs: UTF16.self) { DeleteFileW($0) }
                return failure == 0 ? errorWriteFault : failure
            }
            return 0
        }
    }
    #endif

    // MARK: 内部

    /// IPPROTO_TCP 的固定值 6（POSIX 与 WinSDK 头文件一致）。三端都写字面量：Glibc 把它定义为无名的
    /// C 枚举常量，Swift 导入后的类型不保证能直接传给 Int32 形参。
    private static let ipprotoTCP: Int32 = 6

    #if os(Linux)
    /// IPPROTO_IP 的固定值 0，理由同 ipprotoTCP。只有 IP_UNICAST_IF 用得到，别的平台走 IP_BOUND_IF 的现成常量。
    private static let ipprotoIP: Int32 = 0
    #endif

    #if os(Windows)
    /// Int32 句柄 → SOCKET。-1 必须映射成完整的 INVALID_SOCKET（UINT_PTR 全 1），否则 0xFFFFFFFF
    /// 只是个普通句柄值，Winsock 会报 WSAENOTSOCK 而不是 WSAEBADF。
    @inline(__always) private static func socketHandle(_ fd: Int32) -> SOCKET {
        fd == invalidHandle ? SOCKET.max : SOCKET(UInt(UInt32(bitPattern: fd)))
    }

    /// SOCKET → Int32 句柄。Winsock 句柄实践中都是小整数；超出 Int32 的值不得截断后与其他句柄混淆，
    /// 宁可按创建失败处理（否则截断值可能恰好等于另一个真实句柄，造成关错套接字）。
    @inline(__always) private static func handle(_ socket: SOCKET) -> Int32 {
        socket <= UInt(Int32.max) ? Int32(socket) : invalidHandle
    }
    #endif

    #if os(Linux)
    private static let sendFlags = Int32(MSG_NOSIGNAL)
    /// Linux UAPI `SO_BINDTOIFINDEX` 的固定值（asm-generic/socket.h，内核 ≥ 5.12）；
    /// 不经头文件常量，避免不同 libc 版本的宏缺失。
    private static let linuxSO_BINDTOIFINDEX: Int32 = 62
    /// Linux UAPI `IP_UNICAST_IF` 的固定值 50（linux/in.h）；不经头文件常量，理由同上。
    private static let linuxIPUnicastIf: Int32 = 50
    #else
    private static let sendFlags: Int32 = 0
    #endif

    private static func sendBytes(_ fd: Int32, _ base: UnsafeRawPointer, _ count: Int) -> Int {
        #if os(Windows)
        return Int(send(socketHandle(fd), base.assumingMemoryBound(to: CChar.self), Int32(count), 0))
        #else
        return send(fd, base, count, sendFlags)
        #endif
    }

    @inline(__always)
    private static func withConstSockAddr<R>(_ addr: inout sockaddr_in,
                                             _ body: (UnsafePointer<sockaddr>, SocketLength) -> R) -> R {
        let length = SocketLength(MemoryLayout<sockaddr_in>.size)
        return withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in body(sa, length) }
        }
    }

    #if !os(Windows)
    @inline(__always)
    private static func withConstSockAddr<R>(_ addr: inout sockaddr_un,
                                             _ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
        withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                body(sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
    #endif
}
