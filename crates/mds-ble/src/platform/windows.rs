//! Windows WinRT `Windows.Devices.Bluetooth` backend (MIT OR Apache-2.0 via `windows` 0.62).
//!
//! Works in unpackaged Win32 desktop processes (no MSIX/Store manifest required):
//! - Probes `BluetoothAdapter::GetDefaultAsync` (`IsLowEnergySupported`, `IsPeripheralRoleSupported`)
//!   and `Radio::State`.
//! - Central mode: `BluetoothLEAdvertisementWatcher` (128-bit Service UUID) + `BluetoothLEDevice`
//!   + `GattSession::MaxPduSize` + `WriteValueWithResultAsync` + `ValueChanged`.
//! - Peripheral mode: `GattServiceProvider` + `GattLocalCharacteristic` + strict 2-argument unicast
//!   `NotifyValueAsync(buf, &target_client)`.

use crate::{
    clamp_att_mtu_to_payload, BleAdapterState, BleGattRole, BlePlatformBackend, BlePlatformEvent,
    BleProbeReport, BleRole, BleTopology, BleWriteResult, CHAR_ROOM_META_UUID,
};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};
use windows::core::GUID;
use windows::Devices::Bluetooth::Advertisement::{
    BluetoothLEAdvertisementWatcher, BluetoothLEScanningMode,
};
use windows::Devices::Bluetooth::GenericAttributeProfile::{
    GattCharacteristic, GattCharacteristicProperties, GattCommunicationStatus,
    GattLocalCharacteristic, GattLocalCharacteristicParameters, GattProtectionLevel,
    GattServiceProvider, GattServiceProviderAdvertisingParameters, GattSession,
    GattSubscribedClient, GattWriteOption,
};
use windows::Devices::Bluetooth::{BluetoothAdapter, BluetoothConnectionStatus, BluetoothLEDevice};
use windows::Devices::Radios::RadioState;
use windows::Foundation::TypedEventHandler;
use windows::Storage::Streams::{DataReader, DataWriter};

fn parse_guid(uuid_str: &str) -> Result<GUID, String> {
    let hex: String = uuid_str.chars().filter(|c| *c != '-').collect();
    if hex.len() != 32 {
        return Err(format!("invalid UUID length: {uuid_str}"));
    }
    let d1 = u32::from_str_radix(&hex[0..8], 16).map_err(|e| e.to_string())?;
    let d2 = u16::from_str_radix(&hex[8..12], 16).map_err(|e| e.to_string())?;
    let d3 = u16::from_str_radix(&hex[12..16], 16).map_err(|e| e.to_string())?;
    let mut d4 = [0u8; 8];
    for i in 0..8 {
        d4[i] = u8::from_str_radix(&hex[16 + i * 2..18 + i * 2], 16).map_err(|e| e.to_string())?;
    }
    Ok(GUID::from_values(d1, d2, d3, d4))
}

fn buffer_from_slice(bytes: &[u8]) -> Result<windows::Storage::Streams::IBuffer, String> {
    let writer = DataWriter::new().map_err(|e| e.to_string())?;
    writer.WriteBytes(bytes).map_err(|e| e.to_string())?;
    writer.DetachBuffer().map_err(|e| e.to_string())
}

fn slice_from_buffer(buf: &windows::Storage::Streams::IBuffer) -> Result<Vec<u8>, String> {
    let len = buf.Length().map_err(|e| e.to_string())? as usize;
    let reader = DataReader::FromBuffer(buf).map_err(|e| e.to_string())?;
    let mut out = vec![0u8; len];
    if len > 0 {
        reader.ReadBytes(&mut out).map_err(|e| e.to_string())?;
    }
    Ok(out)
}

