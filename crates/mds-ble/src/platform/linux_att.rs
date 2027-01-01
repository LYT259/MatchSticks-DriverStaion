//! Pure-Rust Linux L2CAP LE ATT (`AF_BLUETOOTH` / `SOCK_SEQPACKET` / `BTPROTO_L2CAP` / `cid=4`)
//! GATT client for MatchSticks Driver Station (#683).
//!
//! Why this module exists:
//! - Stock Linux BlueZ 5.85 (`ControllerMode=dual`, `Experimental=false`) has no `Bearer.LE1.Connect`,
//!   no `PreferredBearer`, and no `Adapter1.ConnectDevice`. Calling `Device1.Connect()` against a
//!   dual-mode macOS CoreBluetooth peripheral with a public address causes BlueZ to pick Classic
//!   BR/EDR and fail with `br-connection-key-missing`.
//! - Opening a non-root kernel `AF_BLUETOOTH` / `SOCK_SEQPACKET` / `BTPROTO_L2CAP` socket on fixed
//!   channel `ATT_CID = 4` with `BDADDR_LE_PUBLIC (1)` or `BDADDR_LE_RANDOM (2)` bypasses BlueZ's
//!   BR/EDR bearer selector directly over the Linux kernel Bluetooth subsystem: zero root, zero
//!   `--experimental`, zero pairing, zero `/etc/bluetooth/main.conf` edits, and zero GPL / C
//!   `libbluetooth` / `libdbus-1` dependencies (ADR-0030 §3).
//!
//! The ATT PDU encode/decode, 128-bit little-endian UUID matching, dual-role inbound ATT responder,
//! and `SockAddrL2` layout definitions are platform-independent so unit tests run on macOS, Windows,
//! and Linux. Only kernel socket I/O and the active `poll()` reader thread are `#[cfg(target_os = "linux")]`.

/// Linux kernel `AF_BLUETOOTH` address family (`<sys/socket.h>`).
pub const AF_BLUETOOTH: u16 = 31;
/// Linux kernel `BTPROTO_L2CAP` protocol number (`<bluetooth/bluetooth.h>`).
pub const BTPROTO_L2CAP: i32 = 0;
/// Bluetooth Core Spec fixed L2CAP channel ID for Attribute Protocol (ATT).
pub const ATT_CID: u16 = 4;
/// Linux kernel `SOL_BLUETOOTH` socket option level.
pub const SOL_BLUETOOTH: i32 = 274;
/// Linux kernel `BT_SECURITY` socket option.
pub const BT_SECURITY: i32 = 4;
/// No encryption/pairing required (`BT_SECURITY_LOW = 1`).
pub const BT_SECURITY_LOW: u8 = 1;

/// Default BLE ATT_MTU (20-byte GATT value payload).
pub const ATT_DEFAULT_MTU: u16 = 23;
/// Preferred ATT_MTU matching CoreBluetooth / BlueZ 512-byte payload cap (`clamp_att_mtu_to_payload(517) == 512`).
pub const ATT_PREFERRED_MTU: u16 = 517;

// ATT Opcodes (Bluetooth Core Spec Vol 3, Part F §3.4).
pub const ATT_OP_ERROR_RSP: u8 = 0x01;
pub const ATT_OP_MTU_REQ: u8 = 0x02;
pub const ATT_OP_MTU_RSP: u8 = 0x03;
pub const ATT_OP_FIND_INFO_REQ: u8 = 0x04;
pub const ATT_OP_FIND_INFO_RSP: u8 = 0x05;
pub const ATT_OP_FIND_BY_TYPE_VALUE_REQ: u8 = 0x06;
pub const ATT_OP_FIND_BY_TYPE_VALUE_RSP: u8 = 0x07;
pub const ATT_OP_READ_BY_TYPE_REQ: u8 = 0x08;
pub const ATT_OP_READ_BY_TYPE_RSP: u8 = 0x09;
pub const ATT_OP_READ_REQ: u8 = 0x0A;
pub const ATT_OP_READ_RSP: u8 = 0x0B;
pub const ATT_OP_READ_BLOB_REQ: u8 = 0x0C;
pub const ATT_OP_READ_BLOB_RSP: u8 = 0x0D;
pub const ATT_OP_READ_MULTIPLE_REQ: u8 = 0x0E;
pub const ATT_OP_READ_MULTIPLE_RSP: u8 = 0x0F;
pub const ATT_OP_READ_BY_GROUP_TYPE_REQ: u8 = 0x10;
pub const ATT_OP_READ_BY_GROUP_TYPE_RSP: u8 = 0x11;
pub const ATT_OP_WRITE_REQ: u8 = 0x12;
pub const ATT_OP_WRITE_RSP: u8 = 0x13;
pub const ATT_OP_PREPARE_WRITE_REQ: u8 = 0x16;
pub const ATT_OP_PREPARE_WRITE_RSP: u8 = 0x17;
pub const ATT_OP_EXECUTE_WRITE_REQ: u8 = 0x18;
pub const ATT_OP_EXECUTE_WRITE_RSP: u8 = 0x19;
pub const ATT_OP_HANDLE_VALUE_NTF: u8 = 0x1B;
pub const ATT_OP_HANDLE_VALUE_IND: u8 = 0x1D;
pub const ATT_OP_HANDLE_VALUE_CFM: u8 = 0x1E;
pub const ATT_OP_READ_MULTIPLE_VARIABLE_REQ: u8 = 0x20;
pub const ATT_OP_READ_MULTIPLE_VARIABLE_RSP: u8 = 0x21;
pub const ATT_OP_WRITE_CMD: u8 = 0x52;

// ATT Error Codes (Bluetooth Core Spec Vol 3, Part F §3.4.1.1).
pub const ATT_ERR_INVALID_PDU: u8 = 0x04;
pub const ATT_ERR_REQUEST_NOT_SUPPORTED: u8 = 0x06;
pub const ATT_ERR_INVALID_OFFSET: u8 = 0x07;
pub const ATT_ERR_ATTRIBUTE_NOT_FOUND: u8 = 0x0A;
pub const ATT_ERR_ATTRIBUTE_NOT_LONG: u8 = 0x0B;

// Standard 16-bit GATT UUIDs.
pub const GATT_UUID_PRIMARY_SERVICE: u16 = 0x2800;
pub const GATT_UUID_CHARACTERISTIC: u16 = 0x2803;
pub const GATT_UUID_CCCD: u16 = 0x2902;

// GATT Characteristic Properties bitmask.
pub const GATT_PROP_WRITE_WITHOUT_RSP: u8 = 0x04;
pub const GATT_PROP_WRITE: u8 = 0x08;
pub const GATT_PROP_NOTIFY: u8 = 0x10;
pub const GATT_PROP_INDICATE: u8 = 0x20;

// Client Characteristic Configuration Descriptor (CCCD) bit values.
pub const CCCD_NOTIFY: u16 = 0x0001;
pub const CCCD_INDICATE: u16 = 0x0002;

/// Linux kernel Bluetooth LE address types (`<bluetooth/bluetooth.h>`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum BdAddrType {
    LePublic = 1,
    LeRandom = 2,
}

impl BdAddrType {
    /// Maps BlueZ `org.bluez.Device1.AddressType` (`"public"` / `"random"`) to kernel `l2_bdaddr_type`.
    pub fn from_bluez_address_type(addr_type: &str) -> Self {
        if addr_type.eq_ignore_ascii_case("random") {
            Self::LeRandom
        } else {
            Self::LePublic
        }
    }
}

/// Exact Linux kernel UAPI `struct sockaddr_l2` layout (`sizeof == 14`, `align == 2`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(C)]
pub struct SockAddrL2 {
    pub l2_family: u16,
    pub l2_psm: u16,
    pub l2_bdaddr: [u8; 6],
    pub l2_cid: u16,
    pub l2_bdaddr_type: u8,
}

impl SockAddrL2 {
    /// Builds a zero-padded `SockAddrL2` targeting BLE fixed channel `ATT_CID = 4`.
    pub fn new_le_att(bdaddr: [u8; 6], bdaddr_type: BdAddrType) -> Self {
        // Zero-initialize so the 1-byte trailing alignment padding is deterministically zero.
        let mut sa: Self = unsafe { std::mem::zeroed() };
        sa.l2_family = AF_BLUETOOTH;
        sa.l2_psm = 0u16.to_le();
        sa.l2_bdaddr = bdaddr;
        sa.l2_cid = ATT_CID.to_le();
        sa.l2_bdaddr_type = bdaddr_type as u8;
        sa
    }
}

/// Parses a colon-separated Bluetooth address (`"AA:BB:CC:DD:EE:FF"`) into Linux/BT wire order
/// (little-endian: `[0xFF, 0xEE, 0xDD, 0xCC, 0xBB, 0xAA]`).
pub fn parse_bdaddr(addr: &str) -> Result<[u8; 6], String> {
    let parts: Vec<&str> = addr.split(':').collect();
    if parts.len() != 6 {
        return Err(format!("invalid BDADDR '{addr}': expected 6 colon-separated octets"));
    }
    let mut out = [0u8; 6];
    for (idx, part) in parts.iter().enumerate() {
        if part.len() != 2 {
            return Err(format!("invalid BDADDR octet '{part}' in '{addr}'"));
        }
        let b = u8::from_str_radix(part, 16)
            .map_err(|_| format!("invalid hex octet '{part}' in BDADDR '{addr}'"))?;
        out[5 - idx] = b;
    }
    Ok(out)
}

/// Parses a canonical 128-bit UUID string (`"xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"`) into the
/// 16-byte little-endian byte array used on the BLE ATT wire.
pub fn parse_uuid128_le(uuid_str: &str) -> Result<[u8; 16], String> {
    let parts: Vec<&str> = uuid_str.split('-').collect();
    if parts.len() != 5
        || parts[0].len() != 8
        || parts[1].len() != 4
        || parts[2].len() != 4
        || parts[3].len() != 4
        || parts[4].len() != 12
    {
        return Err(format!("invalid 128-bit UUID '{uuid_str}'"));
    }
    let compact: String = parts.concat();
    let mut out = [0u8; 16];
    for i in 0..16 {
        let hex = &compact[i * 2..i * 2 + 2];
        let b = u8::from_str_radix(hex, 16)
            .map_err(|_| format!("invalid hex byte '{hex}' in UUID '{uuid_str}'"))?;
        // Reverse big-endian RFC 4122 bytes into ATT little-endian wire order.
        out[15 - i] = b;
    }
    Ok(out)
}

/// Formats a 16-byte ATT little-endian UUID back into canonical lowercase hyphenated text.
pub fn format_uuid128_from_le(le: &[u8; 16]) -> String {
    let mut be = [0u8; 16];
    for i in 0..16 {
        be[i] = le[15 - i];
    }
    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        be[0], be[1], be[2], be[3],
        be[4], be[5],
        be[6], be[7],
        be[8], be[9],
        be[10], be[11], be[12], be[13], be[14], be[15]
    )
}

/// Returns true when a BlueZ D-Bus connect failure indicates Classic BR/EDR selection on a
/// dual-mode peer (e.g. `br-connection-key-missing`, `br-connection-page-timeout`, or
/// `No more profiles to connect to`).
pub fn is_bredr_connect_error(msg: &str) -> bool {
    let lower = msg.to_ascii_lowercase();
    lower.contains("br-connection-")
        || lower.contains("br/edr")
        || lower.contains("no more profiles to connect to")
}

// ============================================================================
// ATT PDU Encoders & Decoders (pure, bounds-checked, zero panics)
// ============================================================================

pub fn encode_mtu_req(client_rx_mtu: u16) -> [u8; 3] {
    let mtu = client_rx_mtu.max(ATT_DEFAULT_MTU).to_le_bytes();
    [ATT_OP_MTU_REQ, mtu[0], mtu[1]]
}

pub fn encode_mtu_rsp(server_rx_mtu: u16) -> [u8; 3] {
    let mtu = server_rx_mtu.max(ATT_DEFAULT_MTU).to_le_bytes();
    [ATT_OP_MTU_RSP, mtu[0], mtu[1]]
}

