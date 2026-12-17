//! 本机系统监测只读采样（Issue #281）。
//!
//! 职责边界：
//! - 只采本机自身数据（Driver Station 当前进程常驻内存、本机真实网卡与 IP 地址），
//!   绝不混用机器人连接目标地址（`status.host`）或机器人遥测。
//! - 零新增外部依赖，零额外系统权限；全部为 async 命令，不阻塞主线程 UI 心跳。
//! - 三平台兼容与诚实降级：
//!   - macOS：Mach `task_info(MACH_TASK_BASIC_INFO)` 读取本进程实时 RSS；`libc::getifaddrs` 读取本机非回环活动网卡。
//!   - Linux：读取 `/proc/self/status` 的 `VmRSS`；`libc::getifaddrs` 读取本机非回环活动网卡。
//!   - Windows / 其他平台：当前不引入新依赖，明确返回 `unavailable`（`platformUnsupported`），
//!     由前端按暂不可用处理，不以 0 MB 或假数据冒充。

use serde::{Deserialize, Serialize};
#[cfg(unix)]
use std::collections::{BTreeMap, BTreeSet};

pub const STATUS_AVAILABLE: &str = "available";
pub const STATUS_UNAVAILABLE: &str = "unavailable";
pub const STATUS_ERROR: &str = "error";

