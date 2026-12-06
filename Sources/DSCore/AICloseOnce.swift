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
    private var inFlight = 0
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
        let releaseNow = closed && inFlight == 0 && !released
        if releaseNow { released = true }
        if closed && inFlight == 0 { condition.broadcast() }
        condition.unlock()
        if releaseNow { release(handle) }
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
        if closed { condition.unlock(); return }
        closed = true
        condition.unlock()
        if interrupting { interrupt(handle) }
        condition.lock()
        let deadline = Date().addingTimeInterval(aiHandleDrainTimeout)
        while inFlight > 0 && Date() < deadline { _ = condition.wait(until: deadline) }
        let releaseNow = inFlight == 0 && !released
        if releaseNow { released = true }
        condition.unlock()
        if releaseNow { release(handle) }
    }
}