pub fn probe() -> BleProbeReport {
    let probe_res: Result<(u64, bool, bool, BleAdapterState), String> = (|| {
        let adapter = BluetoothAdapter::GetDefaultAsync()
            .map_err(|e| format!("BluetoothAdapter::GetDefaultAsync failed: {e}"))?
            .get()
            .map_err(|e| format!("GetDefaultAsync wait failed: {e}"))?;
        let le_ok = adapter.IsLowEnergySupported().unwrap_or(false);
        let periph_ok = adapter.IsPeripheralRoleSupported().unwrap_or(false);
        let addr = adapter.BluetoothAddress().unwrap_or(0);
        let radio_state = adapter
            .GetRadioAsync()
            .ok()
            .and_then(|op| op.get().ok())
            .and_then(|r| r.State().ok())
            .map(|st| match st {
                RadioState::On => BleAdapterState::PoweredOn,
                RadioState::Off | RadioState::Disabled => BleAdapterState::PoweredOff,
                _ => BleAdapterState::Unsupported,
            })
            .unwrap_or(if le_ok {
                BleAdapterState::PoweredOn
            } else {
                BleAdapterState::Unsupported
            });
        Ok((addr, le_ok, periph_ok, radio_state))
    })();

    match probe_res {
        Ok((addr, le_ok, periph_ok, state)) => {
            let powered = state == BleAdapterState::PoweredOn;
            let addr_str = format!(
                "{:02X}:{:02X}:{:02X}:{:02X}:{:02X}:{:02X}",
                (addr >> 40) & 0xFF,
                (addr >> 32) & 0xFF,
                (addr >> 24) & 0xFF,
                (addr >> 16) & 0xFF,
                (addr >> 8) & 0xFF,
                addr & 0xFF
            );
            BleProbeReport {
                platform: "windows".to_owned(),
                backend: "WinRT Windows.Devices.Bluetooth (windows 0.62)".to_owned(),
                adapter_state: if le_ok {
                    state
                } else {
                    BleAdapterState::Unsupported
                },
                adapter_name: Some("Windows BluetoothAdapter".to_owned()),
                adapter_address: Some(addr_str),
                supports_central: le_ok,
                supports_peripheral: le_ok && periph_ok,
                supports_unicast_notify: le_ok && periph_ok,
                can_host_direction_a: powered && le_ok && periph_ok,
                can_join_direction_a: powered && le_ok,
                can_host_direction_b: powered && le_ok,
                can_join_direction_b: powered && le_ok && periph_ok,
                bluez_version: None,
                dbus_policy_note: None,
                gpl_libraries_linked: vec![],
                detail: format!("IsLowEnergySupported={le_ok} IsPeripheralRoleSupported={periph_ok}"),
            }
        }
        Err(err) => BleProbeReport {
            platform: "windows".to_owned(),
            backend: "WinRT Windows.Devices.Bluetooth (windows 0.62)".to_owned(),
            adapter_state: BleAdapterState::Unsupported,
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
            detail: err,
        },
    }
}

struct WinCentralPeer {
    device: BluetoothLEDevice,
    write_char: GattCharacteristic,
    notify_char: GattCharacteristic,
    mtu_payload: i32,
}

struct WinState {
    adapter_state: BleAdapterState,
    provider: Option<GattServiceProvider>,
    notify_local: Option<GattLocalCharacteristic>,
    subscribed_clients: HashMap<u64, (GattSubscribedClient, i32)>,
    watcher: Option<BluetoothLEAdvertisementWatcher>,
    central_peers: HashMap<u64, WinCentralPeer>,
    addr_to_peer: HashMap<u64, u64>,
}

pub struct WindowsBleBackend {
    is_peripheral: bool,
    outbound_uuid: String,
    inbound_uuid: String,
    state: Arc<Mutex<WinState>>,
    next_peer_id: Arc<AtomicU64>,
    events: Sender<BlePlatformEvent>,
}

unsafe impl Send for WindowsBleBackend {}
unsafe impl Sync for WindowsBleBackend {}

impl WindowsBleBackend {
    pub fn new(
        role: BleRole,
        topology: BleTopology,
        events: Sender<BlePlatformEvent>,
    ) -> Result<Arc<Self>, String> {
        let gatt_role = BleGattRole::for_session(role, topology);
        let is_peripheral = gatt_role == BleGattRole::Peripheral;
        let (outbound_uuid, inbound_uuid) = BleGattRole::characteristic_uuids(role, topology);
        let rep = probe();
        Ok(Arc::new(Self {
            is_peripheral,
            outbound_uuid: outbound_uuid.to_owned(),
            inbound_uuid: inbound_uuid.to_owned(),
            state: Arc::new(Mutex::new(WinState {
                adapter_state: rep.adapter_state,
                provider: None,
                notify_local: None,
                subscribed_clients: HashMap::new(),
                watcher: None,
                central_peers: HashMap::new(),
                addr_to_peer: HashMap::new(),
            })),
            next_peer_id: Arc::new(AtomicU64::new(10)),
            events,
        }))
    }
}

