//! MatchSticks Driver Station — Stage P1 BLE GATT platform I/O crate (ADR-0030).
//!
//! Responsibilities:
//! - Platform BLE GATT Central & Peripheral I/O only:
//!   - macOS: `CoreBluetooth.framework` via thin Objective-C bridge (`macos_cb.m`);
//!   - Linux: pure-Rust `zbus` over BlueZ D-Bus (per-device `AcquireNotify` fd unicast, zero GPL `libbluetooth`);
//!   - Windows: WinRT `Windows.Devices.Bluetooth` via `windows` crate (`GattServiceProvider` + `BluetoothLEDevice`).
//! - Protocol framing (`BT-SAR`), UUIDv5 / `RoomMeta` discovery, routing and fail-closed safety decisions stay in
//!   Swift `DSCore` (bridged via `DSCoreBluetoothProtoFFI`).
//! - Strictly isolated prototype crate: zero robot-control, safety-gate, or GUI dependencies.

use serde::{Deserialize, Serialize};
use std::fmt;

#[cfg(feature = "swift-ffi")]
pub mod ffi;
pub mod msrm_v2;
pub mod platform;
pub mod relay;

/// ADR-0030 §5 fixed GATT characteristic UUIDs (derived from `MSRM_BLE_NS` in `DSCore`).
pub const CHAR_ROOM_META_UUID: &str = "0747efea-4b19-54f9-b3ab-2bb920583bd7";
pub const CHAR_CLIENT_TO_HOST_UUID: &str = "cebee21d-d5c2-5167-8b69-ba2e5e371e6e";
pub const CHAR_HOST_TO_CLIENT_UUID: &str = "e0c5a347-f201-5904-9d13-6455bf5911b3";

/// Physical BLE topology direction (decoupled from Host/Member room authority).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum BleTopology {
    /// Direction A: Host = Peripheral (GATT Server), Member = Central (GATT Client).
    HostPeripheral = 0,
    /// Direction B: Host = Central (GATT Client), Member = Peripheral (GATT Server).
    HostCentral = 1,
}

impl BleTopology {
    pub fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::HostPeripheral),
            1 => Some(Self::HostCentral),
            _ => None,
        }
    }

    pub fn from_cli_str(s: &str) -> Option<Self> {
        match s.to_ascii_lowercase().as_str() {
            "a" | "dir-a" | "host-peripheral" => Some(Self::HostPeripheral),
            "b" | "dir-b" | "host-central" => Some(Self::HostCentral),
            _ => None,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::HostPeripheral => "direction-a(host=peripheral)",
            Self::HostCentral => "direction-b(host=central)",
        }
    }
}

/// Cross-platform BLE adapter & permission state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum BleAdapterState {
    PoweredOn = 0,
    PoweredOff = 1,
    Unauthorized = 2,
    Unsupported = 3,
}

impl BleAdapterState {
    pub fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::PoweredOn),
            1 => Some(Self::PoweredOff),
            2 => Some(Self::Unauthorized),
            3 => Some(Self::Unsupported),
            _ => None,
        }
    }
}

/// Why the platform stopped scanning while the adapter itself is still usable (#603).
/// Adapter power / permission loss still goes through `AdapterStateChanged`; this variant is only
/// for "adapter still PoweredOn, but scanning is no longer running and will not auto-restart".
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum BleScanStopReason {
    /// Abnormal watcher stop exhausted the bounded auto-restart budget.
    RestartBudgetExhausted = 0,
    /// Abnormal stop could not be restarted (e.g. restart could not be scheduled).
    AbnormalStop = 1,
}

impl BleScanStopReason {
    pub fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::RestartBudgetExhausted),
            1 => Some(Self::AbnormalStop),
            _ => None,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::RestartBudgetExhausted => "restartBudgetExhausted",
            Self::AbnormalStop => "abnormalStop",
        }
    }
}

/// Why an accepted asynchronous `start_advertising` later failed (#593).
/// Synchronous rejections still return `false` from `start_advertising`; this event is only for
/// failures discovered after `start_advertising` returned `true`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[repr(u8)]
pub enum BleAdvertisingFailReason {
    /// `CreateAsync` or `CreateCharacteristicAsync` GATT tree construction failed / timed out.
    GattSetupFailed = 0,
    /// GATT tree was built, but `StartAdvertisingWithParameters` failed.
    StartAdvertisingFailed = 1,
}

