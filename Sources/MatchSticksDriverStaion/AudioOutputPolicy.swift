import AppKit
import DSCore

// MARK: 验收钩子：声音照常播放、输出音量为 0（MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1）
//
// 验收期间跑 Practice 会真的播倒数与阶段音；为了不打扰用户，三个 NSSound 播放点在 play() 前
// 统一经这里设音量。文件照常加载、照常跑完时长、didFinishPlaying 照常回调、
// 「Missing audio file」诊断照常打——只是扬声器没输出。与关闭 soundsEnabled 不同，
// 那条路会在 guard 处直接 return，播放路径根本不跑，打包资源类验收会失真。
// 未设变量时什么都不碰，正常启动行为零变化。

enum SoundOutputMute {
    static func isMuted(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        DSEnvironment.isEnabled("MUTE_AUDIO", environment: environment)
    }

    /// 未设钩子时不碰音量（保持 NSSound 默认 1.0），正常启动零差异。
    static func apply(to sound: NSSound, environment: [String: String] = ProcessInfo.processInfo.environment) {
        if isMuted(environment: environment) {
            sound.volume = 0
        }
    }
}
