use crate::{BlePlatformBackend, BlePlatformEvent, BleProbeReport, BleRole, BleTopology};
use std::sync::{mpsc::Sender, Arc};

#[cfg(target_os = "macos")]
pub mod macos;

#[cfg(target_os = "linux")]
pub mod linux;

#[cfg(target_os = "linux")]
pub mod linux_att;

// Linux L2CAP LE ATT 协议编解码与对端分流逻辑在非 Linux 平台仅用于离线单元测试。
#[cfg(all(not(target_os = "linux"), test))]
pub(crate) mod linux_att;

#[cfg(target_os = "windows")]
pub mod windows;

// Windows 后端的平台无关核心：Windows 构建用它的真实调度，各平台的测试构建用它跑离线行为测试。
#[cfg(any(target_os = "windows", test))]
pub(crate) mod win_core;

pub fn probe_hardware() -> BleProbeReport {
    #[cfg(target_os = "macos")]
    {
        macos::probe()
    }
    #[cfg(target_os = "linux")]
    {
        linux::probe()
    }
    #[cfg(target_os = "windows")]
    {
        windows::probe()
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
    {
        BleProbeReport {
            platform: std::env::consts::OS.to_owned(),
            backend: "unsupported".to_owned(),
            adapter_state: crate::BleAdapterState::Unsupported,
            adapter_name: None,
            adapter_address: None,
            supports_central: false,
            supports_peripheral: false,
            supports_unicast_notify: false,
            can_host_direction_a: false,
            can_join_direction_a: false,
            can_host_direction_b: false,
            can_join_direction_b: false,
            bluez_version: None,
            dbus_policy_note: None,
            gpl_libraries_linked: vec![],
            detail: "unsupported OS".to_owned(),
        }
    }
}

pub fn create_backend(
    role: BleRole,
    topology: BleTopology,
    events: Sender<BlePlatformEvent>,
) -> Result<Arc<dyn BlePlatformBackend>, String> {
    #[cfg(target_os = "macos")]
    {
        macos::MacOsBleBackend::new(role, topology, events).map(|b| b as Arc<dyn BlePlatformBackend>)
    }
    #[cfg(target_os = "linux")]
    {
        linux::LinuxBleBackend::new(role, topology, events).map(|b| b as Arc<dyn BlePlatformBackend>)
    }
    #[cfg(target_os = "windows")]
    {
        windows::WindowsBleBackend::new(role, topology, events)
            .map(|b| b as Arc<dyn BlePlatformBackend>)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
    {
        let _ = (role, topology, events);
        Err("unsupported platform".to_owned())
    }
}