impl BlePlatformBackend for WindowsBleBackend {
    fn adapter_state(&self) -> BleAdapterState {
        self.state.lock().unwrap().adapter_state
    }

    fn can_actively_disconnect_peer(&self) -> bool {
        // Windows GattServiceProvider cannot forcibly disconnect a single Central; Central can Close() BluetoothLEDevice.
        !self.is_peripheral
    }

    fn start_advertising(&self, service_uuid: &str, meta_bytes: &[u8]) -> bool {
        if !self.is_peripheral {
            return false;
        }
        let Ok(svc_guid) = parse_guid(service_uuid) else {
            return false;
        };
        let Ok(meta_guid) = parse_guid(CHAR_ROOM_META_UUID) else {
            return false;
        };
        let Ok(in_guid) = parse_guid(&self.inbound_uuid) else {
            return false;
        };
        let Ok(out_guid) = parse_guid(&self.outbound_uuid) else {
            return false;
        };

        let setup: Result<(), String> = (|| {
            let result = GattServiceProvider::CreateAsync(svc_guid)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?;
            let provider = result.ServiceProvider().map_err(|e| e.to_string())?;
            let service = provider.Service().map_err(|e| e.to_string())?;

            // RoomMeta Read characteristic
            let meta_params = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            meta_params
                .SetCharacteristicProperties(GattCharacteristicProperties::Read)
                .map_err(|e| e.to_string())?;
            meta_params
                .SetReadProtectionLevel(GattProtectionLevel::Plain)
                .map_err(|e| e.to_string())?;
            let meta_buf = buffer_from_slice(meta_bytes)?;
            meta_params
                .SetStaticValue(&meta_buf)
                .map_err(|e| e.to_string())?;
            service
                .CreateCharacteristicAsync(meta_guid, &meta_params)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?;

            // Inbound Write characteristic
            let in_params = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            in_params
                .SetCharacteristicProperties(
                    GattCharacteristicProperties::Write
                        | GattCharacteristicProperties::WriteWithoutResponse,
                )
                .map_err(|e| e.to_string())?;
            in_params
                .SetWriteProtectionLevel(GattProtectionLevel::Plain)
                .map_err(|e| e.to_string())?;
            let in_char = service
                .CreateCharacteristicAsync(in_guid, &in_params)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?
                .Characteristic()
                .map_err(|e| e.to_string())?;

            let ev_write = self.events.clone();
            in_char
                .WriteRequested(&TypedEventHandler::new(
                    move |_sender: &Option<GattLocalCharacteristic>,
                          args: &Option<windows::Devices::Bluetooth::GenericAttributeProfile::GattWriteRequestedEventArgs>| {
                        if let Some(a) = args {
                            if let Ok(req) = a.GetRequestAsync().and_then(|op| op.get()) {
                                if let Ok(buf) = req.Value() {
                                    if let Ok(bytes) = slice_from_buffer(&buf) {
                                        let peer_id = a
                                            .Session()
                                            .ok()
                                            .and_then(|s| s.DeviceId().ok())
                                            .and_then(|d| d.Id().ok())
                                            .map(|id| {
                                                let mut h: u64 = 14695981039346656037;
                                                for b in id.to_string().as_bytes() {
                                                    h ^= *b as u64;
                                                    h = h.wrapping_mul(1099511628211);
                                                }
                                                h.max(10)
                                            })
                                            .unwrap_or(10);
                                        let _ = ev_write.send(BlePlatformEvent::FragmentReceived {
                                            peer_id,
                                            bytes,
                                        });
                                    }
                                }
                                if req.Option().ok() == Some(GattWriteOption::WriteWithResponse) {
                                    let _ = req.Respond();
                                }
                            }
                        }
                        Ok(())
                    },
                ))
                .map_err(|e| e.to_string())?;

            // Outbound Notify characteristic (strict per-client unicast)
            let out_params = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            out_params
                .SetCharacteristicProperties(GattCharacteristicProperties::Notify)
                .map_err(|e| e.to_string())?;
            out_params
                .SetReadProtectionLevel(GattProtectionLevel::Plain)
                .map_err(|e| e.to_string())?;
            let out_char = service
                .CreateCharacteristicAsync(out_guid, &out_params)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?
                .Characteristic()
                .map_err(|e| e.to_string())?;

            let st_sub = Arc::clone(&self.state);
            let ev_sub = self.events.clone();
            out_char
                .SubscribedClientsChanged(&TypedEventHandler::new(
                    move |sender: &Option<GattLocalCharacteristic>, _| {
                        if let Some(ch) = sender {
                            if let Ok(list) = ch.SubscribedClients() {
                                let mut seen = Vec::new();
                                for client in list {
                                    let pid = client
                                        .Session()
                                        .ok()
                                        .and_then(|s| s.DeviceId().ok())
                                        .and_then(|d| d.Id().ok())
                                        .map(|id| {
                                            let mut h: u64 = 14695981039346656037;
                                            for b in id.to_string().as_bytes() {
                                                h ^= *b as u64;
                                                h = h.wrapping_mul(1099511628211);
                                            }
                                            h.max(10)
                                        })
                                        .unwrap_or(10);
                                    let mtu = client
                                        .Session()
                                        .ok()
                                        .and_then(|s| s.MaxPduSize().ok())
                                        .map(|p| clamp_att_mtu_to_payload(p as usize))
                                        .unwrap_or(20);
                                    seen.push((pid, client, mtu));
                                }
                                let mut guard = st_sub.lock().unwrap();
                                let mut current_ids = std::collections::HashSet::new();
                                for (pid, client, mtu) in seen {
                                    current_ids.insert(pid);
                                    if !guard.subscribed_clients.contains_key(&pid) {
                                        guard.subscribed_clients.insert(pid, (client, mtu));
                                        let _ = ev_sub.send(BlePlatformEvent::PeerConnected {
                                            peer_id: pid,
                                            mtu_payload: mtu,
                                        });
                                    }
                                }
                                let removed: Vec<u64> = guard
                                    .subscribed_clients
                                    .keys()
                                    .copied()
                                    .filter(|pid| !current_ids.contains(pid))
                                    .collect();
                                for pid in removed {
                                    guard.subscribed_clients.remove(&pid);
                                    let _ = ev_sub.send(BlePlatformEvent::PeerDisconnected {
                                        peer_id: pid,
                                        reason: "WinRT SubscribedClientsChanged removed client".to_owned(),
                                    });
                                }
                            }
                        }
                        Ok(())
                    },
                ))
                .map_err(|e| e.to_string())?;

            let adv_params =
                GattServiceProviderAdvertisingParameters::new().map_err(|e| e.to_string())?;
            adv_params.SetIsConnectable(true).map_err(|e| e.to_string())?;
            adv_params
                .SetIsDiscoverable(true)
                .map_err(|e| e.to_string())?;
            provider
                .StartAdvertisingWithParameters(&adv_params)
                .map_err(|e| e.to_string())?;

            let mut guard = self.state.lock().unwrap();
            guard.provider = Some(provider);
            guard.notify_local = Some(out_char);
            Ok(())
        })();

        if let Err(e) = setup {
            let _ = self.events.send(BlePlatformEvent::Log(format!(
                "Windows StartAdvertising failed: {e}"
            )));
            false
        } else {
            true
        }
    }