pub fn encode_error_rsp(req_opcode: u8, handle: u16, error_code: u8) -> [u8; 5] {
    let h = handle.to_le_bytes();
    [ATT_OP_ERROR_RSP, req_opcode, h[0], h[1], error_code]
}

pub fn encode_read_by_group_type_req(start_handle: u16, end_handle: u16, uuid16: u16) -> [u8; 7] {
    let s = start_handle.to_le_bytes();
    let e = end_handle.to_le_bytes();
    let u = uuid16.to_le_bytes();
    [ATT_OP_READ_BY_GROUP_TYPE_REQ, s[0], s[1], e[0], e[1], u[0], u[1]]
}

pub fn encode_read_by_type_req(start_handle: u16, end_handle: u16, uuid16: u16) -> [u8; 7] {
    let s = start_handle.to_le_bytes();
    let e = end_handle.to_le_bytes();
    let u = uuid16.to_le_bytes();
    [ATT_OP_READ_BY_TYPE_REQ, s[0], s[1], e[0], e[1], u[0], u[1]]
}

pub fn encode_find_info_req(start_handle: u16, end_handle: u16) -> [u8; 5] {
    let s = start_handle.to_le_bytes();
    let e = end_handle.to_le_bytes();
    [ATT_OP_FIND_INFO_REQ, s[0], s[1], e[0], e[1]]
}

pub fn encode_read_req(handle: u16) -> [u8; 3] {
    let h = handle.to_le_bytes();
    [ATT_OP_READ_REQ, h[0], h[1]]
}

pub fn encode_read_blob_req(handle: u16, offset: u16) -> [u8; 5] {
    let h = handle.to_le_bytes();
    let o = offset.to_le_bytes();
    [ATT_OP_READ_BLOB_REQ, h[0], h[1], o[0], o[1]]
}

pub fn encode_write_req(handle: u16, value: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(3 + value.len());
    out.push(ATT_OP_WRITE_REQ);
    out.extend_from_slice(&handle.to_le_bytes());
    out.extend_from_slice(value);
    out
}

pub fn encode_write_cmd(handle: u16, value: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(3 + value.len());
    out.push(ATT_OP_WRITE_CMD);
    out.extend_from_slice(&handle.to_le_bytes());
    out.extend_from_slice(value);
    out
}