impl BleAdvertisingFailReason {
    pub fn from_u8(raw: u8) -> Option<Self> {
        match raw {
            0 => Some(Self::GattSetupFailed),
            1 => Some(Self::StartAdvertisingFailed),
            _ => None,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::GattSetupFailed => "gattSetupFailed",
            Self::StartAdvertisingFailed => "startAdvertisingFailed",
        }
    }
}

/// Result of submitting a single BT-SAR fragment to the platform BLE stack.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(i32)]
pub enum BleWriteResult {
    Accepted = 0,
    Backpressured = 1,
    Unavailable = 2,
}

/// Role of the local node inside the prototype session.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum BleRole {
    Host,
    Client,
}

/// Whether this node acts as BLE Peripheral (GATT Server) or Central (GATT Client).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum BleGattRole {
    Peripheral,
    Central,
}

impl BleGattRole {
    pub fn for_session(role: BleRole, topology: BleTopology) -> Self {
        match (role, topology) {
            (BleRole::Host, BleTopology::HostPeripheral)
            | (BleRole::Client, BleTopology::HostCentral) => Self::Peripheral,
            (BleRole::Host, BleTopology::HostCentral)
            | (BleRole::Client, BleTopology::HostPeripheral) => Self::Central,
        }
    }

    /// Which characteristic carries outbound writes/notifications from this node,
    /// and which carries inbound writes/notifications into this node.
    pub fn characteristic_uuids(role: BleRole, topology: BleTopology) -> (&'static str, &'static str) {
        // Outbound UUID, Inbound UUID
        match (role, topology) {
            // Direction A: Host notifies HostToClient, receives writes on ClientToHost
            (BleRole::Host, BleTopology::HostPeripheral) => {
                (CHAR_HOST_TO_CLIENT_UUID, CHAR_CLIENT_TO_HOST_UUID)
            }
            // Direction A: Client writes ClientToHost, receives notifications on HostToClient
            (BleRole::Client, BleTopology::HostPeripheral) => {
                (CHAR_CLIENT_TO_HOST_UUID, CHAR_HOST_TO_CLIENT_UUID)
            }
            // Direction B: Host writes HostToClient, receives notifications on ClientToHost
            (BleRole::Host, BleTopology::HostCentral) => {
                (CHAR_HOST_TO_CLIENT_UUID, CHAR_CLIENT_TO_HOST_UUID)
            }
            // Direction B: Client notifies ClientToHost, receives writes on HostToClient
            (BleRole::Client, BleTopology::HostCentral) => {
                (CHAR_CLIENT_TO_HOST_UUID, CHAR_HOST_TO_CLIENT_UUID)
            }
        }
    }
}

/// Hardware & permission self-check report returned by `mds-ble-proto probe`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BleProbeReport {
    pub platform: String,
    pub backend: String,
    pub adapter_state: BleAdapterState,
    pub adapter_name: Option<String>,
    pub adapter_address: Option<String>,
    pub supports_central: bool,
    pub supports_peripheral: bool,
    pub supports_unicast_notify: bool,
    pub can_host_direction_a: bool,
    pub can_join_direction_a: bool,
    pub can_host_direction_b: bool,
    pub can_join_direction_b: bool,
    pub bluez_version: Option<String>,
    pub dbus_policy_note: Option<String>,
    pub gpl_libraries_linked: Vec<String>,
    pub detail: String,
}

/// Asynchronous events emitted from platform BLE I/O to the Swift DSCore engine.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BlePlatformEvent {
    AdapterStateChanged(BleAdapterState),
    PeerDiscovered {
        peer_id: u64,
        meta_bytes: Vec<u8>,
        rssi: Option<i16>,
    },
    PeerConnected {
        peer_id: u64,
        mtu_payload: i32,
    },
    PeerDisconnected {
        peer_id: u64,
        reason: String,
    },
    FragmentReceived {
        peer_id: u64,
        bytes: Vec<u8>,
    },
    ReadyToWrite {
        peer_id: u64,
    },
    /// Scanning stopped on the platform and will not auto-restart, while adapter is still `PoweredOn` (#603).
    /// Upper layer must clear its "scanning" state rather than showing a fake active scan.
    ScanningStopped {
        reason: BleScanStopReason,
    },
    /// Advertising failed asynchronously after `start_advertising` had returned `true` (#593).
    /// Upper layer must clear its `advertisedUUID` state (and fail an in-flight join if one is pending).
    AdvertisingFailed {
        reason: BleAdvertisingFailReason,
    },
    Log(String),
}

