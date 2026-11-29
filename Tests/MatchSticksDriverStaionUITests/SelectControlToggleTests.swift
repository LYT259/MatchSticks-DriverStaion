import AppKit
import SwiftUI
import DSCore

// MARK: - 选择框（DSSelectControl）触发器开关行为
//
// 用户预期：点一下展开，再点一下收起。弹层是 .transient NSPopover，在它外面按下鼠标的瞬间
// 就被系统关掉，点击动作看到的 isOpen 已是 false——不记这一笔会立刻重新打开。
// 判定逻辑收在 SelectTriggerDismissal（纯状态），这里逐条验证决策表，并守卫触发器确实走它。

@MainActor
func selectControlToggleTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let bounds = NSRect(x: 0, y: 0, width: 200, height: 32)
    let inside = NSPoint(x: 100, y: 16)
    let outside = NSPoint(x: 100, y: 200)

    // 收起状态点击 → 打开
    let fresh = SelectTriggerDismissal()
    check(fresh.intent(isPresented: false) == .open, "a closed select opens when its trigger is tapped")

    // 展开状态（弹层仍在）点击 → 收起
    check(fresh.intent(isPresented: true) == .close, "an open select closes when its trigger is tapped")

    // 回归：展开时在触发器上按下 → 系统先关掉弹层（isOpen 变 false）→ 触发器动作仍按「收起」处理，不重新打开。
    let dismissedByPress = SelectTriggerDismissal()
    let pressedAt = Date(timeIntervalSinceReferenceDate: 1_000)
    dismissedByPress.noteMouseDown(isPresented: true, point: inside, in: bounds, now: pressedAt)
    check(dismissedByPress.intent(isPresented: false, now: pressedAt.addingTimeInterval(0.05)) == .close,
          "tapping the trigger of an open select collapses it instead of reopening")

    // 展开时在别处按下（弹层因此关闭）→ 之后再点触发器是新的「打开」。
    let dismissedElsewhere = SelectTriggerDismissal()
    dismissedElsewhere.noteMouseDown(isPresented: true, point: outside, in: bounds, now: pressedAt)
    check(dismissedElsewhere.intent(isPresented: false, now: pressedAt.addingTimeInterval(0.05)) == .open,
          "a press elsewhere dismisses the popover; the next trigger tap opens again")

    // 按下记录只对紧随其后的那次动作有效：隔久了（如键盘触发）作废，不会把下一次打开吞掉。
    let stale = SelectTriggerDismissal()
    stale.noteMouseDown(isPresented: true, point: inside, in: bounds, now: pressedAt)
    check(stale.intent(isPresented: false, now: pressedAt.addingTimeInterval(SelectTriggerDismissal.pressLifetime + 0.5)) == .open,
          "an unconsumed trigger press expires and cannot swallow a later open")

    // 弹层没开时的按下不留下任何记录。
    let closed = SelectTriggerDismissal()
    closed.noteMouseDown(isPresented: true, point: inside, in: bounds, now: pressedAt)
    closed.noteMouseDown(isPresented: false, point: inside, in: bounds, now: pressedAt)
    check(closed.intent(isPresented: false, now: pressedAt.addingTimeInterval(0.05)) == .open,
          "a press while closed leaves no stale record behind")

    // 源码守卫：触发器动作走 toggle 判定，弹层把按下记到同一个 dismissal 对象上。
    let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let controlsSource = (try? String(contentsOf: repositoryRoot.appendingPathComponent(
        "Sources/MatchSticksDriverStaion/Views/DSControls.swift"), encoding: .utf8)) ?? ""
    check(!controlsSource.isEmpty, "select toggle tests load the control source fixture")
    let trigger = String(controlsSource.slice(from: "var body: some View {\n        Button {", to: "} label: {\n            HStack(spacing: 12)"))
    check(trigger.contains("toggle()"),
          "the select trigger action is a toggle, not an unconditional open")
    check(controlsSource.contains("DSInstantPopover(isPresented: $isOpen, dismissal: dismissal, contentSize: popoverSize)") &&
          controlsSource.contains("NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown])") &&
          controlsSource.contains("dismissal.noteMouseDown(isPresented: true, point: anchor.convert(locationInWindow, from: nil),"),
          "the popover records trigger mouse-downs on the shared dismissal state")
}
