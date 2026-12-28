//! Windows 后端的平台无关核心（#549 / #550 / #551 / #552）。
//!
//! [`super::windows`] 只保留 WinRT 调用，经 [`backend::Transport`] 把平台 I/O 交给这里调度。
//! 本模块不依赖任何 WinRT 类型，所以三平台都能编译；离线测试用可控替身实现 `Transport`，
//! 跑的就是 Windows 上真实走的那份实现。
//!
//! 写入契约（与 macOS / Linux 后端、Swift `MatchRoomBluetoothPeerOutbox` 一致）：
//! - 每条对端链路同一时刻只有一片在途。在途期间 `write_fragment` 返回 `Backpressured`，
//!   调用方必须在收到该对端的 `ReadyToWrite` 后重发同一片；后端不留存被反压的片。
//! - `Accepted` 表示后端接管了这一片：要么按序恰好送达一次，要么显式断链
//!   （`PeerDisconnected`）。BT-SAR 重组器把重复片和乱序一律当作链路损坏，
//!   所以结果不确定的超时绝不重发，只断链。
//! - 事件按状态变更的顺序发出：同一个对端的 `PeerConnected` 一定早于它的
//!   `FragmentReceived`，`PeerDisconnected` 一定晚于它之前收到的所有分片。

pub(crate) mod backend;
pub(crate) mod pool;
pub(crate) mod roster;
pub(crate) mod send;

#[cfg(test)]
mod backend_tests;
#[cfg(test)]
mod fake;
#[cfg(test)]
mod write_tests;

use std::time::Duration;

/// 128-bit 服务 UUID，按文本十六进制的大端序解释（与 `GUID::from_u128` 一致）。
pub(crate) type ServiceId = u128;

/// 解析服务 UUID（带或不带花括号与连字符都接受）；格式不对返回 `None`，绝不 panic。
pub(crate) fn parse_uuid(uuid_str: &str) -> Option<ServiceId> {
    let trimmed = uuid_str.trim();
    let body = trimmed
        .strip_prefix('{')
        .and_then(|rest| rest.strip_suffix('}'))
        .unwrap_or(trimmed);
    if body.len() == 36 && body.bytes().all(|b| b.is_ascii()) {
        // 严格的 8-4-4-4-12 写法；位置不对直接拒绝，不落到下面的宽松分支。
        let bytes = body.as_bytes();
        let groups: [&[u8]; 5] = [&bytes[..8], &bytes[9..13], &bytes[14..18], &bytes[19..23], &bytes[24..36]];
        let dashes_ok = bytes[8] == b'-' && bytes[13] == b'-' && bytes[18] == b'-' && bytes[23] == b'-';
        let hex_ok = groups.iter().all(|g| g.iter().all(|b| b.is_ascii_hexdigit()));
        if !(dashes_ok && hex_ok) {
            return None;
        }
        let hex: String = body.chars().filter(|c| *c != '-').collect();
        return u128::from_str_radix(&hex, 16).ok();
    }
    let hex: String = body.chars().filter(|c| *c != '-').collect();
    if hex.len() != 32 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    u128::from_str_radix(&hex, 16).ok()
}

/// Swift `MatchRoomBluetoothLimits.sendStallTimeout` 的默认值。
/// 后端只读这条契约：单片写超时必须严格小于它，否则 Swift 会先把健康对端误判成 `sendStalled`。
pub(crate) const SWIFT_SEND_STALL_TIMEOUT: Duration = Duration::from_secs(2);

/// 单片平台写的生产超时（#549 / #550）。原先 Central 5 秒、Peripheral 3 秒，都超过 Swift 的
/// 2 秒滞留超时：慢对端会被 Swift 先摘掉，排在其后的健康对端还跟着被误判。
/// 留出的 0.5 秒给事件投递与引擎 `step()`。
pub(crate) const SEND_TIMEOUT: Duration = Duration::from_millis(1500);

// 编译期守住预算：谁把 SEND_TIMEOUT 调到 Swift 滞留超时以上，正式构建直接失败。
const _: () = assert!(
    SEND_TIMEOUT.as_millis() < SWIFT_SEND_STALL_TIMEOUT.as_millis(),
    "send timeout must stay below the Swift sendStallTimeout"
);

/// 发送线程池的线程数上限。一条链路的在途写同一时刻只占一个线程，所以这个数也是
/// 「同时有在途写的对端数」的上限；超出的对端在自己的门闩上排队，不会互相阻塞。
pub(crate) const MAX_SEND_WORKERS: usize = 8;

/// 每个线程池排队任务数的上限；满了以后新任务被拒收，由调用方按「这一片没发出」处理。
/// 发送侧一个对端同一时刻最多排一片，所以它同时限住了「有片排队的对端数」。
pub(crate) const MAX_POOL_QUEUE: usize = 64;