/// Platform BLE driver interface implemented by macOS / Linux / Windows backends.
pub trait BlePlatformBackend: Send + Sync {
    fn adapter_state(&self) -> BleAdapterState;
    fn can_actively_disconnect_peer(&self) -> bool;
    fn start_advertising(&self, service_uuid: &str, meta_bytes: &[u8]) -> bool;
    fn stop_advertising(&self);
    fn start_scanning(&self, service_uuid: &str) -> bool;
    fn stop_scanning(&self);
    fn open_link(&self, peer_id: u64) -> bool;
    fn close_link(&self, peer_id: u64);
    fn write_fragment(&self, peer_id: u64, fragment: &[u8]) -> BleWriteResult;
    fn negotiated_mtu_payload(&self, peer_id: u64) -> i32;
    fn shutdown(&self);
}

/// Clamp raw ATT MTU (e.g. 23..517) into safe GATT write/notify payload limit (20..512).
pub fn clamp_att_mtu_to_payload(att_mtu: usize) -> i32 {
    let payload = att_mtu.saturating_sub(3);
    payload.clamp(20, 512) as i32
}

/// Clamp a pre-computed payload limit (e.g. CoreBluetooth `maximumUpdateValueLength`) into 20..512.
pub fn clamp_payload_limit(payload: usize) -> i32 {
    payload.clamp(20, 512) as i32
}

/// Percentile summary (P50 / P95 / P99 / Max) for Stage P1 latency & discovery measurements.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LatencySummary {
    pub count: usize,
    pub min_ms: f64,
    pub p50_ms: f64,
    pub p95_ms: f64,
    pub p99_ms: f64,
    pub max_ms: f64,
    pub mean_ms: f64,
}

impl LatencySummary {
    pub fn from_samples_ms(samples: &[f64]) -> Option<Self> {
        let mut valid: Vec<f64> = samples
            .iter()
            .copied()
            .filter(|v| v.is_finite() && *v >= 0.0)
            .collect();
        if valid.is_empty() {
            return None;
        }
        valid.sort_by(|a, b| a.total_cmp(b));
        let count = valid.len();
        let mean_ms = valid.iter().sum::<f64>() / (count as f64);
        Some(Self {
            count,
            min_ms: valid[0],
            p50_ms: percentile_sorted(&valid, 0.50),
            p95_ms: percentile_sorted(&valid, 0.95),
            p99_ms: percentile_sorted(&valid, 0.99),
            max_ms: valid[count - 1],
            mean_ms,
        })
    }
}

fn percentile_sorted(sorted: &[f64], p: f64) -> f64 {
    let idx = ((sorted.len() as f64) * p).ceil() as usize;
    let clamped = idx.saturating_sub(1).min(sorted.len() - 1);
    sorted[clamped]
}

impl fmt::Display for LatencySummary {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "n={} min={:.2}ms p50={:.2}ms p95={:.2}ms p99={:.2}ms max={:.2}ms mean={:.2}ms",
            self.count, self.min_ms, self.p50_ms, self.p95_ms, self.p99_ms, self.max_ms, self.mean_ms
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gatt_role_and_characteristic_mapping_matches_adr_0030() {
        assert_eq!(
            BleGattRole::for_session(BleRole::Host, BleTopology::HostPeripheral),
            BleGattRole::Peripheral
        );
        assert_eq!(
            BleGattRole::for_session(BleRole::Client, BleTopology::HostPeripheral),
            BleGattRole::Central
        );
        assert_eq!(
            BleGattRole::for_session(BleRole::Host, BleTopology::HostCentral),
            BleGattRole::Central
        );
        assert_eq!(
            BleGattRole::for_session(BleRole::Client, BleTopology::HostCentral),
            BleGattRole::Peripheral
        );
        // Host always sends on HostToClient and receives on ClientToHost regardless of BLE direction.
        for topo in [BleTopology::HostPeripheral, BleTopology::HostCentral] {
            assert_eq!(
                BleGattRole::characteristic_uuids(BleRole::Host, topo),
                (CHAR_HOST_TO_CLIENT_UUID, CHAR_CLIENT_TO_HOST_UUID)
            );
            assert_eq!(
                BleGattRole::characteristic_uuids(BleRole::Client, topo),
                (CHAR_CLIENT_TO_HOST_UUID, CHAR_HOST_TO_CLIENT_UUID)
            );
        }
    }