    fn stop_advertising(&self) {
        let guard = self.state.lock().unwrap();
        // Stop BLE advertisement only; keep GattServiceProvider & subscribed clients alive
        // for active links (essential for Direction B after host connects).
        if let Some(p) = guard.provider.as_ref() {
            let _ = p.StopAdvertising();
        }
    }

    fn start_scanning(&self, service_uuid: &str) -> bool {
        if self.is_peripheral {
            return false;
        }
        let Ok(target_guid) = parse_guid(service_uuid) else {
            return false;
        };
        let Ok(meta_guid) = parse_guid(CHAR_ROOM_META_UUID) else {
            return false;
        };
        let Ok(out_guid) = parse_guid(&self.outbound_uuid) else {
            return false;
        };
        let Ok(in_guid) = parse_guid(&self.inbound_uuid) else {
            return false;
        };

        let setup: Result<(), String> = (|| {
            let watcher = BluetoothLEAdvertisementWatcher::new().map_err(|e| e.to_string())?;
            watcher
                .SetScanningMode(BluetoothLEScanningMode::Active)
                .map_err(|e| e.to_string())?;
            let filter = watcher.AdvertisementFilter().map_err(|e| e.to_string())?;
            let adv = filter.Advertisement().map_err(|e| e.to_string())?;
            adv.ServiceUuids()
                .map_err(|e| e.to_string())?
                .Append(target_guid)
                .map_err(|e| e.to_string())?;

            let st_w = Arc::clone(&self.state);
            let next_id = Arc::clone(&self.next_peer_id);
            let ev_w = self.events.clone();
            watcher
                .Received(&TypedEventHandler::new(
                    move |_w: &Option<BluetoothLEAdvertisementWatcher>,
                          args: &Option<windows::Devices::Bluetooth::Advertisement::BluetoothLEAdvertisementReceivedEventArgs>| {
                        let Some(a) = args else { return Ok(()) };
                        let Ok(addr) = a.BluetoothAddress() else { return Ok(()) };
                        let rssi = a.RawSignalStrengthInDBm().ok();
                        let peer_id = {
                            let mut guard = st_w.lock().unwrap();
                            if guard.addr_to_peer.contains_key(&addr) {
                                return Ok(());
                            }
                            let id = next_id.fetch_add(1, Ordering::Relaxed);
                            guard.addr_to_peer.insert(addr, id);
                            id
                        };

                        if let Ok(dev) = BluetoothLEDevice::FromBluetoothAddressAsync(addr)
                            .and_then(|op| op.get())
                        {
                            if let Ok(svcs) = dev
                                .GetGattServicesForUuidAsync(target_guid)
                                .and_then(|op| op.get())
                            {
                                if let Ok(list) = svcs.Services() {
                                    if let Ok(svc) = list.GetAt(0) {
                                        let mtu_payload = dev
                                            .BluetoothDeviceId()
                                            .ok()
                                            .and_then(|id| GattSession::FromDeviceIdAsync(&id).ok())
                                            .and_then(|op| op.get().ok())
                                            .and_then(|s| s.MaxPduSize().ok())
                                            .map(|p| clamp_att_mtu_to_payload(p as usize))
                                            .unwrap_or(20);
                                        let meta_c = svc
                                            .GetCharacteristicsForUuidAsync(meta_guid)
                                            .and_then(|op| op.get())
                                            .ok()
                                            .and_then(|r| r.Characteristics().ok())
                                            .and_then(|c| c.GetAt(0).ok());
                                        let write_c = svc
                                            .GetCharacteristicsForUuidAsync(out_guid)
                                            .and_then(|op| op.get())
                                            .ok()
                                            .and_then(|r| r.Characteristics().ok())
                                            .and_then(|c| c.GetAt(0).ok());
                                        let notify_c = svc
                                            .GetCharacteristicsForUuidAsync(in_guid)
                                            .and_then(|op| op.get())
                                            .ok()
                                            .and_then(|r| r.Characteristics().ok())
                                            .and_then(|c| c.GetAt(0).ok());

                                        if let (Some(mc), Some(wc), Some(nc)) = (meta_c, write_c, notify_c) {
                                            if let Ok(read_res) = mc.ReadValueAsync().and_then(|op| op.get()) {
                                                if let Ok(buf) = read_res.Value() {
                                                    if let Ok(meta_bytes) = slice_from_buffer(&buf) {
                                                        st_w.lock().unwrap().central_peers.insert(
                                                            peer_id,
                                                            WinCentralPeer {
                                                                device: dev,
                                                                write_char: wc,
                                                                notify_char: nc,
                                                                mtu_payload,
                                                            },
                                                        );
                                                        let _ = ev_w.send(BlePlatformEvent::PeerDiscovered {
                                                            peer_id,
                                                            meta_bytes,
                                                            rssi,
                                                        });
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        Ok(())
                    },
                ))
                .map_err(|e| e.to_string())?;
            watcher.Start().map_err(|e| e.to_string())?;
            self.state.lock().unwrap().watcher = Some(watcher);
            Ok(())
        })();

        setup.is_ok()
    }

    fn stop_scanning(&self) {
        let mut guard = self.state.lock().unwrap();
        if let Some(w) = guard.watcher.take() {
            let _ = w.Stop();
        }
    }

    fn open_link(&self, peer_id: u64) -> bool {
        let guard = self.state.lock().unwrap();
        let Some(peer) = guard.central_peers.get(&peer_id) else {
            return false;
        };
        let ev_n = self.events.clone();
        let _ = peer.notify_char.ValueChanged(&TypedEventHandler::new(
            move |_ch: &Option<GattCharacteristic>,
                  args: &Option<windows::Devices::Bluetooth::GenericAttributeProfile::GattValueChangedEventArgs>| {
                if let Some(a) = args {
                    if let Ok(buf) = a.CharacteristicValue() {
                        if let Ok(bytes) = slice_from_buffer(&buf) {
                            let _ = ev_n.send(BlePlatformEvent::FragmentReceived { peer_id, bytes });
                        }
                    }
                }
                Ok(())
            },
        ));
        let ev_d = self.events.clone();
        let _ = peer.device.ConnectionStatusChanged(&TypedEventHandler::new(
            move |dev: &Option<BluetoothLEDevice>, _| {
                if let Some(d) = dev {
                    if d.ConnectionStatus().ok() == Some(BluetoothConnectionStatus::Disconnected) {
                        let _ = ev_d.send(BlePlatformEvent::PeerDisconnected {
                            peer_id,
                            reason: "WinRT ConnectionStatusChanged(Disconnected)".to_owned(),
                        });
                    }
                }
                Ok(())
            },
        ));
        let ok = peer
            .notify_char
            .WriteClientCharacteristicConfigurationDescriptorAsync(
                windows::Devices::Bluetooth::GenericAttributeProfile::GattClientCharacteristicConfigurationDescriptorValue::Notify,
            )
            .and_then(|op| op.get())
            .map(|st| st == GattCommunicationStatus::Success)
            .unwrap_or(false);
        let mtu_payload = peer.mtu_payload;
        drop(guard);
        if ok {
            let _ = self.events.send(BlePlatformEvent::PeerConnected {
                peer_id,
                mtu_payload,
            });
        }
        ok
    }

    fn close_link(&self, peer_id: u64) {
        let mut guard = self.state.lock().unwrap();
        if self.is_peripheral {
            guard.subscribed_clients.remove(&peer_id);
        } else if let Some(peer) = guard.central_peers.remove(&peer_id) {
            let _ = peer.device.Close();
        }
    }

    fn write_fragment(&self, peer_id: u64, fragment: &[u8]) -> BleWriteResult {
        let Ok(buf) = buffer_from_slice(fragment) else {
            return BleWriteResult::Unavailable;
        };
        let guard = self.state.lock().unwrap();
        if self.is_peripheral {
            let (Some(ch), Some((client, _))) =
                (&guard.notify_local, guard.subscribed_clients.get(&peer_id))
            else {
                return BleWriteResult::Unavailable;
            };
            // Strict 2-argument unicast NotifyValueForSubscribedClientAsync: never notifies other clients.
            let ok = ch
                .NotifyValueForSubscribedClientAsync(&buf, client)
                .and_then(|op| op.get())
                .map(|r| r.Status().ok() == Some(GattCommunicationStatus::Success))
                .unwrap_or(false);
            if ok {
                BleWriteResult::Accepted
            } else {
                BleWriteResult::Unavailable
            }
        } else {
            let Some(peer) = guard.central_peers.get(&peer_id) else {
                return BleWriteResult::Unavailable;
            };
            let ok = peer
                .write_char
                .WriteValueWithResultAsync(&buf)
                .and_then(|op| op.get())
                .map(|r| r.Status().ok() == Some(GattCommunicationStatus::Success))
                .unwrap_or(false);
            if ok {
                BleWriteResult::Accepted
            } else {
                BleWriteResult::Unavailable
            }
        }
    }

    fn negotiated_mtu_payload(&self, peer_id: u64) -> i32 {
        let guard = self.state.lock().unwrap();
        if self.is_peripheral {
            guard
                .subscribed_clients
                .get(&peer_id)
                .map(|(_, mtu)| *mtu)
                .unwrap_or(20)
        } else {
            guard
                .central_peers
                .get(&peer_id)
                .map(|p| p.mtu_payload)
                .unwrap_or(20)
        }
    }

    fn shutdown(&self) {
        self.stop_scanning();
        let mut guard = self.state.lock().unwrap();
        if let Some(p) = guard.provider.take() {
            let _ = p.StopAdvertising();
        }
        guard.notify_local = None;
        guard.subscribed_clients.clear();
        for (_, peer) in guard.central_peers.drain() {
            let _ = peer.device.Close();
        }
        guard.addr_to_peer.clear();
    }
}