pub fn encode_handle_value_cfm() -> [u8; 1] {
    [ATT_OP_HANDLE_VALUE_CFM]
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AttErrorRsp {
    pub req_opcode: u8,
    pub handle: u16,
    pub error_code: u8,
}

pub fn decode_error_rsp(pdu: &[u8]) -> Result<AttErrorRsp, String> {
    if pdu.len() != 5 || pdu[0] != ATT_OP_ERROR_RSP {
        return Err(format!(
            "invalid ATT Error Response (len={}, op={:?})",
            pdu.len(),
            pdu.first()
        ));
    }
    Ok(AttErrorRsp {
        req_opcode: pdu[1],
        handle: u16::from_le_bytes([pdu[2], pdu[3]]),
        error_code: pdu[4],
    })
}

pub fn decode_mtu_rsp(pdu: &[u8]) -> Result<u16, String> {
    if pdu.len() != 3 || pdu[0] != ATT_OP_MTU_RSP {
        return Err(format!(
            "invalid ATT Exchange MTU Response (len={}, op={:?})",
            pdu.len(),
            pdu.first()
        ));
    }
    Ok(u16::from_le_bytes([pdu[1], pdu[2]]).max(ATT_DEFAULT_MTU))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AttPrimaryService {
    pub start_handle: u16,
    pub end_handle: u16,
    pub uuid_le: Vec<u8>,
}

pub fn decode_read_by_group_type_rsp(pdu: &[u8]) -> Result<Vec<AttPrimaryService>, String> {
    if pdu.len() < 3 || pdu[0] != ATT_OP_READ_BY_GROUP_TYPE_RSP {
        return Err(format!(
            "invalid ATT Read By Group Type Response (len={}, op={:?})",
            pdu.len(),
            pdu.first()
        ));
    }
    let entry_len = pdu[1] as usize;
    let body = &pdu[2..];
    if entry_len < 6 || body.is_empty() || (body.len() % entry_len) != 0 {
        return Err(format!(
            "malformed ATT Read By Group Type entry_len={entry_len} body_len={}",
            body.len()
        ));
    }
    let mut services = Vec::with_capacity(body.len() / entry_len);
    for chunk in body.chunks_exact(entry_len) {
        let start_handle = u16::from_le_bytes([chunk[0], chunk[1]]);
        let end_handle = u16::from_le_bytes([chunk[2], chunk[3]]);
        if start_handle == 0 || end_handle < start_handle {
            return Err(format!(
                "invalid ATT primary service handle range 0x{start_handle:04x}..0x{end_handle:04x}"
            ));
        }
        services.push(AttPrimaryService {
            start_handle,
            end_handle,
            uuid_le: chunk[4..].to_vec(),
        });
    }
    Ok(services)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AttCharacteristic {
    pub decl_handle: u16,
    pub properties: u8,
    pub value_handle: u16,
    pub uuid_le: Vec<u8>,
}

pub fn decode_read_by_type_char_rsp(pdu: &[u8]) -> Result<Vec<AttCharacteristic>, String> {
    if pdu.len() < 3 || pdu[0] != ATT_OP_READ_BY_TYPE_RSP {
        return Err(format!(
            "invalid ATT Read By Type Response (len={}, op={:?})",
            pdu.len(),
            pdu.first()
        ));
    }
    let entry_len = pdu[1] as usize;
    let body = &pdu[2..];
    // Characteristic declaration value = properties(1) + value_handle(2) + uuid(2 or 16), plus decl_handle(2).
    if (entry_len != 7 && entry_len != 21) || body.is_empty() || (body.len() % entry_len) != 0 {
        return Err(format!(
            "malformed ATT Read By Type characteristic entry_len={entry_len} body_len={}",
            body.len()
        ));
    }
    let mut chars = Vec::with_capacity(body.len() / entry_len);
    for chunk in body.chunks_exact(entry_len) {
        let decl_handle = u16::from_le_bytes([chunk[0], chunk[1]]);
        let properties = chunk[2];
        let value_handle = u16::from_le_bytes([chunk[3], chunk[4]]);
        if decl_handle == 0 || value_handle == 0 {
            return Err(format!(
                "invalid ATT characteristic handles decl=0x{decl_handle:04x} val=0x{value_handle:04x}"
            ));
        }
        chars.push(AttCharacteristic {
            decl_handle,
            properties,
            value_handle,
            uuid_le: chunk[5..].to_vec(),
        });
    }
    Ok(chars)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AttDescriptorInfo {
    pub handle: u16,
    pub uuid_le: Vec<u8>,
}

pub fn decode_find_info_rsp(pdu: &[u8]) -> Result<Vec<AttDescriptorInfo>, String> {
    if pdu.len() < 3 || pdu[0] != ATT_OP_FIND_INFO_RSP {
        return Err(format!(
            "invalid ATT Find Information Response (len={}, op={:?})",
            pdu.len(),
            pdu.first()
        ));
    }
    let entry_len = match pdu[1] {
        0x01 => 4usize,  // handle(2) + 16-bit UUID(2)
        0x02 => 18usize, // handle(2) + 128-bit UUID(16)
        other => {
            return Err(format!("unsupported ATT Find Information format 0x{other:02x}"));
        }
    };
    let body = &pdu[2..];
    if body.is_empty() || (body.len() % entry_len) != 0 {
        return Err(format!(
            "malformed ATT Find Information body_len={} for entry_len={entry_len}",
            body.len()
        ));
    }
    let mut out = Vec::with_capacity(body.len() / entry_len);
    for chunk in body.chunks_exact(entry_len) {
        let handle = u16::from_le_bytes([chunk[0], chunk[1]]);
        if handle == 0 {
            return Err("invalid ATT descriptor handle 0x0000".to_owned());
        }
        out.push(AttDescriptorInfo {
            handle,
            uuid_le: chunk[2..].to_vec(),
        });
    }
    Ok(out)
}

pub fn decode_read_rsp(pdu: &[u8]) -> Result<&[u8], String> {
    if pdu.is_empty() || pdu[0] != ATT_OP_READ_RSP {
        return Err(format!(
            "invalid ATT Read Response (len={}, op={:?})",
            pdu.len(),
            pdu.first()
        ));
    }
    Ok(&pdu[1..])
}

pub fn decode_read_blob_rsp(pdu: &[u8]) -> Result<&[u8], String> {
    if pdu.is_empty() || pdu[0] != ATT_OP_READ_BLOB_RSP {
        return Err(format!(
            "invalid ATT Read Blob Response (len={}, op={:?})",
            pdu.len(),
            pdu.first()
        ));
    }
    Ok(&pdu[1..])
}

pub fn decode_handle_value_ntf(pdu: &[u8]) -> Result<(u16, &[u8]), String> {
    if pdu.len() < 3 || pdu[0] != ATT_OP_HANDLE_VALUE_NTF {
        return Err(format!(
            "invalid ATT Handle Value Notification (len={}, op={:?})",
            pdu.len(),
            pdu.first()
        ));
    }
    let handle = u16::from_le_bytes([pdu[1], pdu[2]]);
    Ok((handle, &pdu[3..]))
}

pub fn decode_handle_value_ind(pdu: &[u8]) -> Result<(u16, &[u8]), String> {
    if pdu.len() < 3 || pdu[0] != ATT_OP_HANDLE_VALUE_IND {
        return Err(format!(
            "invalid ATT Handle Value Indication (len={}, op={:?})",
            pdu.len(),
            pdu.first()
        ));
    }
    let handle = u16::from_le_bytes([pdu[1], pdu[2]]);
    Ok((handle, &pdu[3..]))
}

/// Computes the descriptor handle range `(start, end)` belonging to `target_value_handle` inside
/// a primary service ending at `service_end_handle`.
pub fn find_characteristic_descriptor_range(
    chars: &[AttCharacteristic],
    target_value_handle: u16,
    service_end_handle: u16,
) -> Option<(u16, u16)> {
    let start = target_value_handle.checked_add(1)?;
    if start > service_end_handle {
        return None;
    }
    // The descriptor range ends right before the next characteristic's declaration handle.
    let next_decl = chars
        .iter()
        .filter(|c| c.decl_handle > target_value_handle)
        .map(|c| c.decl_handle)
        .min();
    let end = match next_decl {
        Some(nd) => nd.saturating_sub(1).min(service_end_handle),
        None => service_end_handle,
    };
    if start <= end {
        Some((start, end))
    } else {
        None
    }
}

// ============================================================================
// Dual-role Inbound ATT PDU Classifier
// ============================================================================

/// Action to take upon receiving an inbound ATT PDU over our L2CAP ATT channel.
///
/// Dual-role peers like macOS CoreBluetooth send GATT client requests (`0x02` Exchange MTU,
/// `0x10` Read By Group Type, `0x08` Read By Type, etc.) on the same ATT bearer during both
/// discovery and active streaming. Answering those requests promptly prevents macOS from stalling
/// or tearing down the ATT channel after its 30-second ATT transaction timeout.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum InboundAttAction {
    /// Peer sent `0x02` Exchange MTU Request -> immediately reply `0x03` and update ATT_MTU.
    ReplyMtu {
        reply_pdu: Vec<u8>,
        negotiated_mtu: u16,
    },
    /// Peer sent a GATT server request -> immediately reply `0x01` Error Response.
    ReplyError { reply_pdu: Vec<u8> },
    /// Peer sent `0x1B` Handle Value Notification.
    Notification { handle: u16, value: Vec<u8> },
    /// Peer sent `0x1D` Handle Value Indication -> immediately send `0x1E` confirmation.
    Indication {
        handle: u16,
        value: Vec<u8>,
        confirm_pdu: Vec<u8>,
    },
    /// Response to one of our own outbound ATT client requests (`0x01`, `0x03`, `0x05`, `0x09`, `0x0B`, `0x0D`, `0x11`, `0x13`, ...).
    ClientResponse,
    /// Unsolicited non-request PDU that requires no reply (e.g. `0x52` Write Command, `0x1E` Confirmation, malformed/empty).
    Ignore,
}

pub fn classify_inbound_att_pdu(pdu: &[u8], max_rx_mtu: u16) -> InboundAttAction {
    let Some(&op) = pdu.first() else {
        return InboundAttAction::Ignore;
    };
    match op {
        ATT_OP_MTU_REQ => {
            if pdu.len() < 3 {
                return InboundAttAction::ReplyError {
                    reply_pdu: encode_error_rsp(ATT_OP_MTU_REQ, 0x0000, ATT_ERR_INVALID_PDU)
                        .to_vec(),
                };
            }
            let peer_mtu = u16::from_le_bytes([pdu[1], pdu[2]]);
            let capped_max = max_rx_mtu.max(ATT_DEFAULT_MTU);
            let negotiated = peer_mtu.clamp(ATT_DEFAULT_MTU, capped_max);
            InboundAttAction::ReplyMtu {
                reply_pdu: encode_mtu_rsp(negotiated).to_vec(),
                negotiated_mtu: negotiated,
            }
        }
        // Dual-role peer browsing our empty local GATT server: reply Attribute Not Found (0x0A).
        ATT_OP_FIND_INFO_REQ
        | ATT_OP_FIND_BY_TYPE_VALUE_REQ
        | ATT_OP_READ_BY_TYPE_REQ
        | ATT_OP_READ_BY_GROUP_TYPE_REQ => {
            let handle = if pdu.len() >= 3 {
                u16::from_le_bytes([pdu[1], pdu[2]])
            } else {
                0x0000
            };
            InboundAttAction::ReplyError {
                reply_pdu: encode_error_rsp(op, handle, ATT_ERR_ATTRIBUTE_NOT_FOUND).to_vec(),
            }
        }
        // Dual-role peer attempting direct attribute read/write on our client-only channel:
        // reply Request Not Supported (0x06).
        ATT_OP_READ_REQ
        | ATT_OP_READ_BLOB_REQ
        | ATT_OP_READ_MULTIPLE_REQ
        | ATT_OP_WRITE_REQ
        | ATT_OP_PREPARE_WRITE_REQ
        | ATT_OP_EXECUTE_WRITE_REQ
        | ATT_OP_READ_MULTIPLE_VARIABLE_REQ => {
            let handle = if op == ATT_OP_EXECUTE_WRITE_REQ || pdu.len() < 3 {
                0x0000
            } else {
                u16::from_le_bytes([pdu[1], pdu[2]])
            };
            InboundAttAction::ReplyError {
                reply_pdu: encode_error_rsp(op, handle, ATT_ERR_REQUEST_NOT_SUPPORTED).to_vec(),
            }
        }
        ATT_OP_HANDLE_VALUE_NTF => match decode_handle_value_ntf(pdu) {
            Ok((handle, val)) => InboundAttAction::Notification {
                handle,
                value: val.to_vec(),
            },
            Err(_) => InboundAttAction::Ignore,
        },
        ATT_OP_HANDLE_VALUE_IND => match decode_handle_value_ind(pdu) {
            Ok((handle, val)) => InboundAttAction::Indication {
                handle,
                value: val.to_vec(),
                confirm_pdu: encode_handle_value_cfm().to_vec(),
            },
            Err(_) => InboundAttAction::Ignore,
        },
        ATT_OP_ERROR_RSP
        | ATT_OP_MTU_RSP
        | ATT_OP_FIND_INFO_RSP
        | ATT_OP_FIND_BY_TYPE_VALUE_RSP
        | ATT_OP_READ_BY_TYPE_RSP
        | ATT_OP_READ_RSP
        | ATT_OP_READ_BLOB_RSP
        | ATT_OP_READ_MULTIPLE_RSP
        | ATT_OP_READ_BY_GROUP_TYPE_RSP
        | ATT_OP_WRITE_RSP
        | ATT_OP_PREPARE_WRITE_RSP
        | ATT_OP_EXECUTE_WRITE_RSP
        | ATT_OP_READ_MULTIPLE_VARIABLE_RSP => InboundAttAction::ClientResponse,
        _ => InboundAttAction::Ignore,
    }
}

/// Discovered GATT handles and initial `RoomMeta` obtained over a direct L2CAP LE ATT bearer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DirectLeAttHandles {
    pub service_start: u16,
    pub service_end: u16,
    pub meta_handle: u16,
    pub write_handle: u16,
    pub write_properties: u8,
    pub notify_handle: u16,
    pub notify_properties: u8,
    pub cccd_handle: u16,
    pub att_mtu: u16,
    pub meta_bytes: Vec<u8>,
}

/// Classified errors from direct Linux L2CAP LE ATT connect & discovery.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DirectAttError {
    /// Kernel or sandbox rejected `AF_BLUETOOTH` L2CAP socket creation/bind -> fall back to BlueZ D-Bus.
    Unsupported(String),
    /// Aborted by caller (`StopScanning` / `Shutdown` / scan generation superseded).
    Cancelled,
    /// Bounded connect or ATT transaction timeout.
    TimedOut(String),
    /// RF, connection, or GATT discovery failure.
    Failed(String),
}

impl DirectAttError {
    pub fn describe(&self) -> String {
        match self {
            Self::Unsupported(m) => format!("unsupported L2CAP LE ATT: {m}"),
            Self::Cancelled => "cancelled".to_owned(),
            Self::TimedOut(m) => format!("timed out: {m}"),
            Self::Failed(m) => m.clone(),
        }
    }
}

// ============================================================================
// Linux Kernel L2CAP LE ATT Socket I/O & Active Link
// ============================================================================

#[cfg(target_os = "linux")]
mod linux_io {
    use super::*;
    use crate::{clamp_att_mtu_to_payload, BlePlatformEvent, BleWriteResult, CHAR_ROOM_META_UUID};
    use std::mem::size_of;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::sync::atomic::{AtomicBool, AtomicU16, Ordering};
    use std::sync::mpsc::{self, Sender};
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};

    const MAX_ATT_PDU_BUF: usize = 600;
    const MAX_ROOM_META_BYTES: usize = 2048;
    const MAX_DISCOVERY_ROUNDS: usize = 128;
    const MAX_PENDING_EARLY_NOTIFICATIONS: usize = 64;
    const CONNECT_TRANSIENT_RETRIES: usize = 2;
    const CONNECT_RETRY_DELAY: Duration = Duration::from_millis(150);

    #[repr(C)]
    struct BtSecurity {
        level: u8,
        key_size: u8,
    }

    fn is_socket_unsupported_errno(errno: i32) -> bool {
        matches!(
            errno,
            libc::EAFNOSUPPORT | libc::EPROTONOSUPPORT | libc::EPERM | libc::EACCES
        )
    }

    fn is_transient_connect_errno(errno: i32) -> bool {
        matches!(
            errno,
            libc::EBUSY | libc::EAGAIN | libc::ENOSYS | libc::EALREADY | libc::ECONNABORTED
        )
    }

    fn sleep_cancellable(duration: Duration, cancel: &AtomicBool, deadline: Instant) -> bool {
        let end = (Instant::now() + duration).min(deadline);
        while Instant::now() < end {
            if cancel.load(Ordering::Acquire) {
                return false;
            }
            let rem = end.saturating_duration_since(Instant::now());
            std::thread::sleep(rem.min(Duration::from_millis(25)));
        }
        !cancel.load(Ordering::Acquire)
    }

    fn send_all_bounded(
        fd: i32,
        pdu: &[u8],
        deadline: Instant,
        cancel: Option<&AtomicBool>,
    ) -> Result<(), DirectAttError> {
        loop {
            if let Some(c) = cancel {
                if c.load(Ordering::Acquire) {
                    return Err(DirectAttError::Cancelled);
                }
            }
            let rc = unsafe {
                libc::send(
                    fd,
                    pdu.as_ptr() as *const libc::c_void,
                    pdu.len(),
                    libc::MSG_DONTWAIT | libc::MSG_NOSIGNAL,
                )
            };
            if rc == pdu.len() as isize {
                return Ok(());
            }
            if rc >= 0 {
                return Err(DirectAttError::Failed(format!(
                    "short SEQPACKET send ({rc}/{}B)",
                    pdu.len()
                )));
            }
            let err = std::io::Error::last_os_error();
            let errno = err.raw_os_error().unwrap_or(0);
            if errno == libc::EINTR {
                continue;
            }
            if errno == libc::EAGAIN || errno == libc::EWOULDBLOCK {
                let now = Instant::now();
                if now >= deadline {
                    return Err(DirectAttError::TimedOut("ATT send timed out".to_owned()));
                }
                let wait_ms = deadline
                    .saturating_duration_since(now)
                    .min(Duration::from_millis(50))
                    .as_millis()
                    .max(1) as i32;
                let mut pfd = libc::pollfd {
                    fd,
                    events: libc::POLLOUT,
                    revents: 0,
                };
                let prc = unsafe { libc::poll(&mut pfd, 1, wait_ms) };
                if prc < 0 {
                    let perr = std::io::Error::last_os_error();
                    if perr.kind() == std::io::ErrorKind::Interrupted {
                        continue;
                    }
                    return Err(DirectAttError::Failed(format!("ATT poll(POLLOUT): {perr}")));
                }
                if (pfd.revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL)) != 0 {
                    return Err(DirectAttError::Failed(
                        "peer disconnected while sending ATT PDU".to_owned(),
                    ));
                }
                continue;
            }
            return Err(DirectAttError::Failed(format!("ATT send failed: {err}")));
        }
    }

    fn open_connected_l2cap_att(
        bdaddr: [u8; 6],
        bdaddr_type: BdAddrType,
        timeout: Duration,
        cancel: &AtomicBool,
        log_fn: &mut impl FnMut(String),
    ) -> Result<OwnedFd, DirectAttError> {
        let deadline = Instant::now() + timeout;
        let dst_sa = SockAddrL2::new_le_att(bdaddr, bdaddr_type);

        for attempt in 0..=CONNECT_TRANSIENT_RETRIES {
            if cancel.load(Ordering::Acquire) {
                return Err(DirectAttError::Cancelled);
            }
            if Instant::now() >= deadline {
                return Err(DirectAttError::TimedOut(
                    "L2CAP LE ATT connect deadline exceeded".to_owned(),
                ));
            }
            if attempt > 0 {
                log_fn(format!(
                    "Linux L2CAP LE ATT transient connect retry #{attempt} after scan stop"
                ));
                if !sleep_cancellable(CONNECT_RETRY_DELAY, cancel, deadline) {
                    return Err(DirectAttError::Cancelled);
                }
                if Instant::now() >= deadline {
                    return Err(DirectAttError::TimedOut(
                        "L2CAP LE ATT connect timed out before retry".to_owned(),
                    ));
                }
            }

            let raw_fd = unsafe {
                libc::socket(
                    AF_BLUETOOTH as i32,
                    libc::SOCK_SEQPACKET | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC,
                    BTPROTO_L2CAP,
                )
            };
            if raw_fd < 0 {
                let err = std::io::Error::last_os_error();
                let errno = err.raw_os_error().unwrap_or(0);
                if is_socket_unsupported_errno(errno) {
                    return Err(DirectAttError::Unsupported(format!(
                        "socket(AF_BLUETOOTH, SOCK_SEQPACKET, BTPROTO_L2CAP): {err}"
                    )));
                }
                return Err(DirectAttError::Failed(format!(
                    "socket(AF_BLUETOOTH): {err}"
                )));
            }
            let fd = unsafe { OwnedFd::from_raw_fd(raw_fd) };

            // Keep LE ATT unencrypted/unpaired (BT_SECURITY_LOW = 1) so kernel never triggers SMP/SSP.
            let sec = BtSecurity {
                level: BT_SECURITY_LOW,
                key_size: 0,
            };
            let _ = unsafe {
                libc::setsockopt(
                    fd.as_raw_fd(),
                    SOL_BLUETOOTH,
                    BT_SECURITY,
                    (&sec as *const BtSecurity) as *const libc::c_void,
                    size_of::<BtSecurity>() as libc::socklen_t,
                )
            };

            let src_sa = SockAddrL2::new_le_att([0u8; 6], BdAddrType::LePublic);
            let bind_rc = unsafe {
                libc::bind(
                    fd.as_raw_fd(),
                    (&src_sa as *const SockAddrL2) as *const libc::sockaddr,
                    size_of::<SockAddrL2>() as libc::socklen_t,
                )
            };
            if bind_rc < 0 {
                let err = std::io::Error::last_os_error();
                let errno = err.raw_os_error().unwrap_or(0);
                if is_socket_unsupported_errno(errno) {
                    return Err(DirectAttError::Unsupported(format!(
                        "bind(L2CAP ATT cid=4): {err}"
                    )));
                }
                if errno != libc::EADDRINUSE {
                    return Err(DirectAttError::Failed(format!(
                        "bind(L2CAP ATT cid=4): {err}"
                    )));
                }
            }

            let conn_rc = unsafe {
                libc::connect(
                    fd.as_raw_fd(),
                    (&dst_sa as *const SockAddrL2) as *const libc::sockaddr,
                    size_of::<SockAddrL2>() as libc::socklen_t,
                )
            };
            if conn_rc == 0 {
                return Ok(fd);
            }
            let err = std::io::Error::last_os_error();
            let errno = err.raw_os_error().unwrap_or(0);
            if errno == libc::EINPROGRESS {
                loop {
                    if cancel.load(Ordering::Acquire) {
                        return Err(DirectAttError::Cancelled);
                    }
                    let now = Instant::now();
                    if now >= deadline {
                        return Err(DirectAttError::TimedOut(format!(
                            "L2CAP LE ATT connect timed out after {timeout:?}"
                        )));
                    }
                    let wait_ms = deadline
                        .saturating_duration_since(now)
                        .min(Duration::from_millis(50))
                        .as_millis()
                        .max(1) as i32;
                    let mut pfd = libc::pollfd {
                        fd: fd.as_raw_fd(),
                        events: libc::POLLOUT | libc::POLLERR | libc::POLLHUP,
                        revents: 0,
                    };
                    let prc = unsafe { libc::poll(&mut pfd, 1, wait_ms) };
                    if prc < 0 {
                        let perr = std::io::Error::last_os_error();
                        if perr.kind() == std::io::ErrorKind::Interrupted {
                            continue;
                        }
                        return Err(DirectAttError::Failed(format!(
                            "L2CAP connect poll failed: {perr}"
                        )));
                    }
                    if prc == 0 {
                        continue;
                    }
                    let mut so_err: libc::c_int = 0;
                    let mut so_len: libc::socklen_t = size_of::<libc::c_int>() as libc::socklen_t;
                    let grc = unsafe {
                        libc::getsockopt(
                            fd.as_raw_fd(),
                            libc::SOL_SOCKET,
                            libc::SO_ERROR,
                            (&mut so_err as *mut libc::c_int) as *mut libc::c_void,
                            &mut so_len,
                        )
                    };
                    if grc < 0 {
                        return Err(DirectAttError::Failed(format!(
                            "getsockopt(SO_ERROR) failed: {}",
                            std::io::Error::last_os_error()
                        )));
                    }
                    if so_err == 0 {
                        return Ok(fd);
                    }
                    if is_transient_connect_errno(so_err) && attempt < CONNECT_TRANSIENT_RETRIES {
                        break;
                    }
                    let os_err = std::io::Error::from_raw_os_error(so_err);
                    return Err(DirectAttError::Failed(format!(
                        "L2CAP LE ATT connect failed: {os_err} (errno={so_err})"
                    )));
                }
                continue;
            }
            if is_transient_connect_errno(errno) && attempt < CONNECT_TRANSIENT_RETRIES {
                continue;
            }
            if is_socket_unsupported_errno(errno) {
                return Err(DirectAttError::Unsupported(format!(
                    "connect(L2CAP ATT cid=4): {err}"
                )));
            }
            return Err(DirectAttError::Failed(format!(
                "connect(L2CAP ATT cid=4) failed: {err} (errno={errno})"
            )));
        }

        Err(DirectAttError::Failed(
            "L2CAP LE ATT connect exhausted transient retries".to_owned(),
        ))
    }

    fn att_transact(
        fd: i32,
        att_mtu: &mut u16,
        req_pdu: &[u8],
        expected_rsp_op: u8,
        timeout: Duration,
        cancel: &AtomicBool,
    ) -> Result<Result<Vec<u8>, AttErrorRsp>, DirectAttError> {
        let req_op = *req_pdu
            .first()
            .ok_or_else(|| DirectAttError::Failed("empty ATT request".to_owned()))?;
        let deadline = Instant::now() + timeout;
        send_all_bounded(fd, req_pdu, deadline, Some(cancel))?;

        let mut buf = [0u8; MAX_ATT_PDU_BUF];
        loop {
            if cancel.load(Ordering::Acquire) {
                return Err(DirectAttError::Cancelled);
            }
            let now = Instant::now();
            if now >= deadline {
                return Err(DirectAttError::TimedOut(format!(
                    "ATT op 0x{req_op:02x} timed out awaiting 0x{expected_rsp_op:02x}"
                )));
            }
            let wait_ms = deadline
                .saturating_duration_since(now)
                .min(Duration::from_millis(50))
                .as_millis()
                .max(1) as i32;
            let mut pfd = libc::pollfd {
                fd,
                events: libc::POLLIN | libc::POLLHUP | libc::POLLERR | libc::POLLRDHUP,
                revents: 0,
            };
            let prc = unsafe { libc::poll(&mut pfd, 1, wait_ms) };
            if prc < 0 {
                let err = std::io::Error::last_os_error();
                if err.kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(DirectAttError::Failed(format!("ATT poll failed: {err}")));
            }
            if prc == 0 {
                continue;
            }
            if (pfd.revents & libc::POLLIN) != 0 {
                let n = unsafe {
                    libc::recv(
                        fd,
                        buf.as_mut_ptr() as *mut libc::c_void,
                        buf.len(),
                        libc::MSG_DONTWAIT,
                    )
                };
                if n == 0 {
                    return Err(DirectAttError::Failed(
                        "peer closed L2CAP ATT channel during discovery".to_owned(),
                    ));
                }
                if n < 0 {
                    let err = std::io::Error::last_os_error();
                    let errno = err.raw_os_error().unwrap_or(0);
                    if errno == libc::EINTR || errno == libc::EAGAIN || errno == libc::EWOULDBLOCK {
                        continue;
                    }
                    return Err(DirectAttError::Failed(format!("ATT recv failed: {err}")));
                }
                let pdu = &buf[..n as usize];
                match classify_inbound_att_pdu(pdu, ATT_PREFERRED_MTU) {
                    InboundAttAction::ReplyMtu {
                        reply_pdu,
                        negotiated_mtu,
                    } => {
                        *att_mtu = negotiated_mtu;
                        let _ = send_all_bounded(fd, &reply_pdu, deadline, Some(cancel));
                    }
                    InboundAttAction::ReplyError { reply_pdu } => {
                        let _ = send_all_bounded(fd, &reply_pdu, deadline, Some(cancel));
                    }
                    InboundAttAction::Indication { confirm_pdu, .. } => {
                        let _ = send_all_bounded(fd, &confirm_pdu, deadline, Some(cancel));
                    }
                    InboundAttAction::Notification { .. } | InboundAttAction::Ignore => {}
                    InboundAttAction::ClientResponse => {
                        if pdu[0] == expected_rsp_op {
                            return Ok(Ok(pdu.to_vec()));
                        }
                        if pdu[0] == ATT_OP_ERROR_RSP {
                            if let Ok(err_rsp) = decode_error_rsp(pdu) {
                                if err_rsp.req_opcode == req_op {
                                    return Ok(Err(err_rsp));
                                }
                            }
                        }
                    }
                }
            } else if (pfd.revents & (libc::POLLHUP | libc::POLLERR | libc::POLLRDHUP | libc::POLLNVAL))
                != 0
            {
                return Err(DirectAttError::Failed(
                    "L2CAP ATT channel dropped during discovery (POLLHUP/POLLERR)".to_owned(),
                ));
            }
        }
    }

    /// An established Linux L2CAP LE ATT socket whose target 128-bit room service, 3 room
    /// characteristics, `RoomMeta`, and notify CCCD have been discovered and validated.
    pub struct LinuxLeAttSession {
        fd: OwnedFd,
        pub handles: DirectLeAttHandles,
    }

    impl LinuxLeAttSession {
        /// Connects directly over Linux kernel L2CAP LE ATT (`cid=4`), exchanges MTU, discovers
        /// the exact 128-bit room service & 3 characteristics, reads `RoomMeta` (with Read Blob
        /// support for long values), and locates the notify characteristic's CCCD (`0x2902`).
        #[allow(clippy::too_many_arguments)]
        pub fn connect_and_discover(
            address: &str,
            address_type: &str,
            target_service_uuid: &str,
            outbound_uuid: &str,
            inbound_uuid: &str,
            connect_timeout: Duration,
            io_timeout: Duration,
            cancel: &AtomicBool,
            log_fn: &mut impl FnMut(String),
        ) -> Result<Self, DirectAttError> {
            let bdaddr = parse_bdaddr(address).map_err(DirectAttError::Failed)?;
            let bdaddr_type = BdAddrType::from_bluez_address_type(address_type);
            let target_svc_le = parse_uuid128_le(target_service_uuid).map_err(DirectAttError::Failed)?;
            let meta_uuid_le = parse_uuid128_le(CHAR_ROOM_META_UUID).map_err(DirectAttError::Failed)?;
            let write_uuid_le = parse_uuid128_le(outbound_uuid).map_err(DirectAttError::Failed)?;
            let notify_uuid_le = parse_uuid128_le(inbound_uuid).map_err(DirectAttError::Failed)?;

            let connect_started = Instant::now();
            let fd = open_connected_l2cap_att(
                bdaddr,
                bdaddr_type,
                connect_timeout,
                cancel,
                log_fn,
            )?;
            let connect_ms = connect_started.elapsed().as_secs_f64() * 1000.0;
            log_fn(format!(
                "Linux L2CAP LE ATT connected ({bdaddr_type:?}, cid={ATT_CID}) in {connect_ms:.1} ms"
            ));

            Self::discover_on_fd(
                fd,
                target_service_uuid,
                &target_svc_le,
                &meta_uuid_le,
                &write_uuid_le,
                &notify_uuid_le,
                io_timeout,
                cancel,
                log_fn,
            )
        }

        /// Runs the ATT Exchange MTU + Primary Service + Characteristic + RoomMeta + CCCD discovery
        /// sequence over an already-connected `SOCK_SEQPACKET` ATT file descriptor.
        /// Exposed for deterministic Linux `socketpair(AF_UNIX, SOCK_SEQPACKET)` integration tests.
        #[allow(clippy::too_many_arguments)]
        pub fn discover_on_fd_uuids(
            fd: OwnedFd,
            target_service_uuid: &str,
            outbound_uuid: &str,
            inbound_uuid: &str,
            io_timeout: Duration,
            cancel: &AtomicBool,
            log_fn: &mut impl FnMut(String),
        ) -> Result<Self, DirectAttError> {
            let target_svc_le =
                parse_uuid128_le(target_service_uuid).map_err(DirectAttError::Failed)?;
            let meta_uuid_le =
                parse_uuid128_le(CHAR_ROOM_META_UUID).map_err(DirectAttError::Failed)?;
            let write_uuid_le = parse_uuid128_le(outbound_uuid).map_err(DirectAttError::Failed)?;
            let notify_uuid_le = parse_uuid128_le(inbound_uuid).map_err(DirectAttError::Failed)?;
            Self::discover_on_fd(
                fd,
                target_service_uuid,
                &target_svc_le,
                &meta_uuid_le,
                &write_uuid_le,
                &notify_uuid_le,
                io_timeout,
                cancel,
                log_fn,
            )
        }

        #[allow(clippy::too_many_arguments)]
        fn discover_on_fd(
            fd: OwnedFd,
            target_service_uuid: &str,
            target_svc_le: &[u8; 16],
            meta_uuid_le: &[u8; 16],
            write_uuid_le: &[u8; 16],
            notify_uuid_le: &[u8; 16],
            io_timeout: Duration,
            cancel: &AtomicBool,
            log_fn: &mut impl FnMut(String),
        ) -> Result<Self, DirectAttError> {

            let raw_fd = fd.as_raw_fd();
            let mut att_mtu: u16 = ATT_DEFAULT_MTU;

            // 1) Exchange MTU (0x02 -> 0x03).
            let mtu_req = encode_mtu_req(ATT_PREFERRED_MTU);
            match att_transact(
                raw_fd,
                &mut att_mtu,
                &mtu_req,
                ATT_OP_MTU_RSP,
                io_timeout,
                cancel,
            )? {
                Ok(rsp) => {
                    let server_mtu = decode_mtu_rsp(&rsp).map_err(DirectAttError::Failed)?;
                    att_mtu = server_mtu.clamp(ATT_DEFAULT_MTU, ATT_PREFERRED_MTU);
                }
                Err(err_rsp) if err_rsp.error_code == ATT_ERR_REQUEST_NOT_SUPPORTED => {
                    att_mtu = ATT_DEFAULT_MTU;
                }
                Err(err_rsp) => {
                    log_fn(format!(
                        "Linux L2CAP LE ATT Exchange MTU returned ATT err 0x{:02x}; keeping MTU={att_mtu}",
                        err_rsp.error_code
                    ));
                }
            }

            // 2) Discover Primary Services (0x10 / 0x2800) matching exact 128-bit target_service_uuid.
            let mut svc_range: Option<(u16, u16)> = None;
            let mut start_handle: u16 = 0x0001;
            for _ in 0..MAX_DISCOVERY_ROUNDS {
                let req = encode_read_by_group_type_req(
                    start_handle,
                    0xFFFF,
                    GATT_UUID_PRIMARY_SERVICE,
                );
                match att_transact(
                    raw_fd,
                    &mut att_mtu,
                    &req,
                    ATT_OP_READ_BY_GROUP_TYPE_RSP,
                    io_timeout,
                    cancel,
                )? {
                    Ok(rsp) => {
                        let services =
                            decode_read_by_group_type_rsp(&rsp).map_err(DirectAttError::Failed)?;
                        let mut last_end = start_handle;
                        for svc in &services {
                            last_end = last_end.max(svc.end_handle);
                            if svc.uuid_le.as_slice() == target_svc_le.as_slice() {
                                svc_range = Some((svc.start_handle, svc.end_handle));
                                break;
                            }
                        }
                        if svc_range.is_some() || last_end == 0xFFFF {
                            break;
                        }
                        if last_end < start_handle {
                            break;
                        }
                        start_handle = last_end + 1;
                    }
                    Err(err_rsp) if err_rsp.error_code == ATT_ERR_ATTRIBUTE_NOT_FOUND => break,
                    Err(err_rsp) => {
                        return Err(DirectAttError::Failed(format!(
                            "ATT Primary Service discovery failed (err=0x{:02x} handle=0x{:04x})",
                            err_rsp.error_code, err_rsp.handle
                        )));
                    }
                }
            }
            let Some((service_start, service_end)) = svc_range else {
                return Err(DirectAttError::Failed(format!(
                    "target 128-bit primary service {target_service_uuid} not found over L2CAP LE ATT"
                )));
            };

            // 3) Discover Characteristics (0x08 / 0x2803) strictly within service_start..=service_end.
            let mut chars: Vec<AttCharacteristic> = Vec::new();
            let mut ch_start = service_start;
            for _ in 0..MAX_DISCOVERY_ROUNDS {
                let req = encode_read_by_type_req(ch_start, service_end, GATT_UUID_CHARACTERISTIC);
                match att_transact(
                    raw_fd,
                    &mut att_mtu,
                    &req,
                    ATT_OP_READ_BY_TYPE_RSP,
                    io_timeout,
                    cancel,
                )? {
                    Ok(rsp) => {
                        let batch =
                            decode_read_by_type_char_rsp(&rsp).map_err(DirectAttError::Failed)?;
                        let mut last_decl = ch_start;
                        for ch in batch {
                            last_decl = last_decl.max(ch.decl_handle);
                            chars.push(ch);
                        }
                        if last_decl >= service_end || last_decl == 0xFFFF {
                            break;
                        }
                        ch_start = last_decl + 1;
                    }
                    Err(err_rsp) if err_rsp.error_code == ATT_ERR_ATTRIBUTE_NOT_FOUND => break,
                    Err(err_rsp) => {
                        return Err(DirectAttError::Failed(format!(
                            "ATT Characteristic discovery failed (err=0x{:02x} handle=0x{:04x})",
                            err_rsp.error_code, err_rsp.handle
                        )));
                    }
                }
            }

            let meta_char = chars
                .iter()
                .find(|c| c.uuid_le.as_slice() == meta_uuid_le.as_slice())
                .ok_or_else(|| {
                    DirectAttError::Failed("missing RoomMeta characteristic in target service".to_owned())
                })?;
            let write_char = chars
                .iter()
                .find(|c| c.uuid_le.as_slice() == write_uuid_le.as_slice())
                .ok_or_else(|| {
                    DirectAttError::Failed("missing outbound write characteristic in target service".to_owned())
                })?;
            let notify_char = chars
                .iter()
                .find(|c| c.uuid_le.as_slice() == notify_uuid_le.as_slice())
                .ok_or_else(|| {
                    DirectAttError::Failed("missing inbound notify characteristic in target service".to_owned())
                })?;

            // 4) Read RoomMeta (0x0A + optional 0x0C Read Blob when value >= att_mtu - 1).
            let read_req = encode_read_req(meta_char.value_handle);
            let first_rsp = match att_transact(
                raw_fd,
                &mut att_mtu,
                &read_req,
                ATT_OP_READ_RSP,
                io_timeout,
                cancel,
            )? {
                Ok(rsp) => rsp,
                Err(err_rsp) => {
                    return Err(DirectAttError::Failed(format!(
                        "ATT Read(RoomMeta) failed (err=0x{:02x} handle=0x{:04x})",
                        err_rsp.error_code, err_rsp.handle
                    )));
                }
            };
            let first_chunk = decode_read_rsp(&first_rsp).map_err(DirectAttError::Failed)?;
            let mut meta_bytes = first_chunk.to_vec();
            let max_single_read = (att_mtu as usize).saturating_sub(1).max(1);
            if first_chunk.len() >= max_single_read {
                while meta_bytes.len() < MAX_ROOM_META_BYTES {
                    let Ok(offset) = u16::try_from(meta_bytes.len()) else {
                        break;
                    };
                    let blob_req = encode_read_blob_req(meta_char.value_handle, offset);
                    match att_transact(
                        raw_fd,
                        &mut att_mtu,
                        &blob_req,
                        ATT_OP_READ_BLOB_RSP,
                        io_timeout,
                        cancel,
                    )? {
                        Ok(blob_rsp) => {
                            let chunk =
                                decode_read_blob_rsp(&blob_rsp).map_err(DirectAttError::Failed)?;
                            if chunk.is_empty() {
                                break;
                            }
                            let remaining = MAX_ROOM_META_BYTES.saturating_sub(meta_bytes.len());
                            meta_bytes.extend_from_slice(&chunk[..chunk.len().min(remaining)]);
                            if chunk.len() < (att_mtu as usize).saturating_sub(1).max(1) {
                                break;
                            }
                        }
                        Err(err_rsp)
                            if err_rsp.error_code == ATT_ERR_INVALID_OFFSET
                                || err_rsp.error_code == ATT_ERR_ATTRIBUTE_NOT_LONG =>
                        {
                            break;
                        }
                        Err(err_rsp) => {
                            return Err(DirectAttError::Failed(format!(
                                "ATT Read Blob(RoomMeta) failed (err=0x{:02x})",
                                err_rsp.error_code
                            )));
                        }
                    }
                }
            }
            if meta_bytes.is_empty() {
                return Err(DirectAttError::Failed(
                    "ATT Read(RoomMeta) returned empty payload".to_owned(),
                ));
            }

            // 5) Locate CCCD (0x2902) for notify characteristic via Find Information (0x04 / 0x05).
            let Some((desc_start, desc_end)) =
                find_characteristic_descriptor_range(&chars, notify_char.value_handle, service_end)
            else {
                return Err(DirectAttError::Failed(
                    "notify characteristic has no descriptor handle range for CCCD 0x2902"
                        .to_owned(),
                ));
            };
            let cccd_uuid_le = GATT_UUID_CCCD.to_le_bytes();
            let mut cccd_handle: Option<u16> = None;
            let mut d_start = desc_start;
            for _ in 0..32 {
                let req = encode_find_info_req(d_start, desc_end);
                match att_transact(
                    raw_fd,
                    &mut att_mtu,
                    &req,
                    ATT_OP_FIND_INFO_RSP,
                    io_timeout,
                    cancel,
                )? {
                    Ok(rsp) => {
                        let infos = decode_find_info_rsp(&rsp).map_err(DirectAttError::Failed)?;
                        let mut last_h = d_start;
                        for info in &infos {
                            last_h = last_h.max(info.handle);
                            if info.uuid_le.as_slice() == cccd_uuid_le.as_slice() {
                                cccd_handle = Some(info.handle);
                                break;
                            }
                        }
                        if cccd_handle.is_some() || last_h >= desc_end || last_h == 0xFFFF {
                            break;
                        }
                        d_start = last_h + 1;
                    }
                    Err(err_rsp) if err_rsp.error_code == ATT_ERR_ATTRIBUTE_NOT_FOUND => break,
                    Err(err_rsp) => {
                        return Err(DirectAttError::Failed(format!(
                            "ATT Find Information(CCCD) failed (err=0x{:02x})",
                            err_rsp.error_code
                        )));
                    }
                }
            }
            let Some(cccd_handle) = cccd_handle else {
                return Err(DirectAttError::Failed(
                    "missing CCCD 0x2902 descriptor on notify characteristic".to_owned(),
                ));
            };

            let handles = DirectLeAttHandles {
                service_start,
                service_end,
                meta_handle: meta_char.value_handle,
                write_handle: write_char.value_handle,
                write_properties: write_char.properties,
                notify_handle: notify_char.value_handle,
                notify_properties: notify_char.properties,
                cccd_handle,
                att_mtu,
                meta_bytes,
            };
            log_fn(format!(
                "Linux L2CAP LE ATT GATT discovered: svc=0x{:04x}..0x{:04x} meta=0x{:04x} write=0x{:04x}(props=0x{:02x}) notify=0x{:04x}(cccd=0x{:04x}) att_mtu={} payload={}B",
                handles.service_start,
                handles.service_end,
                handles.meta_handle,
                handles.write_handle,
                handles.write_properties,
                handles.notify_handle,
                handles.cccd_handle,
                handles.att_mtu,
                clamp_att_mtu_to_payload(handles.att_mtu as usize),
            ));

            Ok(Self { fd, handles })
        }
    }

    struct PendingClientReq {
        req_opcode: u8,
        expected_rsp_op: u8,
        reply_tx: Sender<Result<Vec<u8>, String>>,
    }

    struct NotifyGate {
        opened: bool,
        active: bool,
        pending: Vec<Vec<u8>>,
    }

    /// Active L2CAP LE ATT link with a dedicated `poll()` reader thread that:
    /// - services dual-role inbound ATT requests immediately (`0x02`, `0x10`, `0x08`, `0x04`, ...),
    /// - demuxes `0x1B` notifications / `0x1D` indications directly into `FragmentReceived`,
    /// - drives non-blocking `POLLOUT` backpressure recovery (`ReadyToWrite`),
    /// - routes `open_link` CCCD `0x12`/`0x13` transactions cleanly, and
    /// - wakes & joins in `< 10 ms` on `close()` / `shutdown()` via `eventfd`.
    pub struct LinuxLeAttLink {
        peer_id: u64,
        fd: Arc<OwnedFd>,
        wake_fd: Arc<OwnedFd>,
        write_lock: Mutex<()>,
        att_mtu: AtomicU16,
        write_handle: u16,
        notify_handle: u16,
        notify_properties: u8,
        cccd_handle: u16,
        connected: AtomicBool,
        closed_by_local: AtomicBool,
        disconnect_emitted: AtomicBool,
        want_pollout: AtomicBool,
        notify_gate: Mutex<NotifyGate>,
        pending_req: Mutex<Option<PendingClientReq>>,
        events: Sender<BlePlatformEvent>,
        reader_thread: Mutex<Option<std::thread::JoinHandle<()>>>,
    }

    impl LinuxLeAttLink {
        pub fn start<F>(
            peer_id: u64,
            device_path: String,
            session: LinuxLeAttSession,
            events: Sender<BlePlatformEvent>,
            on_remote_drop: F,
            global_shutdown: Arc<AtomicBool>,
        ) -> Result<Arc<Self>, String>
        where
            F: FnOnce(u64, String) + Send + 'static,
        {
            let efd_raw = unsafe { libc::eventfd(0, libc::EFD_NONBLOCK | libc::EFD_CLOEXEC) };
            if efd_raw < 0 {
                return Err(format!(
                    "eventfd failed: {}",
                    std::io::Error::last_os_error()
                ));
            }
            let wake_fd = Arc::new(unsafe { OwnedFd::from_raw_fd(efd_raw) });
            let fd = Arc::new(session.fd);
            let handles = session.handles;

            let link = Arc::new(Self {
                peer_id,
                fd,
                wake_fd,
                write_lock: Mutex::new(()),
                att_mtu: AtomicU16::new(handles.att_mtu.max(ATT_DEFAULT_MTU)),
                write_handle: handles.write_handle,
                notify_handle: handles.notify_handle,
                notify_properties: handles.notify_properties,
                cccd_handle: handles.cccd_handle,
                connected: AtomicBool::new(true),
                closed_by_local: AtomicBool::new(false),
                disconnect_emitted: AtomicBool::new(false),
                want_pollout: AtomicBool::new(false),
                notify_gate: Mutex::new(NotifyGate {
                    opened: false,
                    active: false,
                    pending: Vec::new(),
                }),
                pending_req: Mutex::new(None),
                events,
                reader_thread: Mutex::new(None),
            });

            let reader_link = Arc::clone(&link);
            let handle = std::thread::Builder::new()
                .name(format!("mds-ble-att-{peer_id}"))
                .spawn(move || {
                    reader_link.run_reader_loop(device_path, on_remote_drop, global_shutdown);
                })
                .map_err(|e| format!("failed to spawn L2CAP ATT reader thread: {e}"))?;
            *link.reader_thread.lock().unwrap() = Some(handle);
            Ok(link)
        }

        fn signal_wake(&self) {
            let one: u64 = 1;
            let _ = unsafe {
                libc::write(
                    self.wake_fd.as_raw_fd(),
                    (&one as *const u64) as *const libc::c_void,
                    size_of::<u64>(),
                )
            };
        }

        fn drain_wake(&self) {
            let mut val: u64 = 0;
            loop {
                let rc = unsafe {
                    libc::read(
                        self.wake_fd.as_raw_fd(),
                        (&mut val as *mut u64) as *mut libc::c_void,
                        size_of::<u64>(),
                    )
                };
                if rc <= 0 {
                    break;
                }
            }
        }

        fn send_control_pdu(&self, pdu: &[u8]) -> Result<(), String> {
            let _guard = self.write_lock.lock().unwrap();
            let deadline = Instant::now() + Duration::from_secs(2);
            send_all_bounded(self.fd.as_raw_fd(), pdu, deadline, Some(&self.closed_by_local))
                .map_err(|e| e.describe())
        }

        fn dispatch_notification(&self, handle: u16, bytes: Vec<u8>) {
            if handle != self.notify_handle || bytes.is_empty() {
                return;
            }
            let mut gate = self.notify_gate.lock().unwrap();
            if gate.active {
                let _ = self.events.send(BlePlatformEvent::FragmentReceived {
                    peer_id: self.peer_id,
                    bytes,
                });
            } else if gate.pending.len() < MAX_PENDING_EARLY_NOTIFICATIONS {
                gate.pending.push(bytes);
            }
        }

        fn run_reader_loop<F>(
            &self,
            device_path: String,
            on_remote_drop: F,
            global_shutdown: Arc<AtomicBool>,
        ) where
            F: FnOnce(u64, String),
        {
            let raw_fd = self.fd.as_raw_fd();
            let raw_wake = self.wake_fd.as_raw_fd();
            let mut buf = [0u8; MAX_ATT_PDU_BUF];
            let mut drop_reason: Option<String> = None;

            loop {
                if self.closed_by_local.load(Ordering::Acquire)
                    || global_shutdown.load(Ordering::Acquire)
                {
                    break;
                }
                let mut att_events =
                    libc::POLLIN | libc::POLLHUP | libc::POLLERR | libc::POLLRDHUP;
                if self.want_pollout.load(Ordering::Acquire) {
                    att_events |= libc::POLLOUT;
                }
                let mut pfds = [
                    libc::pollfd {
                        fd: raw_fd,
                        events: att_events,
                        revents: 0,
                    },
                    libc::pollfd {
                        fd: raw_wake,
                        events: libc::POLLIN,
                        revents: 0,
                    },
                ];
                let rc = unsafe { libc::poll(pfds.as_mut_ptr(), 2, 100) };
                if rc < 0 {
                    let err = std::io::Error::last_os_error();
                    if err.kind() == std::io::ErrorKind::Interrupted {
                        continue;
                    }
                    drop_reason = Some(format!("L2CAP ATT poll error: {err}"));
                    break;
                }
                if (pfds[1].revents & libc::POLLIN) != 0 {
                    self.drain_wake();
                }
                if self.closed_by_local.load(Ordering::Acquire)
                    || global_shutdown.load(Ordering::Acquire)
                {
                    break;
                }

                let rev = pfds[0].revents;
                if (rev & libc::POLLOUT) != 0 && self.want_pollout.swap(false, Ordering::AcqRel) {
                    let _ = self
                        .events
                        .send(BlePlatformEvent::ReadyToWrite { peer_id: self.peer_id });
                }

                if (rev & libc::POLLIN) != 0 {
                    loop {
                        if self.closed_by_local.load(Ordering::Acquire)
                            || global_shutdown.load(Ordering::Acquire)
                        {
                            break;
                        }
                        let n = unsafe {
                            libc::recv(
                                raw_fd,
                                buf.as_mut_ptr() as *mut libc::c_void,
                                buf.len(),
                                libc::MSG_DONTWAIT,
                            )
                        };
                        if n == 0 {
                            drop_reason = Some("L2CAP LE ATT peer disconnected (EOF)".to_owned());
                            break;
                        }
                        if n < 0 {
                            let err = std::io::Error::last_os_error();
                            let errno = err.raw_os_error().unwrap_or(0);
                            if errno == libc::EINTR {
                                continue;
                            }
                            if errno == libc::EAGAIN || errno == libc::EWOULDBLOCK {
                                break;
                            }
                            drop_reason = Some(format!("L2CAP LE ATT recv error: {err}"));
                            break;
                        }
                        let pdu = &buf[..n as usize];
                        match classify_inbound_att_pdu(pdu, ATT_PREFERRED_MTU) {
                            InboundAttAction::ReplyMtu {
                                reply_pdu,
                                negotiated_mtu,
                            } => {
                                self.att_mtu.store(negotiated_mtu, Ordering::Release);
                                let _ = self.send_control_pdu(&reply_pdu);
                            }
                            InboundAttAction::ReplyError { reply_pdu } => {
                                let _ = self.send_control_pdu(&reply_pdu);
                            }
                            InboundAttAction::Notification { handle, value } => {
                                self.dispatch_notification(handle, value);
                            }
                            InboundAttAction::Indication {
                                handle,
                                value,
                                confirm_pdu,
                            } => {
                                let _ = self.send_control_pdu(&confirm_pdu);
                                self.dispatch_notification(handle, value);
                            }
                            InboundAttAction::ClientResponse => {
                                let mut slot = self.pending_req.lock().unwrap();
                                if let Some(req) = slot.as_ref() {
                                    if pdu[0] == req.expected_rsp_op {
                                        let req = slot.take().unwrap();
                                        let _ = req.reply_tx.send(Ok(pdu.to_vec()));
                                    } else if pdu[0] == ATT_OP_ERROR_RSP {
                                        if let Ok(err_rsp) = decode_error_rsp(pdu) {
                                            if err_rsp.req_opcode == req.req_opcode {
                                                let req = slot.take().unwrap();
                                                let _ = req.reply_tx.send(Err(format!(
                                                    "ATT error 0x{:02x} for op 0x{:02x} handle 0x{:04x}",
                                                    err_rsp.error_code,
                                                    err_rsp.req_opcode,
                                                    err_rsp.handle
                                                )));
                                            }
                                        }
                                    }
                                }
                            }
                            InboundAttAction::Ignore => {}
                        }
                    }
                    if drop_reason.is_some() {
                        break;
                    }
                }

                if (rev & (libc::POLLHUP | libc::POLLERR | libc::POLLRDHUP | libc::POLLNVAL)) != 0 {
                    drop_reason = Some("L2CAP LE ATT peer disconnected (POLLHUP/POLLERR)".to_owned());
                    break;
                }
            }

            self.connected.store(false, Ordering::Release);
            if let Some(req) = self.pending_req.lock().unwrap().take() {
                let _ = req.reply_tx.send(Err(
                    drop_reason
                        .clone()
                        .unwrap_or_else(|| "L2CAP LE ATT link closed".to_owned()),
                ));
            }

            if let Some(reason) = drop_reason {
                if !self.closed_by_local.load(Ordering::Acquire)
                    && !global_shutdown.load(Ordering::Acquire)
                {
                    on_remote_drop(self.peer_id, device_path);
                    let was_opened = self.notify_gate.lock().unwrap().opened;
                    if was_opened && !self.disconnect_emitted.swap(true, Ordering::AcqRel) {
                        let _ = self.events.send(BlePlatformEvent::PeerDisconnected {
                            peer_id: self.peer_id,
                            reason,
                        });
                    }
                }
            }
        }

        /// Enables notifications via ATT Write Request (`0x12`) to the CCCD (`0x2902`), waits for
        /// `0x13` Write Response, and atomically emits `PeerConnected` before flushing any early
        /// notifications.
        pub fn open_and_enable_notifications(&self, timeout: Duration) -> Result<i32, String> {
            if !self.connected.load(Ordering::Acquire) || self.closed_by_local.load(Ordering::Acquire) {
                return Err("L2CAP LE ATT link is not connected".to_owned());
            }
            {
                let mut gate = self.notify_gate.lock().unwrap();
                gate.opened = true;
            }

            let cccd_val = if (self.notify_properties & GATT_PROP_NOTIFY) != 0 {
                CCCD_NOTIFY
            } else if (self.notify_properties & GATT_PROP_INDICATE) != 0 {
                CCCD_INDICATE
            } else {
                CCCD_NOTIFY
            };
            let req_pdu = encode_write_req(self.cccd_handle, &cccd_val.to_le_bytes());

            let (reply_tx, reply_rx) = mpsc::channel();
            {
                let mut slot = self.pending_req.lock().unwrap();
                *slot = Some(PendingClientReq {
                    req_opcode: ATT_OP_WRITE_REQ,
                    expected_rsp_op: ATT_OP_WRITE_RSP,
                    reply_tx,
                });
            }
            if let Err(e) = self.send_control_pdu(&req_pdu) {
                self.pending_req.lock().unwrap().take();
                return Err(format!("CCCD enable send failed: {e}"));
            }

            match reply_rx.recv_timeout(timeout) {
                Ok(Ok(_)) => {
                    let mtu_payload = self.negotiated_mtu_payload();
                    let mut gate = self.notify_gate.lock().unwrap();
                    let _ = self.events.send(BlePlatformEvent::PeerConnected {
                        peer_id: self.peer_id,
                        mtu_payload,
                    });
                    gate.active = true;
                    for early in gate.pending.drain(..) {
                        let _ = self.events.send(BlePlatformEvent::FragmentReceived {
                            peer_id: self.peer_id,
                            bytes: early,
                        });
                    }
                    Ok(mtu_payload)
                }
                Ok(Err(e)) => Err(format!("CCCD enable rejected: {e}")),
                Err(_) => {
                    self.pending_req.lock().unwrap().take();
                    Err("CCCD enable timed out awaiting ATT Write Response".to_owned())
                }
            }
        }

        /// Sends a BT-SAR fragment using ATT Write Command (`0x52`, Write Without Response)
        /// directly over the non-blocking L2CAP LE ATT socket.
        pub fn write_fragment(&self, fragment: &[u8]) -> BleWriteResult {
            if !self.connected.load(Ordering::Acquire) || self.closed_by_local.load(Ordering::Acquire) {
                return BleWriteResult::Unavailable;
            }
            let max_payload = (self.att_mtu.load(Ordering::Acquire) as usize).saturating_sub(3);
            if fragment.is_empty() || fragment.len() > max_payload {
                return BleWriteResult::Unavailable;
            }
            let total = 3 + fragment.len();
            let mut stack_buf = [0u8; 520];
            if total > stack_buf.len() {
                return BleWriteResult::Unavailable;
            }
            stack_buf[0] = ATT_OP_WRITE_CMD;
            let h = self.write_handle.to_le_bytes();
            stack_buf[1] = h[0];
            stack_buf[2] = h[1];
            stack_buf[3..total].copy_from_slice(fragment);

            let _guard = self.write_lock.lock().unwrap();
            for _ in 0..2 {
                let rc = unsafe {
                    libc::send(
                        self.fd.as_raw_fd(),
                        stack_buf.as_ptr() as *const libc::c_void,
                        total,
                        libc::MSG_DONTWAIT | libc::MSG_NOSIGNAL,
                    )
                };
                if rc == total as isize {
                    return BleWriteResult::Accepted;
                }
                if rc >= 0 {
                    return BleWriteResult::Unavailable;
                }
                let errno = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
                if errno == libc::EINTR {
                    continue;
                }
                if errno == libc::EAGAIN || errno == libc::EWOULDBLOCK {
                    if !self.want_pollout.swap(true, Ordering::AcqRel) {
                        self.signal_wake();
                    }
                    return BleWriteResult::Backpressured;
                }
                self.connected.store(false, Ordering::Release);
                self.signal_wake();
                return BleWriteResult::Unavailable;
            }
            BleWriteResult::Backpressured
        }

        pub fn negotiated_mtu_payload(&self) -> i32 {
            clamp_att_mtu_to_payload(self.att_mtu.load(Ordering::Acquire) as usize)
        }

        /// Cleanly shuts down the L2CAP ATT fd, wakes and joins the reader thread promptly, and
        /// optionally emits a single `PeerDisconnected` if the link had been opened.
        pub fn close(&self, emit_disconnect: bool) {
            self.closed_by_local.store(true, Ordering::Release);
            self.connected.store(false, Ordering::Release);
            if let Some(req) = self.pending_req.lock().unwrap().take() {
                let _ = req.reply_tx.send(Err("L2CAP LE ATT link closed".to_owned()));
            }
            let _ = unsafe { libc::shutdown(self.fd.as_raw_fd(), libc::SHUT_RDWR) };
            self.signal_wake();

            let handle_opt = self.reader_thread.lock().unwrap().take();
            if let Some(handle) = handle_opt {
                if handle.thread().id() != std::thread::current().id() {
                    let _ = handle.join();
                }
            }

            if emit_disconnect {
                let was_opened = self.notify_gate.lock().unwrap().opened;
                if was_opened && !self.disconnect_emitted.swap(true, Ordering::AcqRel) {
                    let _ = self.events.send(BlePlatformEvent::PeerDisconnected {
                        peer_id: self.peer_id,
                        reason: "Linux L2CAP LE ATT link closed".to_owned(),
                    });
                }
            }
        }
    }

    impl Drop for LinuxLeAttLink {
        fn drop(&mut self) {
            self.close(false);
        }
    }
}