pub const REASON_PLATFORM_UNSUPPORTED: &str = "platformUnsupported";
pub const REASON_READ_FAILED: &str = "readFailed";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct HostMonitorSnapshot {
    pub platform: String,
    pub process_memory: HostProcessMemorySample,
    pub network: HostNetworkSample,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct HostProcessMemorySample {
    pub status: String,
    pub resident_bytes: Option<u64>,
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct HostNetworkSample {
    pub status: String,
    pub interfaces: Vec<HostNetworkInterface>,
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct HostNetworkInterface {
    pub name: String,
    pub is_up: bool,
    pub is_running: bool,
    pub ipv4: Vec<String>,
    pub ipv6: Vec<String>,
}

impl HostProcessMemorySample {
    pub fn available(resident_bytes: u64) -> Self {
        Self {
            status: STATUS_AVAILABLE.to_string(),
            resident_bytes: Some(resident_bytes),
            reason: None,
        }
    }

    pub fn unavailable(reason: &str) -> Self {
        Self {
            status: STATUS_UNAVAILABLE.to_string(),
            resident_bytes: None,
            reason: Some(reason.to_string()),
        }
    }

    pub fn error(reason: &str) -> Self {
        Self {
            status: STATUS_ERROR.to_string(),
            resident_bytes: None,
            reason: Some(reason.to_string()),
        }
    }
}

impl HostNetworkSample {
    pub fn available(interfaces: Vec<HostNetworkInterface>) -> Self {
        Self {
            status: STATUS_AVAILABLE.to_string(),
            interfaces,
            reason: None,
        }
    }

    pub fn unavailable(reason: &str) -> Self {
        Self {
            status: STATUS_UNAVAILABLE.to_string(),
            interfaces: Vec::new(),
            reason: Some(reason.to_string()),
        }
    }

    pub fn error(reason: &str) -> Self {
        Self {
            status: STATUS_ERROR.to_string(),
            interfaces: Vec::new(),
            reason: Some(reason.to_string()),
        }
    }
}

/// 采集一次本机进程内存与本机网络接口快照。
pub fn sample_host_monitor() -> HostMonitorSnapshot {
    HostMonitorSnapshot {
        platform: std::env::consts::OS.to_string(),
        process_memory: sample_process_memory(),
        network: sample_network_interfaces(),
    }
}

#[tauri::command(async)]
pub fn host_monitor_snapshot() -> HostMonitorSnapshot {
    sample_host_monitor()
}

/// 从 Linux `/proc/self/status` 文本解析 `VmRSS` 字节数；无效或 0 返回 `None`。
pub fn parse_proc_status_vm_rss_bytes(content: &str) -> Option<u64> {
    for line in content.lines() {
        let Some(rest) = line.strip_prefix("VmRSS:") else {
            continue;
        };
        let mut parts = rest.split_whitespace();
        let value_kb: u64 = parts.next()?.parse().ok()?;
        if value_kb == 0 {
            return None;
        }
        return value_kb.checked_mul(1024);
    }
    None
}

// MARK: 进程内存采样

#[cfg(target_os = "macos")]
fn sample_process_memory() -> HostProcessMemorySample {
    #[repr(C)]
    #[allow(dead_code)]
    struct TimeValue {
        seconds: i32,
        microseconds: i32,
    }

    #[repr(C)]
    #[allow(dead_code)]
    struct MachTaskBasicInfo {
        virtual_size: u64,
        resident_size: u64,
        resident_size_max: u64,
        user_time: TimeValue,
        system_time: TimeValue,
        policy: i32,
        suspend_count: i32,
    }

    const MACH_TASK_BASIC_INFO: u32 = 20;
    const KERN_SUCCESS: i32 = 0;

    extern "C" {
        static mach_task_self_: u32;
        fn task_info(
            target_task: u32,
            flavor: u32,
            task_info_out: *mut i32,
            task_info_out_cnt: *mut u32,
        ) -> i32;
    }

    let mut info = MachTaskBasicInfo {
        virtual_size: 0,
        resident_size: 0,
        resident_size_max: 0,
        user_time: TimeValue {
            seconds: 0,
            microseconds: 0,
        },
        system_time: TimeValue {
            seconds: 0,
            microseconds: 0,
        },
        policy: 0,
        suspend_count: 0,
    };
    let mut count = (std::mem::size_of::<MachTaskBasicInfo>() / std::mem::size_of::<i32>()) as u32;

    // SAFETY: `info` 与 `count` 对应 macOS `<mach/task_info.h>` 的 `mach_task_basic_info`（48 字节），
    // `mach_task_self_` 为当前进程 Mach task port，不修改任何外部状态。
    let kr = unsafe {
        task_info(
            mach_task_self_,
            MACH_TASK_BASIC_INFO,
            (&mut info as *mut MachTaskBasicInfo).cast::<i32>(),
            &mut count,
        )
    };
    if kr == KERN_SUCCESS && info.resident_size > 0 {
        HostProcessMemorySample::available(info.resident_size)
    } else {
        HostProcessMemorySample::error(REASON_READ_FAILED)
    }
}

#[cfg(target_os = "linux")]
fn sample_process_memory() -> HostProcessMemorySample {
    match std::fs::read_to_string("/proc/self/status") {
        Ok(content) => match parse_proc_status_vm_rss_bytes(&content) {
            Some(bytes) => HostProcessMemorySample::available(bytes),
            None => HostProcessMemorySample::error(REASON_READ_FAILED),
        },
        Err(_) => HostProcessMemorySample::error(REASON_READ_FAILED),
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn sample_process_memory() -> HostProcessMemorySample {
    HostProcessMemorySample::unavailable(REASON_PLATFORM_UNSUPPORTED)
}

// MARK: 本机网络接口采样

#[cfg(unix)]
fn sample_network_interfaces() -> HostNetworkSample {
    use std::ffi::CStr;
    use std::net::{Ipv4Addr, Ipv6Addr};

    struct AggregatedInterface {
        is_up: bool,
        is_running: bool,
        ipv4: BTreeSet<String>,
        ipv6_global: BTreeSet<String>,
        ipv6_link_local: BTreeSet<String>,
    }

    let mut head: *mut libc::ifaddrs = std::ptr::null_mut();
    // SAFETY: `getifaddrs` 分配链表并写入 `head`，成功时在下方由 `freeifaddrs` 释放。
    if unsafe { libc::getifaddrs(&mut head) } != 0 {
        return HostNetworkSample::error(REASON_READ_FAILED);
    }
    if head.is_null() {
        return HostNetworkSample::available(Vec::new());
    }

    let mut grouped: BTreeMap<String, AggregatedInterface> = BTreeMap::new();
    let mut cursor = head;
    while !cursor.is_null() {
        // SAFETY: `cursor` 指向 `getifaddrs` 返回的有效链表节点。
        let entry = unsafe { &*cursor };
        cursor = entry.ifa_next;

        if entry.ifa_name.is_null() || entry.ifa_addr.is_null() {
            continue;
        }
        let flags = entry.ifa_flags as i32;
        if (flags & libc::IFF_LOOPBACK) != 0 || (flags & libc::IFF_UP) == 0 {
            continue;
        }

        // SAFETY: `ifa_name` 为 NUL 结尾的接口名称字符串。
        let name = unsafe { CStr::from_ptr(entry.ifa_name) }
            .to_string_lossy()
            .trim()
            .to_string();
        if name.is_empty() {
            continue;
        }

        // SAFETY: `ifa_addr` 非空，先读 `sa_family` 再按地址族转换为具体结构体指针。
        let family = unsafe { (*entry.ifa_addr).sa_family } as i32;
        if family != libc::AF_INET && family != libc::AF_INET6 {
            continue;
        }

        let is_running = (flags & libc::IFF_RUNNING) != 0;
        let record = grouped.entry(name).or_insert_with(|| AggregatedInterface {
            is_up: true,
            is_running,
            ipv4: BTreeSet::new(),
            ipv6_global: BTreeSet::new(),
            ipv6_link_local: BTreeSet::new(),
        });
        record.is_running |= is_running;

        if family == libc::AF_INET {
            // SAFETY: `sa_family == AF_INET`，按 `sockaddr_in` 读取 IPv4 地址。
            let sin = unsafe { &*(entry.ifa_addr.cast::<libc::sockaddr_in>()) };
            let ip = Ipv4Addr::from(sin.sin_addr.s_addr.to_ne_bytes());
            if !ip.is_unspecified() && !ip.is_loopback() {
                record.ipv4.insert(ip.to_string());
            }
        } else if family == libc::AF_INET6 {
            // SAFETY: `sa_family == AF_INET6`，按 `sockaddr_in6` 读取 IPv6 地址。
            let sin6 = unsafe { &*(entry.ifa_addr.cast::<libc::sockaddr_in6>()) };
            let ip = Ipv6Addr::from(sin6.sin6_addr.s6_addr);
            if !ip.is_unspecified() && !ip.is_loopback() {
                let segments = ip.segments();
                let is_link_local = (segments[0] & 0xffc0) == 0xfe80;
                if is_link_local {
                    record.ipv6_link_local.insert(ip.to_string());
                } else {
                    record.ipv6_global.insert(ip.to_string());
                }
            }
        }
    }

    // SAFETY: `head` 非空且来自上方成功的 `getifaddrs`。
    unsafe { libc::freeifaddrs(head) };

    let interfaces = grouped
        .into_iter()
        .filter_map(|(name, item)| {
            let ipv4: Vec<String> = item.ipv4.into_iter().collect();
            let mut ipv6: Vec<String> = item.ipv6_global.into_iter().collect();
            ipv6.extend(item.ipv6_link_local);
            if ipv4.is_empty() && ipv6.is_empty() {
                return None;
            }
            Some(HostNetworkInterface {
                name,
                is_up: item.is_up,
                is_running: item.is_running,
                ipv4,
                ipv6,
            })
        })
        .collect();

    HostNetworkSample::available(interfaces)
}

#[cfg(not(unix))]
fn sample_network_interfaces() -> HostNetworkSample {
    HostNetworkSample::unavailable(REASON_PLATFORM_UNSUPPORTED)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_proc_status_vm_rss_handles_valid_and_invalid_inputs() {
        let sample = "Name:\tmatchsticks\nVmPeak:\t  500000 kB\nVmRSS:\t  148320 kB\nThreads:\t12\n";
        assert_eq!(parse_proc_status_vm_rss_bytes(sample), Some(148_320 * 1024));
        assert_eq!(parse_proc_status_vm_rss_bytes("VmRSS:\t0 kB\n"), None);
        assert_eq!(parse_proc_status_vm_rss_bytes("VmRSS:\tinvalid kB\n"), None);
        assert_eq!(parse_proc_status_vm_rss_bytes("Name:\tno-rss\n"), None);
    }

    #[test]
    fn sample_host_monitor_matches_current_platform_contract() {
        let snapshot = sample_host_monitor();
        assert_eq!(snapshot.platform, std::env::consts::OS);

        #[cfg(any(target_os = "macos", target_os = "linux"))]
        {
            assert_eq!(snapshot.process_memory.status, STATUS_AVAILABLE);
            assert!(
                snapshot.process_memory.resident_bytes.unwrap_or(0) > 0,
                "macOS/Linux 必须返回大于 0 的真实常驻内存字节数：{:?}",
                snapshot.process_memory
            );
            assert_eq!(snapshot.network.status, STATUS_AVAILABLE);
            for iface in &snapshot.network.interfaces {
                assert!(!iface.name.is_empty());
                assert!(iface.is_up);
                assert!(!iface.ipv4.is_empty() || !iface.ipv6.is_empty());
                assert!(iface.ipv4.iter().all(|ip| !ip.starts_with("127.")));
                assert!(iface.ipv6.iter().all(|ip| ip != "::1"));
            }
        }

        #[cfg(not(any(target_os = "macos", target_os = "linux")))]
        {
            assert_eq!(snapshot.process_memory.status, STATUS_UNAVAILABLE);
            assert_eq!(snapshot.process_memory.resident_bytes, None);
            assert_eq!(
                snapshot.process_memory.reason.as_deref(),
                Some(REASON_PLATFORM_UNSUPPORTED)
            );
            assert_eq!(snapshot.network.status, STATUS_UNAVAILABLE);
            assert!(snapshot.network.interfaces.is_empty());
        }
    }
}