    #[test]
    fn advertising_fail_reason_codes_are_stable_and_reject_unknown_values() {
        assert_eq!(BleAdvertisingFailReason::from_u8(0), Some(BleAdvertisingFailReason::GattSetupFailed));
        assert_eq!(BleAdvertisingFailReason::from_u8(1), Some(BleAdvertisingFailReason::StartAdvertisingFailed));
        assert_eq!(BleAdvertisingFailReason::from_u8(2), None);
        assert_ne!(BleAdvertisingFailReason::GattSetupFailed.label(), BleAdvertisingFailReason::StartAdvertisingFailed.label());
    }

    #[test]
    fn scan_stop_reason_codes_are_stable_and_reject_unknown_values() {
        assert_eq!(BleScanStopReason::from_u8(0), Some(BleScanStopReason::RestartBudgetExhausted));
        assert_eq!(BleScanStopReason::from_u8(1), Some(BleScanStopReason::AbnormalStop));
        assert_eq!(BleScanStopReason::from_u8(2), None);
        assert_eq!(BleScanStopReason::RestartBudgetExhausted as u8, 0);
        assert_eq!(BleScanStopReason::AbnormalStop as u8, 1);
        assert_ne!(BleScanStopReason::RestartBudgetExhausted.label(), BleScanStopReason::AbnormalStop.label());
    }

    #[test]
    fn mtu_clamping_respects_ble_gatt_bounds() {
        assert_eq!(clamp_att_mtu_to_payload(23), 20);
        assert_eq!(clamp_att_mtu_to_payload(10), 20);
        assert_eq!(clamp_att_mtu_to_payload(247), 244);
        assert_eq!(clamp_att_mtu_to_payload(517), 512);
        assert_eq!(clamp_att_mtu_to_payload(1024), 512);
        assert_eq!(clamp_payload_limit(0), 20);
        assert_eq!(clamp_payload_limit(244), 244);
        assert_eq!(clamp_payload_limit(600), 512);
    }

    #[test]
    fn latency_summary_calculates_exact_percentiles() {
        assert!(LatencySummary::from_samples_ms(&[]).is_none());
        let samples: Vec<f64> = (1..=100).map(|n| n as f64).collect();
        let s = LatencySummary::from_samples_ms(&samples).unwrap();
        assert_eq!(s.count, 100);
        assert_eq!(s.min_ms, 1.0);
        assert_eq!(s.p50_ms, 50.0);
        assert_eq!(s.p95_ms, 95.0);
        assert_eq!(s.p99_ms, 99.0);
        assert_eq!(s.max_ms, 100.0);
    }

    #[test]
    fn dbus_dropin_policy_template_is_minimal_and_rootless() {
        let manifest = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        let policy = std::fs::read_to_string(
            manifest.join("packaging/org.ghfrc.matchsticks-ble.conf"),
        )
        .expect("D-Bus policy template must exist");
        assert!(policy.contains("group=\"bluetooth\""));
        assert!(policy.contains("org.bluez.GattCharacteristic1"));
        assert!(policy.contains("org.bluez.LEAdvertisement1"));
        assert!(policy.contains("org.freedesktop.DBus.ObjectManager"));
        // Must never grant org.bluez ownership to non-root users.
        assert!(!policy.contains("own=\"org.bluez\""));
    }

    #[test]
    fn cargo_manifest_never_references_gpl_bluetooth_libraries() {
        let manifest = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        let toml = std::fs::read_to_string(manifest.join("Cargo.toml")).unwrap();
        let lower = toml.to_ascii_lowercase();
        for forbidden in ["bluer", "libbluetooth", "libdbus", "bluez-sys", "dbus-sys"] {
            assert!(
                !lower.contains(forbidden),
                "Cargo.toml must never depend on {forbidden} (ADR-0030 §3)"
            );
        }
    }
}