#[cfg(target_os = "linux")]
pub use linux_io::{LinuxLeAttLink, LinuxLeAttSession};

// ============================================================================
// Pure-Rust Cross-Platform Unit Tests (run on macOS, Windows, and Linux)
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::{align_of, size_of};
    use std::ptr::addr_of;

    #[test]
    fn sockaddr_l2_matches_linux_kernel_uapi_layout() {
        assert_eq!(size_of::<SockAddrL2>(), 14);
        assert_eq!(align_of::<SockAddrL2>(), 2);
        let bdaddr = parse_bdaddr("11:22:33:44:55:66").unwrap();
        assert_eq!(bdaddr, [0x66, 0x55, 0x44, 0x33, 0x22, 0x11]);

        let sa = SockAddrL2::new_le_att(bdaddr, BdAddrType::LePublic);
        let base = addr_of!(sa) as usize;
        assert_eq!(addr_of!(sa.l2_family) as usize - base, 0);
        assert_eq!(addr_of!(sa.l2_psm) as usize - base, 2);
        assert_eq!(addr_of!(sa.l2_bdaddr) as usize - base, 4);
        assert_eq!(addr_of!(sa.l2_cid) as usize - base, 10);
        assert_eq!(addr_of!(sa.l2_bdaddr_type) as usize - base, 12);

        assert_eq!(sa.l2_family, AF_BLUETOOTH);
        assert_eq!(sa.l2_psm, 0);
        assert_eq!(sa.l2_cid, ATT_CID.to_le());
        assert_eq!(sa.l2_bdaddr_type, 1);

        let sa_rand = SockAddrL2::new_le_att(bdaddr, BdAddrType::LeRandom);
        assert_eq!(sa_rand.l2_bdaddr_type, 2);
        assert_eq!(BdAddrType::from_bluez_address_type("random"), BdAddrType::LeRandom);
        assert_eq!(BdAddrType::from_bluez_address_type("RANDOM"), BdAddrType::LeRandom);
        assert_eq!(BdAddrType::from_bluez_address_type("public"), BdAddrType::LePublic);
        assert_eq!(BdAddrType::from_bluez_address_type(""), BdAddrType::LePublic);

        // Verify socket option constants remain exact Linux kernel UAPI values.
        assert_eq!(BTPROTO_L2CAP, 0);
        assert_eq!(SOL_BLUETOOTH, 274);
        assert_eq!(BT_SECURITY, 4);
        assert_eq!(BT_SECURITY_LOW, 1);
    }

    #[test]
    fn bdaddr_and_uuid128_little_endian_codecs_roundtrip_and_reject_malformed() {
        assert!(parse_bdaddr("11:22:33:44:55").is_err());
        assert!(parse_bdaddr("11:22:33:44:55:66:77").is_err());
        assert!(parse_bdaddr("11:22:33:44:55:GG").is_err());
        assert!(parse_bdaddr("1:22:33:44:55:66").is_err());

        let uuid = "0747efea-4b19-54f9-b3ab-2bb920583bd7";
        let le = parse_uuid128_le(uuid).unwrap();
        assert_eq!(
            le,
            [
                0xd7, 0x3b, 0x58, 0x20, 0xb9, 0x2b, 0xab, 0xb3, 0xf9, 0x54, 0x19, 0x4b, 0xea,
                0xef, 0x47, 0x07
            ]
        );
        assert_eq!(format_uuid128_from_le(&le), uuid);

        // Uppercase input matches lowercase wire bytes identically.
        assert_eq!(parse_uuid128_le(&uuid.to_ascii_uppercase()).unwrap(), le);
        assert!(parse_uuid128_le("not-a-uuid").is_err());
        assert!(parse_uuid128_le("0747efea-4b19-54f9-b3ab-2bb920583bdZ").is_err());
    }

    #[test]
    fn att_request_encoders_produce_exact_bluetooth_core_spec_pdus() {
        assert_eq!(encode_mtu_req(517), [0x02, 0x05, 0x02]);
        assert_eq!(encode_mtu_req(10), [0x02, 0x17, 0x00]); // clamped to ATT_DEFAULT_MTU=23
        assert_eq!(encode_mtu_rsp(517), [0x03, 0x05, 0x02]);
        assert_eq!(
            encode_error_rsp(ATT_OP_READ_BY_GROUP_TYPE_REQ, 0x0001, ATT_ERR_ATTRIBUTE_NOT_FOUND),
            [0x01, 0x10, 0x01, 0x00, 0x0A]
        );
        assert_eq!(
            encode_read_by_group_type_req(0x0001, 0xFFFF, GATT_UUID_PRIMARY_SERVICE),
            [0x10, 0x01, 0x00, 0xFF, 0xFF, 0x00, 0x28]
        );
        assert_eq!(
            encode_read_by_type_req(0x0010, 0x001F, GATT_UUID_CHARACTERISTIC),
            [0x08, 0x10, 0x00, 0x1F, 0x00, 0x03, 0x28]
        );
        assert_eq!(encode_find_info_req(0x0015, 0x001F), [0x04, 0x15, 0x00, 0x1F, 0x00]);
        assert_eq!(encode_read_req(0x0012), [0x0A, 0x12, 0x00]);
        assert_eq!(encode_read_blob_req(0x0012, 22), [0x0C, 0x12, 0x00, 0x16, 0x00]);
        assert_eq!(
            encode_write_req(0x0016, &CCCD_NOTIFY.to_le_bytes()),
            vec![0x12, 0x16, 0x00, 0x01, 0x00]
        );
        assert_eq!(
            encode_write_cmd(0x0014, &[0xDE, 0xAD, 0xBE, 0xEF]),
            vec![0x52, 0x14, 0x00, 0xDE, 0xAD, 0xBE, 0xEF]
        );
        assert_eq!(encode_handle_value_cfm(), [0x1E]);
    }

    #[test]
    fn att_discovery_decoders_handle_128bit_service_chars_meta_and_cccd() {
        let svc_uuid = "467848c2-dd42-5f58-85de-272d459be0a8";
        let svc_le = parse_uuid128_le(svc_uuid).unwrap();
        let mut grp_pdu = vec![ATT_OP_READ_BY_GROUP_TYPE_RSP, 20, 0x10, 0x00, 0x1A, 0x00];
        grp_pdu.extend_from_slice(&svc_le);
        let svcs = decode_read_by_group_type_rsp(&grp_pdu).unwrap();
        assert_eq!(svcs.len(), 1);
        assert_eq!(svcs[0].start_handle, 0x0010);
        assert_eq!(svcs[0].end_handle, 0x001A);
        assert_eq!(svcs[0].uuid_le, svc_le);

        let meta_le = parse_uuid128_le(crate::CHAR_ROOM_META_UUID).unwrap();
        let write_le = parse_uuid128_le(crate::CHAR_CLIENT_TO_HOST_UUID).unwrap();
        let notify_le = parse_uuid128_le(crate::CHAR_HOST_TO_CLIENT_UUID).unwrap();
        let mut char_pdu = vec![ATT_OP_READ_BY_TYPE_RSP, 21];
        // Meta char: decl=0x0011, props=0x02 (Read), val=0x0012
        char_pdu.extend_from_slice(&[0x11, 0x00, 0x02, 0x12, 0x00]);
        char_pdu.extend_from_slice(&meta_le);
        // Write char: decl=0x0013, props=0x0C (Write | WriteWithoutRsp), val=0x0014
        char_pdu.extend_from_slice(&[0x13, 0x00, GATT_PROP_WRITE | GATT_PROP_WRITE_WITHOUT_RSP, 0x14, 0x00]);
        char_pdu.extend_from_slice(&write_le);
        // Notify char: decl=0x0015, props=0x10 (Notify), val=0x0016
        char_pdu.extend_from_slice(&[0x15, 0x00, GATT_PROP_NOTIFY, 0x16, 0x00]);
        char_pdu.extend_from_slice(&notify_le);

        let chars = decode_read_by_type_char_rsp(&char_pdu).unwrap();
        assert_eq!(chars.len(), 3);
        assert_eq!(chars[0].value_handle, 0x0012);
        assert_eq!(chars[1].value_handle, 0x0014);
        assert_eq!(chars[2].value_handle, 0x0016);

        // Descriptor range for middle char vs last char.
        assert_eq!(
            find_characteristic_descriptor_range(&chars, 0x0012, 0x001A),
            None // 0x0013 is next decl_handle, so 0 descriptors
        );
        assert_eq!(
            find_characteristic_descriptor_range(&chars, 0x0016, 0x001A),
            Some((0x0017, 0x001A))
        );

        // CCCD Find Information response (format=0x01, 16-bit UUIDs).
        let find_pdu = vec![ATT_OP_FIND_INFO_RSP, 0x01, 0x17, 0x00, 0x02, 0x29];
        let descs = decode_find_info_rsp(&find_pdu).unwrap();
        assert_eq!(descs.len(), 1);
        assert_eq!(descs[0].handle, 0x0017);
        assert_eq!(descs[0].uuid_le, GATT_UUID_CCCD.to_le_bytes());

        // Read & Read Blob responses.
        let read_pdu = b"\x0B\x01\x00\x07MacHost";
        assert_eq!(decode_read_rsp(read_pdu).unwrap(), b"\x01\x00\x07MacHost");
        let blob_pdu = b"\x0Dtail";
        assert_eq!(decode_read_blob_rsp(blob_pdu).unwrap(), b"tail");
        assert_eq!(decode_mtu_rsp(&[0x03, 0x05, 0x02]).unwrap(), 517);
        assert_eq!(decode_mtu_rsp(&[0x03, 0x05, 0x00]).unwrap(), ATT_DEFAULT_MTU);

        let err = decode_error_rsp(&[0x01, 0x10, 0x01, 0x00, 0x0A]).unwrap();
        assert_eq!(
            err,
            AttErrorRsp {
                req_opcode: ATT_OP_READ_BY_GROUP_TYPE_REQ,
                handle: 0x0001,
                error_code: ATT_ERR_ATTRIBUTE_NOT_FOUND,
            }
        );
    }

    #[test]
    fn dual_role_inbound_att_classifier_handles_mtu_browse_notifications_and_indications() {
        // 1) Peer sends Exchange MTU Request (0x02) with 1024 -> reply 0x03 with 517.
        assert_eq!(
            classify_inbound_att_pdu(&[0x02, 0x00, 0x04], ATT_PREFERRED_MTU),
            InboundAttAction::ReplyMtu {
                reply_pdu: vec![0x03, 0x05, 0x02],
                negotiated_mtu: 517,
            }
        );
        // Peer requests 247 -> reply 247.
        assert_eq!(
            classify_inbound_att_pdu(&[0x02, 0xF7, 0x00], ATT_PREFERRED_MTU),
            InboundAttAction::ReplyMtu {
                reply_pdu: vec![0x03, 0xF7, 0x00],
                negotiated_mtu: 247,
            }
        );
        // Truncated 0x02 -> Invalid PDU error.
        assert_eq!(
            classify_inbound_att_pdu(&[0x02, 0x05], ATT_PREFERRED_MTU),
            InboundAttAction::ReplyError {
                reply_pdu: vec![0x01, 0x02, 0x00, 0x00, ATT_ERR_INVALID_PDU],
            }
        );

        // 2) Dual-role peer browses our services (0x10) -> Attribute Not Found (0x0A) with start handle.
        assert_eq!(
            classify_inbound_att_pdu(&[0x10, 0x01, 0x00, 0xFF, 0xFF, 0x00, 0x28], ATT_PREFERRED_MTU),
            InboundAttAction::ReplyError {
                reply_pdu: vec![0x01, 0x10, 0x01, 0x00, ATT_ERR_ATTRIBUTE_NOT_FOUND],
            }
        );
        // Other discovery ops (0x04, 0x06, 0x08) -> Attribute Not Found.
        for op in [ATT_OP_FIND_INFO_REQ, ATT_OP_FIND_BY_TYPE_VALUE_REQ, ATT_OP_READ_BY_TYPE_REQ] {
            assert_eq!(
                classify_inbound_att_pdu(&[op, 0x05, 0x00], ATT_PREFERRED_MTU),
                InboundAttAction::ReplyError {
                    reply_pdu: vec![0x01, op, 0x05, 0x00, ATT_ERR_ATTRIBUTE_NOT_FOUND],
                }
            );
        }
        // Direct read/write ops (0x0A, 0x0C, 0x0E, 0x12, 0x16, 0x18, 0x20) -> Request Not Supported (0x06).
        for op in [
            ATT_OP_READ_REQ,
            ATT_OP_READ_BLOB_REQ,
            ATT_OP_READ_MULTIPLE_REQ,
            ATT_OP_WRITE_REQ,
            ATT_OP_PREPARE_WRITE_REQ,
            ATT_OP_READ_MULTIPLE_VARIABLE_REQ,
        ] {
            assert_eq!(
                classify_inbound_att_pdu(&[op, 0x09, 0x00], ATT_PREFERRED_MTU),
                InboundAttAction::ReplyError {
                    reply_pdu: vec![0x01, op, 0x09, 0x00, ATT_ERR_REQUEST_NOT_SUPPORTED],
                }
            );
        }
        assert_eq!(
            classify_inbound_att_pdu(&[ATT_OP_EXECUTE_WRITE_REQ, 0x01], ATT_PREFERRED_MTU),
            InboundAttAction::ReplyError {
                reply_pdu: vec![0x01, ATT_OP_EXECUTE_WRITE_REQ, 0x00, 0x00, ATT_ERR_REQUEST_NOT_SUPPORTED],
            }
        );

        // 3) Notification (0x1B) demuxes handle + payload.
        assert_eq!(
            classify_inbound_att_pdu(&[0x1B, 0x16, 0x00, 0xAA, 0xBB], ATT_PREFERRED_MTU),
            InboundAttAction::Notification {
                handle: 0x0016,
                value: vec![0xAA, 0xBB],
            }
        );

        // 4) Indication (0x1D) emits 0x1E confirmation + handle/value.
        assert_eq!(
            classify_inbound_att_pdu(&[0x1D, 0x16, 0x00, 0xCC], ATT_PREFERRED_MTU),
            InboundAttAction::Indication {
                handle: 0x0016,
                value: vec![0xCC],
                confirm_pdu: vec![ATT_OP_HANDLE_VALUE_CFM],
            }
        );

        // 5) Client responses route back to pending transactions.
        for op in [
            ATT_OP_ERROR_RSP,
            ATT_OP_MTU_RSP,
            ATT_OP_FIND_INFO_RSP,
            ATT_OP_READ_BY_TYPE_RSP,
            ATT_OP_READ_RSP,
            ATT_OP_READ_BLOB_RSP,
            ATT_OP_READ_BY_GROUP_TYPE_RSP,
            ATT_OP_WRITE_RSP,
        ] {
            assert_eq!(
                classify_inbound_att_pdu(&[op], ATT_PREFERRED_MTU),
                InboundAttAction::ClientResponse
            );
        }

        // 6) Empty / truncated notification / unsolicited Write Command are ignored safely.
        assert_eq!(classify_inbound_att_pdu(&[], ATT_PREFERRED_MTU), InboundAttAction::Ignore);
        assert_eq!(
            classify_inbound_att_pdu(&[ATT_OP_HANDLE_VALUE_NTF, 0x01], ATT_PREFERRED_MTU),
            InboundAttAction::Ignore
        );
        assert_eq!(
            classify_inbound_att_pdu(&[ATT_OP_WRITE_CMD, 0x14, 0x00, 0x01], ATT_PREFERRED_MTU),
            InboundAttAction::Ignore
        );
    }

    #[test]
    fn decoders_reject_truncated_and_malformed_att_pdus() {
        assert!(decode_error_rsp(&[0x01, 0x10, 0x01]).is_err());
        assert!(decode_mtu_rsp(&[0x03, 0x05]).is_err());
        assert!(decode_read_by_group_type_rsp(&[0x11, 20, 0x01, 0x00]).is_err());
        assert!(decode_read_by_group_type_rsp(&[0x11, 4, 0x01, 0x00, 0x02, 0x00]).is_err());
        // Invalid handle range (end < start).
        assert!(decode_read_by_group_type_rsp(&[0x11, 6, 0x10, 0x00, 0x05, 0x00, 0x00, 0x18]).is_err());
        assert!(decode_read_by_type_char_rsp(&[0x09, 8, 1, 2, 3, 4, 5, 6, 7, 8]).is_err());
        assert!(decode_read_by_type_char_rsp(&[0x09, 7, 0x00, 0x00, 0x02, 0x02, 0x00, 0x00, 0x2A]).is_err());
        assert!(decode_find_info_rsp(&[0x05, 0x03, 0x01, 0x00, 0x02, 0x29]).is_err());
        assert!(decode_find_info_rsp(&[0x05, 0x01, 0x00, 0x00, 0x02, 0x29]).is_err());
        assert!(decode_read_rsp(&[0x0A, 0x01]).is_err());
        assert!(decode_read_blob_rsp(&[]).is_err());
        assert!(decode_handle_value_ntf(&[0x1B, 0x01]).is_err());
        assert!(decode_handle_value_ind(&[0x1D]).is_err());
    }

    #[test]
    fn bredr_error_classifier_and_direct_att_error_messages() {
        assert!(is_bredr_connect_error(
            "org.bluez.Error.Failed: br-connection-key-missing"
        ));
        assert!(is_bredr_connect_error(
            "org.bluez.Error.Failed: br-connection-page-timeout"
        ));
        assert!(is_bredr_connect_error(
            "org.bluez.Error.NotAvailable: No more profiles to connect to"
        ));
        assert!(!is_bredr_connect_error(
            "org.bluez.Error.Failed: le-connection-abort-by-local"
        ));

        assert!(DirectAttError::Unsupported("perm".to_owned())
            .describe()
            .contains("unsupported"));
        assert_eq!(DirectAttError::Cancelled.describe(), "cancelled");
        assert!(DirectAttError::TimedOut("mtu".to_owned())
            .describe()
            .contains("timed out"));
        assert_eq!(DirectAttError::Failed("rf".to_owned()).describe(), "rf");

        // Touch remaining constants & handles struct so cross-platform test builds stay warning-free.
        let h = DirectLeAttHandles {
            service_start: 1,
            service_end: 10,
            meta_handle: 3,
            write_handle: 5,
            write_properties: GATT_PROP_WRITE_WITHOUT_RSP | GATT_PROP_WRITE,
            notify_handle: 7,
            notify_properties: GATT_PROP_NOTIFY | GATT_PROP_INDICATE,
            cccd_handle: 8,
            att_mtu: ATT_PREFERRED_MTU,
            meta_bytes: vec![1, 0, 1, b'A'],
        };
        assert_eq!(h.cccd_handle, 8);
        assert_eq!(ATT_ERR_INVALID_OFFSET, 0x07);
        assert_eq!(ATT_ERR_ATTRIBUTE_NOT_LONG, 0x0B);
        assert_eq!(CCCD_INDICATE, 0x0002);
    }
}
