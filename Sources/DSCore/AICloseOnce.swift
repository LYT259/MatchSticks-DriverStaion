import Foundation

/// 等进行中调用返回的上限；超过就交给最后一个返回的调用去关闭
private let aiHandleDrainTimeout: TimeInterval = 0.5

/// 一个底层句柄（套接字描述符或命名管道句柄）的唯一持有者，沿用 PR #131 给 NT4Server 用的 CloseOnce 模式。
///
/// 对句柄的系统调用一律经 withHandle：标记关闭之后不再开始新的调用，真正的关闭只等该句柄上进行中的
/// 调用返回才执行。句柄号被系统分给别的对象之后，旧代码碰不到它；重复关闭也只关一次。
final class AICloseOnce<Handle>: @unchecked Sendable {
    let handle: Handle
    private let condition = NSCondition()
    private let interrupt: (Handle) -> Void
    private let release: (Handle) -> Void
    private var closed = false
    private var didInterrupt = false
    private var inFlight = 0
    /// 已有线程认领 release；真正的关闭可能正在执行。
    private var closeClaimed = false
    private var released = false

    /// - interrupt: 让阻塞在这个句柄上的调用立刻返回（shutdown 一类），不动句柄本身。
    /// - release: 真正的关闭（close / closesocket / CloseHandle），保证只调用一次。
    init(_ handle: Handle, interrupt: @escaping (Handle) -> Void, release: @escaping (Handle) -> Void) {
        self.handle = handle
        self.interrupt = interrupt
        self.release = release
    }

    var isClosed: Bool {
        condition.lock()
        defer { condition.unlock() }
        return closed
    }

    @discardableResult
    func withHandle<T>(_ body: (Handle) -> T) -> T? {
        condition.lock()
        if closed || released { condition.unlock(); return nil }
        inFlight += 1
        condition.unlock()
        let result = body(handle)
        condition.lock()
        inFlight -= 1
        let claim = closed && inFlight == 0 && !closeClaimed
        if claim { closeClaimed = true }
        condition.unlock()
        if claim { handBack() }
        return result
    }

    /// 安静关闭：不打断进行中的调用，等它们返回。
    func retire() {
        retire(interrupting: false)
    }

    /// 先让阻塞中的调用立刻返回，再等它们退出，最后关闭。
    func retireInterrupting() {
        retire(interrupting: true)
    }

    private func retire(interrupting: Bool) {
        condition.lock()
        if released { condition.unlock(); return }
        closed = true
        // interrupt 与 close 认领共用一把锁；认领之后旧句柄随时可能释放并复用，不得再碰它。
        if interrupting && !didInterrupt && !closeClaimed {
            didInterrupt = true
            interrupt(handle)
        }
        var deadline = Date().addingTimeInterval(aiHandleDrainTimeout)
        while inFlight > 0 && !released && Date() < deadline { _ = condition.wait(until: deadline) }
        // 另一个线程已经认领 release：等它真正返回，而不是把「已认领」当成「已交还」。
        deadline = Date().addingTimeInterval(aiHandleDrainTimeout)
        while closeClaimed && !released && Date() < deadline { _ = condition.wait(until: deadline) }
        let claim = inFlight == 0 && !closeClaimed
        if claim { closeClaimed = true }
        condition.unlock()
        if claim { handBack() }
    }

    private func handBack() {
        release(handle)
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}