/// 后端所有超时与退避参数。生产用 [`Timings::default`]，测试注入缩短的值。
#[derive(Clone, Debug)]
pub(crate) struct Timings {
    /// 单片平台写的超时（Peripheral 单播通知与 Central 带响应写共用）。
    pub send_timeout: Duration,
    /// 线程池线程空闲多久后退出。
    pub worker_idle: Duration,
}

impl Default for Timings {
    fn default() -> Self {
        Self {
            send_timeout: SEND_TIMEOUT,
            worker_idle: Duration::from_secs(10),
        }
    }
}

#[cfg(test)]
impl Timings {
    /// 测试用：线程很快退出，方便断言资源回收。
    pub(crate) fn for_tests() -> Self {
        Self {
            send_timeout: Duration::from_millis(600),
            worker_idle: Duration::from_millis(150),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::CHAR_ROOM_META_UUID;

    /// `windows.rs` 的源码守卫。原先只跑在 Windows runner 上，现在三平台都跑。
    #[test]
    fn windows_source_enforces_strict_unicast_and_service_lifetime_contracts() {
        let src = include_str!("../windows.rs");
        // Split needles via concat! so the needle never matches its own literal.
        // 1-arg NotifyValueAsync notifies every subscriber; it must never be used.
        let broadcast_notify = concat!(".NotifyValue", "Async(");
        assert!(!src.contains(broadcast_notify));
        assert!(src.contains("NotifyValueForSubscribedClientAsync"));

        // stop_advertising must never drop/take provider or clear subscribers or close handles.
        let stop_start = src.find("    fn stop_advertising(&self) {").unwrap();
        let stop_end = src[stop_start..].find("    fn start_scanning(").unwrap() + stop_start;
        let stop_body = &src[stop_start..stop_end];
        assert!(stop_body.contains("StopAdvertising()"));
        for forbidden in [".take()", "None", "clear()", ".remove(", "Close(", "Remove"] {
            assert!(
                !stop_body.contains(forbidden),
                "stop_advertising must not contain {forbidden}"
            );
        }

        // #550：不再有跨对端共享的单写线程；两种角色的写都经核心按对端调度，
        // write_fragment 自己绝不等待 WinRT。
        assert!(!src.contains("mds-ble-win-write"));
        assert!(!src.contains("CentralWriteJob"));
        let write_start = src
            .find("    fn write_fragment(&self, peer_id: u64, fragment: &[u8]) -> BleWriteResult {")
            .unwrap();
        let write_end = src[write_start..].find("    fn negotiated_mtu_payload(").unwrap() + write_start;
        let write_body = &src[write_start..write_end];
        assert!(write_body.contains("self.core.write_fragment(peer_id, fragment)"));
        assert!(!write_body.contains("wait_op!"));

        // Legacy IAsyncOperation::get() is removed in windows 0.62.2; all handlers must be removable.
        let legacy_get = concat!(".g", "et()");
        assert!(!src.contains(legacy_get));
        for remove_api in [
            "RemoveValueChanged",
            "RemoveConnectionStatusChanged",
            "RemoveWriteRequested",
            "RemoveSubscribedClientsChanged",
            "RemoveStateChanged",
            "RemoveReceived",
            "RemoveStopped",
        ] {
            assert!(src.contains(remove_api), "missing {remove_api}");
        }
    }

    #[test]
    fn parse_uuid_handles_formats_and_rejects_garbage_without_panic() {
        let expected: ServiceId = 0x0747_efea_4b19_54f9_b3ab_2bb9_2058_3bd7;
        assert_eq!(parse_uuid(CHAR_ROOM_META_UUID), Some(expected));
        assert_eq!(parse_uuid(&CHAR_ROOM_META_UUID.to_ascii_uppercase()), Some(expected));
        assert_eq!(parse_uuid(&format!("{{{CHAR_ROOM_META_UUID}}}")), Some(expected));
        let compact: String = CHAR_ROOM_META_UUID.chars().filter(|c| *c != '-').collect();
        assert_eq!(parse_uuid(&compact), Some(expected));
        assert_eq!(parse_uuid(&format!("  {CHAR_ROOM_META_UUID}  ")), Some(expected));

        for bad in [
            "",
            "short",
            "0747efea4b1954f9b3ab2bb920583bd",
            "0747efea-4b19-54f9-b3ab-2bb920583bdg",
            "0747efea-4b19-54f9-b3ab-2bb920583bd7extra",
            // 连字符位置不对的 36 字节串必须直接拒绝，不能落到宽松分支被解析成别的 UUID。
            "0747efea4b19-54f9-b3ab-2bb920-583bd7",
            "0747efea-4b1954f9b3ab2bb920583bd7xxx",
            "éééééééééééééééé",
            "中文测试中文测试中文测试中文",
        ] {
            assert!(parse_uuid(bad).is_none(), "should reject {bad:?}");
        }
    }
}
